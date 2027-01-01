#!/bin/bash
# Builds, signs, notarizes and staples CrimSound for other people's Macs: build/release/CrimSound-VERSION.dmg and .zip.
# Asks nothing. docs/release.md has what it needs and what it prints.
set -euo pipefail
cd "$(dirname "$0")/../../.."
PROG=mac-release
source scripts/release-lib.sh

usage() {
    cat <<'TEXT'
Usage: apps/mac/scripts/release.sh [--version X.Y.Z] [--build N] [--check]
  --version  CFBundleShortVersionString of the app. Without it: the one in apps/mac/scripts/Info.plist
  --build    CFBundleVersion. Without it: the number of commits up to HEAD
  --check    only looks whether the certificate and the notary's credentials are there
SKIP_BUILD=1 takes build/crimsound, build/crimsound-mcp, build/crimsound-plugin-check and build/crimsound-listener as they are.
TEXT
}

version= build= check=
while [[ $# -gt 0 ]]; do
    case $1 in
        --version) need_value "$@"; version=$2; shift 2 ;;
        --build) need_value "$@"; build=$2; shift 2 ;;
        --check) check=1; shift ;;
        -h | --help) usage; exit 0 ;;
        *) usage >&2; fail "unknown argument $1" ;;
    esac
done
check_version "$version"
check_build "$build"

identity=${CRIMSOUND_SIGNING_IDENTITY:-Developer ID Application: On PAR Dev, LLC ($TEAM)}
entitlements=apps/mac/scripts/CrimSound.release.entitlements
out=build/release
app=$out/CrimSound.app
mkdir -p "$out"
work=$(mktemp -d "$out/work.XXXXXX")
trap 'rm -rf "$work"' EXIT

# --- What it needs, before the build ---
need_tools blood git codesign ditto hdiutil plutil spctl vtool xcrun perl osascript
for tool in notarytool stapler; do xcrun --find $tool >/dev/null || fail "$tool is missing: install Xcode"; done
[[ $(spctl --status 2>&1) == *enabled* ]] || fail "Gatekeeper is off on this Mac (spctl --status), so it could not check the result"
find_keychain "$identity"
try_signing "$identity" "$work"
if [[ -n ${APPLE_KEYCHAIN_PROFILE:-} ]]; then
    notary_auth=(--keychain-profile "$APPLE_KEYCHAIN_PROFILE")
else
    need_asc
    notary_auth=(--key "$ASC_KEY_PATH" --key-id "$ASC_KEY_ID" --issuer "$ASC_ISSUER_ID")
fi
version=${version:-$(plutil -extract CFBundleShortVersionString raw apps/mac/scripts/Info.plist)}
build=${build:-$(next_build)}
say "ready to sign CrimSound $version ($build) with \"$identity\""
result mac_version "$version"
result mac_build "$build"
if [[ -n $check ]]; then exit 0; fi

# --- Build and sign ---
zip=$out/CrimSound-$version.zip
dmg=$out/CrimSound-$version.dmg
rm -rf "$app" "$zip" "$dmg" # so that a run that fails leaves none that look released
./apps/mac/scripts/bundle.sh
ditto build/CrimSound.app "$app" # bundle.sh's own stays as it is, signed ad hoc
plutil -replace CFBundleShortVersionString -string "$version" "$app/Contents/Info.plist"
plutil -replace CFBundleVersion -string "$build" "$app/Contents/Info.plist"

sign() { codesign --force --sign "$identity" --keychain "$KEYCHAIN" --timestamp "$@" || fail "codesign failed for ${!#} (status $?)"; }

# All code in the app, from the inside out. The main program is signed with the app, as its last part.
oldest=$(plutil -extract LSMinimumSystemVersion raw "$app/Contents/Info.plist")
[[ -d $app/Contents/Frameworks ]] || warn "the app has no LAME, so it exports MP3 only where that is installed (brew install lame)"
while IFS= read -r -d '' file; do
    kind=$(file -b "$file")
    case $kind in
        *Mach-O*executable*) [[ $file == "$app/Contents/MacOS/CrimSound" ]] || sign --options runtime --entitlements "$entitlements" "$file" ;;
        *Mach-O*)
            sign --options runtime "$file"
            needs=$(vtool -show-build "$file" | awk '$1 == "minos" { print $2; exit }')
            [[ $(printf '%s\n' "$needs" "$oldest" | sort -V | tail -1) == "$oldest" ]] || warn "$(basename "$file") needs macOS $needs, the app macOS $oldest: what uses it fails on older ones"
            ;;
    esac
done < <(find "$app/Contents" -type f -print0)
sign --options runtime --entitlements "$entitlements" "$app"
codesign --verify --deep --strict --verbose=2 "$app" || fail "the signature of $app does not verify"

# --- Notarize ---
notarize() { # FILE KEY: waits for Apple's answer, and shows Apple's log if it is no
    local json id status code=0
    say "sending $1 to Apple's notary service, and waiting"
    json=$(xcrun notarytool submit "$1" "${notary_auth[@]}" --wait --timeout 1h --no-progress --output-format json 2>"$work/notary.log") || code=$?
    id=$(plutil -extract id raw -o - - <<<"$json" 2>/dev/null) || id=
    status=$(plutil -extract status raw -o - - <<<"$json" 2>/dev/null) || status=unknown
    result "mac_notary_$2_id" "${id:-none}"
    result "mac_notary_$2_status" "$status"
    if [[ $code -eq 0 && $status == Accepted ]]; then return; fi
    cat "$work/notary.log" >&2
    if [[ -n $id ]]; then
        xcrun notarytool log "$id" "${notary_auth[@]}" >&2 || warn "no log for submission $id (notarytool: status $?)"
    fi
    fail "notarizing $1 failed: submission ${id:-none}, status $status (notarytool: status $code)"
}

staple() { # Apple's servers may need a moment before they hand out the ticket
    local try
    for try in 1 2 3 4 5; do
        if xcrun stapler staple "$1"; then return; fi
        warn "stapling $1 failed, attempt $try of 5"
        sleep 15
    done
    fail "could not staple $1, although it is notarized"
}

ditto -c -k --keepParent "$app" "$work/CrimSound.zip"
notarize "$work/CrimSound.zip" app
staple "$app"

ditto -c -k --keepParent "$app" "$work/release.zip"
mkdir "$work/disk"
ditto "$app" "$work/disk/CrimSound.app"
ln -s /Applications "$work/disk/Applications"
hdiutil create -quiet -volname CrimSound -srcfolder "$work/disk" -fs HFS+ -format UDZO "$work/release.dmg" || fail "hdiutil could not make the disk image (status $?)"
sign "$work/release.dmg"
notarize "$work/release.dmg" dmg
staple "$work/release.dmg"

# --- Look at the result as another Mac would ---
gatekeeper() { # FILE SPCTL-ARGUMENTS...
    local file=$1 answer
    shift
    answer=$(spctl --assess "$@" -vv "$file" 2>&1) || fail "Gatekeeper refuses $file: $answer"
    echo "$answer"
    [[ $answer == *"source=Notarized Developer ID"* ]] || fail "Gatekeeper does not take $file as notarized"
}
codesign --verify --deep --strict --verbose=2 "$app" || fail "the signature of $app does not verify"
codesign --verify --strict "$work/release.dmg" || fail "the signature of the disk image does not verify"
gatekeeper "$app" --type execute
gatekeeper "$work/release.dmg" --type open --context context:primary-signature
mkdir "$work/unzipped"
ditto -x -k "$work/release.zip" "$work/unzipped"
for file in "$app" "$work/release.dmg" "$work/unzipped/CrimSound.app"; do xcrun stapler validate "$file" || fail "$file has no valid ticket stapled to it"; done

mv "$work/release.zip" "$zip"
mv "$work/release.dmg" "$dmg"
result mac_app "$PWD/$app"
result mac_dmg "$PWD/$dmg"
result mac_dmg_sha256 "$(sha256 "$dmg")"
result mac_zip "$PWD/$zip"
result mac_zip_sha256 "$(sha256 "$zip")"
