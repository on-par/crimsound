#!/bin/bash
# Archives the iPhone app, exports build/release/CrimSound-iOS-VERSION-BUILD.ipa, and uploads it to TestFlight.
# Asks nothing, and makes no certificates or profiles. docs/release.md has what it needs and what it prints.
set -euo pipefail
cd "$(dirname "$0")/../../.."
PROG=ios-testflight
source scripts/release-lib.sh

usage() {
    cat <<'TEXT'
Usage: apps/ios/scripts/testflight.sh [--version X.Y.Z] [--build-number N] [--skip-upload] [--check]
  --version       CFBundleShortVersionString. Without it: MARKETING_VERSION of the Xcode project
  --build-number  CFBundleVersion. Without it: the number of commits up to HEAD
  --skip-upload   stops at the .ipa. --no-upload is the same
  --check         only looks whether the certificate, the profile and the key for the upload are there
TEXT
}

version= build= upload=1 check=
while [[ $# -gt 0 ]]; do
    case $1 in
        --version) need_value "$@"; version=$2; shift 2 ;;
        --build-number | --build) need_value "$@"; build=$2; shift 2 ;;
        --skip-upload | --no-upload) upload=; shift ;;
        --check) check=1; shift ;;
        -h | --help) usage; exit 0 ;;
        *) usage >&2; fail "unknown argument $1" ;;
    esac
done
check_version "$version"
check_build "$build"

bundle_id=com.onpar.crimsound.companion
profile="CrimSound iOS App Store"
identity="Apple Distribution: On PAR Dev, LLC ($TEAM)"
options=apps/ios/scripts/ExportOptions.plist
project=(-project apps/ios/CrimSound.xcodeproj -scheme CrimSound -configuration Release -derivedDataPath build/ios-release)
out=build/release
archive=$out/CrimSound-iOS.xcarchive
mkdir -p "$out"
work=$(mktemp -d "$out/work.XXXXXX")
trap 'rm -rf "$work"' EXIT

# --- What it needs, before the build ---
find_profile() { # the installed profile of that name, for this app, with this certificate, that has not run out
    local folder file why="is not installed"
    for folder in "$HOME/Library/MobileDevice/Provisioning Profiles" "$HOME/Library/Developer/Xcode/UserData/Provisioning Profiles"; do
        for file in "$folder"/*.mobileprovision; do
            [[ -f $file ]] || continue
            if ! security cms -D -i "$file" >"$work/profile.plist" 2>/dev/null; then
                warn "cannot read the profile $(basename "$file")"
                continue
            fi
            [[ $(plutil -extract Name raw "$work/profile.plist") == "$profile" ]] || continue
            if [[ $(plutil -extract Entitlements.application-identifier raw "$work/profile.plist") != "$TEAM.$bundle_id" ]]; then
                why="is for another app than $bundle_id"
            elif [[ $(plutil -extract ExpirationDate raw "$work/profile.plist") < $(date -u +%Y-%m-%dT%H:%M:%SZ) ]]; then
                why="has expired"
            elif ! profile_has_certificate; then
                why="does not have the certificate \"$identity\""
            else
                return 0
            fi
        done
    done
    fail "the provisioning profile \"$profile\" $why. Get it from developer.apple.com and put it in ~/Library/MobileDevice/Provisioning Profiles"
}

profile_has_certificate() {
    local count ix found hash
    found=$(security find-identity -v -p codesigning "$KEYCHAIN")
    count=$(plutil -extract DeveloperCertificates raw "$work/profile.plist")
    for ((ix = 0; ix < count; ix++)); do
        hash=$(plutil -extract "DeveloperCertificates.$ix" raw "$work/profile.plist" | base64 -d | shasum | cut -d ' ' -f 1 | tr a-f A-F)
        if [[ $found == *"$hash \"$identity\""* ]]; then return 0; fi
    done
    return 1
}

need_tools blood git codesign ditto plutil security xcodebuild perl osascript
xcrun --sdk iphoneos --show-sdk-path >/dev/null || fail "Xcode has no iOS SDK (xcrun: status $?)"
find_keychain "$identity" "${CRIMSOUND_IOS_KEYCHAIN:-$HOME/Library/Keychains/soundbuddy-build.keychain-db}"
[[ $(security list-keychains) == *"\"$KEYCHAIN\""* ]] || warn "$KEYCHAIN is not in the search list (security list-keychains), where xcodebuild looks when it exports"
try_signing "$identity" "$work"
find_profile
if [[ -n $upload ]]; then need_asc; fi
if [[ -z $version ]]; then
    settings=$(xcodebuild "${project[@]}" -showBuildSettings 2>"$work/settings.log") || { cat "$work/settings.log" >&2; fail "xcodebuild -showBuildSettings failed"; }
    version=$(awk '$1 == "MARKETING_VERSION" { print $3; exit }' <<<"$settings")
    [[ -n $version ]] || fail "the Xcode project has no MARKETING_VERSION"
fi
build=${build:-$(next_build)}
say "ready to sign CrimSound for iPhone $version ($build) with \"$identity\" and \"$profile\""
result ios_version "$version"
result ios_build "$build"
if [[ -n $check ]]; then exit 0; fi

# --- Archive and export ---
# xcodebuild repeats its own command first: the line with the key's name does not belong in a log. The time limits are
# for a dialog, as of a locked keychain.
xcode() { limited 1800 xcodebuild "$@" 2>&1 | sed '/-authenticationKey/d'; }

ipa=$out/CrimSound-iOS-$version-$build.ipa
rm -rf "$archive" "$ipa"
xcode -quiet "${project[@]}" -destination 'generic/platform=iOS' -archivePath "$archive" \
    MARKETING_VERSION="$version" CURRENT_PROJECT_VERSION="$build" DEBUG_INFORMATION_FORMAT=dwarf-with-dsym \
    DEVELOPMENT_TEAM=$TEAM CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY="$identity" PROVISIONING_PROFILE_SPECIFIER="$profile" \
    OTHER_CODE_SIGN_FLAGS="--keychain '$KEYCHAIN'" archive || fail "the archive failed (xcodebuild: status $?)"
xcode -exportArchive -archivePath "$archive" -exportOptionsPlist "$options" -exportPath "$work/export" || fail "exporting the .ipa failed (xcodebuild: status $?)"
[[ -f $work/export/CrimSound.ipa ]] || fail "xcodebuild says it exported, but there is no CrimSound.ipa"

# --- Look at what was made ---
ditto -x -k "$work/export/CrimSound.ipa" "$work/ipa"
app=$work/ipa/Payload/CrimSound.app
codesign --verify --deep --strict "$app" || fail "the signature in the .ipa does not verify"
codesign -d --verbose=2 "$app" 2>"$work/signature.log" || fail "cannot read the signature in the .ipa"
grep -qF "Authority=$identity" "$work/signature.log" || fail "the .ipa is not signed by \"$identity\""
expect() { # KEY VALUE of its Info.plist
    local is
    is=$(plutil -extract "$1" raw "$app/Info.plist") || fail "the .ipa has no $1"
    [[ $is == "$2" ]] || fail "$1 is $is in the .ipa, not $2"
}
expect CFBundleIdentifier $bundle_id
expect CFBundleShortVersionString "$version"
expect CFBundleVersion "$build"
expect ITSAppUsesNonExemptEncryption false
expect CFBundleIcons.CFBundlePrimaryIcon.CFBundleIconName AppIcon
for file in PrivacyInfo.xcprivacy embedded.mobileprovision; do [[ -f $app/$file ]] || fail "the .ipa has no $file"; done
mv "$work/export/CrimSound.ipa" "$ipa"
result ios_ipa "$PWD/$ipa"
result ios_ipa_sha256 "$(sha256 "$ipa")"

if [[ -z $upload ]]; then
    result ios_testflight skipped
    exit 0
fi

# --- Upload: the same archive, exported once more, straight to App Store Connect ---
cp "$options" "$work/upload.plist"
plutil -replace destination -string upload "$work/upload.plist"
say "uploading $version ($build) to App Store Connect"
code=0
xcode -exportArchive -archivePath "$archive" -exportOptionsPlist "$work/upload.plist" -exportPath "$work/upload" \
    -authenticationKeyPath "$ASC_KEY_PATH" -authenticationKeyID "$ASC_KEY_ID" -authenticationKeyIssuerID "$ASC_ISSUER_ID" | tee "$work/upload.log" || code=$?
if [[ $code -ne 0 ]]; then
    result ios_testflight failed
    if grep -qiE 'no suitable application record|app record|Error Downloading App Information|cannot determine the Apple ID' "$work/upload.log"; then
        fail "App Store Connect has no app for $bundle_id, or the key may not see it. Make the app there (My Apps > +), then run this again. The .ipa is $ipa"
    elif grep -qiE 'bundle version.*(already|higher)|redundant binary' "$work/upload.log"; then
        fail "App Store Connect already has build $build of $version: pass a higher --build-number"
    fi
    fail "the upload failed (xcodebuild: status $code). The .ipa is $ipa"
fi
result ios_testflight uploaded
