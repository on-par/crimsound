#!/bin/zsh
# Tests that a plugin that crashes or hangs is caught in a process of its own, and that a crash of the app says whose it
# was: `make test-plugins`. With the word `installed` it tries every plugin of this Mac instead, and prints what came of it.
set -euo pipefail
cd "${0:A:h}/.."
out=$(mktemp -d /tmp/plugins.XXXXXX)
trap 'rm -rf $out' EXIT
engine=../../packages/engine/ffi
flags=(-std=c17 -fobjc-arc -Wall -Wextra -Werror -g -I ffi -I $engine)
i=0
for behaves in Fine CrashesLoading CrashesMade CrashesPlaying Hangs Refuses Exits Spawns; do
    mkdir -p $out/$behaves.vst3/Contents/MacOS
    cat > $out/$behaves.vst3/Contents/Info.plist <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict><key>CFBundleExecutable</key><string>$behaves</string><key>CFBundleIdentifier</key><string>test.$behaves</string><key>CFBundleVersion</key><string>1</string><key>CFBundlePackageType</key><string>BNDL</string></dict></plist>
PLIST
    xcrun clang -bundle -std=c17 -DBEHAVES=$i -DNAME="\"$behaves\"" -I ffi -framework CoreFoundation ffi/plugin_test_vst3.c -o $out/$behaves.vst3/Contents/MacOS/$behaves &
    i=$((i + 1))
done
# A plugin gets two seconds here, or the one that hangs would take half a minute.
[[ -n ${1:-} ]] && { seconds=30; most=500 } || { seconds=2; most=13 }
scripts/build-checker.sh $out/crimsound-plugin-check -DCHECK_SECONDS=$seconds &
xcrun clang $flags -DCHECK_SECONDS=$seconds -DMOST_CHECKS=$most -DNO_CRASH_REPORTS \
    ffi/plugin_check.m ffi/plugin_kit.m ffi/plugin_note.m ffi/plugins.m ffi/plugin_au.m ffi/plugin_vst3.m ffi/plugin_window.m ffi/vst3_host.m ffi/plugin_tests.m \
    -framework AppKit -framework AudioToolbox -framework AVFoundation -framework CoreAudio -framework CoreAudioKit -framework Foundation -o $out/tests
wait
# The bundles say "noise" to see that it does not get into a report.
[[ -n ${1:-} ]] && { $out/tests $out $1; exit }
$out/tests $out > $out/said 2>&1 || { grep -v '^noise$' $out/said >&2; exit 1 }
