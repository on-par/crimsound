#!/bin/zsh
# Builds crimsound-plugin-check, which tries plugins for the app: build-checker.sh OUTPUT [FLAGS FOR CLANG...]. The app
# looks for it beside itself.
set -euo pipefail
out=${1:A}
shift
cd "${0:A:h}/.."
mkdir -p ${out:h}
xcrun clang -std=c17 -fobjc-arc -Wall -Wextra -Werror -O2 -mmacosx-version-min=15.0 $@ -I ffi \
    checker/checker.m ffi/plugin_kit.m ffi/plugin_au.m ffi/plugin_vst3.m ffi/vst3_host.m \
    -framework AppKit -framework AudioToolbox -framework AVFoundation -framework CoreAudio -framework CoreAudioKit -framework Foundation -o $out
