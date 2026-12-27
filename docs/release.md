# Releasing CrimSound

One command builds, signs and ships both apps. It asks nothing, so T3 Code can run it. It works on the Mac that has the certificates below.

| What | Command, in the repository |
|---|---|
| Look whether everything is there | `make release ARGS="--dry-run"` |
| Mac | `make release ARGS="--mac --version X.Y.Z"` |
| iPhone, to TestFlight | `make release ARGS="--ios --version X.Y.Z"` |
| Both | `make release ARGS="--all --version X.Y.Z"` |
| Both, but no upload to TestFlight | `make release ARGS="--all --version X.Y.Z --skip-upload"` |

`scripts/release.sh` takes the same arguments. Without `--mac` or `--ios` it does both. **`make release` without `--skip-upload` or `--dry-run` uploads the iPhone app to TestFlight.** It never submits anything to App Review, and makes no tag and no GitHub release.

Release a commit, not a folder with changes: the script only warns about those, and says `release_dirty=yes`.

## Version and build number

- `--version X.Y.Z` is the version of what is built. It changes no file of the repository. Without it, each app has its own: `CFBundleShortVersionString` in `apps/mac/scripts/Info.plist`, and `MARKETING_VERSION` in the Xcode project.
- `--build N` is the build number of both. Without it, it is the number of commits up to `HEAD` (`git rev-list --count HEAD`), so it grows with `main`. TestFlight takes a build number once for each version: to upload the same commit again, pass a higher one.

## What it needs

Everything is checked before anything is built. What is missing is named, and the exit status is not 0.

| For | What |
|---|---|
| Mac | The certificate `Developer ID Application: On PAR Dev, LLC (Q7LB49TPBS)` with its key, in a keychain that is unlocked. `CRIMSOUND_SIGNING_IDENTITY` names another |
| iPhone | The certificate `Apple Distribution: On PAR Dev, LLC (Q7LB49TPBS)` with its key. It is looked for in `~/Library/Keychains/soundbuddy-build.keychain-db`, or what `CRIMSOUND_IOS_KEYCHAIN` names, then in the other keychains of the search list. The first unlocked one is used |
| iPhone | The provisioning profile `CrimSound iOS App Store` for `com.onpar.crimsound.companion`, in `~/Library/MobileDevice/Provisioning Profiles` or `~/Library/Developer/Xcode/UserData/Provisioning Profiles` |
| iPhone, to upload | An app with the bundle ID `com.onpar.crimsound.companion` in App Store Connect. Only a person can make it there: **My Apps > +**. This is not checked beforehand: without it, the upload fails and says so, and the `.ipa` is kept |
| Notarizing and uploading | `ASC_KEY_ID`, `ASC_ISSUER_ID` and `ASC_KEY_PATH`, the App Store Connect API key. If one of them is not set, they are read from `~/.appstoreconnect/ship-it.env`, or the file that `CRIMSOUND_ASC_ENV` names: one `NAME=value` to a line. The file is not run as a script, so of variables only `~/` and `$HOME/` at the start of a value work |
| Notarizing, instead | `APPLE_KEYCHAIN_PROFILE`, a profile stored with `xcrun notarytool store-credentials` |
| A locked keychain | `CRIMSOUND_KEYCHAIN_PASSWORD`, used only if no unlocked keychain has the certificate. The keychain stays unlocked afterwards, also after `--dry-run` |

Xcode with the iOS SDK, Blood (`make setup`) and, for MP3 export, LAME have to be installed. The scripts never print a key or a password, and never make certificates or profiles.

## What comes out

In `build/release`: `CrimSound-VERSION.dmg`, `CrimSound-VERSION.zip`, `CrimSound-iOS-VERSION-BUILD.ipa`, and `summary.txt`. The summary is also the last thing printed, whether the release worked or not, one `key=value` to a line. Only an argument that `release.sh` does not know, or one without its value, ends it before that:

```
release_status=ok              ok or failed; the exit status agrees
release_dry_run=no
release_commit=...
release_dirty=no
release_build=86
mac_status=ok                  ok, failed, not-ready, ready (only checked) or not-attempted
ios_status=ok
mac_version=1.2.3
mac_build=86
mac_notary_app_id=...          Apple's submission of the app, then of the disk image
mac_notary_app_status=Accepted
mac_notary_dmg_id=...
mac_notary_dmg_status=Accepted
mac_app=...
mac_dmg=...
mac_dmg_sha256=...
mac_zip=...
mac_zip_sha256=...
ios_version=1.2.3
ios_build=86
ios_ipa=...
ios_ipa_sha256=...
ios_testflight=uploaded        uploaded, skipped, failed or not-attempted
```

`uploaded` means that App Store Connect took the build. Apple then processes it, and testers get it as their group in TestFlight is set up.

With both, the Mac comes first. If it fails, the iPhone app is not built.

## One part alone

- `make mac-release` is the Mac part. It starts from what `make bundle` builds, signs all code in it with the hardened runtime and `CrimSound.release.entitlements`, notarizes and staples the app and then the disk image, and has Gatekeeper judge both. If Apple refuses, it prints Apple's log.
- `make ios-archive` makes the `.ipa`, `make ios-testflight` uploads it too. `ARGS` takes `--version` and `--build-number`.

`make bundle` and `make app` need no certificate: they still sign ad hoc.

## The hardened runtime

The Mac app has two exceptions from it: the microphone, and code signed by others, as Audio Units and VST3 plugins load into its process. It has none for making code at run time (`allow-jit`, `allow-unsigned-executable-memory`), because CrimSound makes none. A plugin that does so inside the app would fail there. If one matters, that is where to add it.
