#!/bin/zsh
# Tests what speech.m makes of crimsound-listener, with one that only pretends and without a microphone. `make test-listener`.
# With `real` it is the real one, which hears a voice of this Mac, and downloads its model if it is not there.
set -euo pipefail
cd "${0:A:h}/.."
out=$(mktemp -d)
trap 'rm -rf $out' EXIT
xcrun clang -std=c17 -fobjc-arc -Wall -Wextra -Werror -Wno-unused-function -I ffi ffi/listener_tests.m -framework Cocoa -framework AudioToolbox -framework AVFoundation -framework Speech -o $out/tests
if [[ ${1:-} == real ]]; then
    scripts/build-listener.sh $out/crimsound-listener
    say -v Samantha -o $out/voice.aiff "Four bars of mellow chords at ninety two beats per minute."
    afconvert -f WAVE -d LEF32@48000 -c 1 $out/voice.aiff $out/voice.wav
    $out/tests $out/voice.wav
else
    cp scripts/pretend-listener.sh $out/crimsound-listener
    $out/tests
fi
