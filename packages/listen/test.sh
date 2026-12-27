#!/bin/zsh
# Tests that no words are lost when a recognizer starts anew: ffi/heard.h, without the app or a microphone. `make test-heard`.
set -euo pipefail
cd "${0:A:h}"
out=$(mktemp -d)
trap 'rm -rf $out' EXIT
xcrun clang -std=c17 -fobjc-arc -Wall -Wextra -Werror ffi/heard_tests.m -framework Foundation -o $out/tests
$out/tests
