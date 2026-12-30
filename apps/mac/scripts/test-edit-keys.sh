#!/bin/zsh
# Tests whose the keys of the Edit menu are, without the app, a window on the screen or the clipboard. `make test-edit-keys`.
set -euo pipefail
cd "${0:A:h}/.."
out=$(mktemp -d)
trap 'rm -rf $out' EXIT
xcrun clang -fobjc-arc -Wall -Wextra -Werror -I ffi ffi/shell.m ffi/edit_key_tests.m -framework Cocoa -framework QuartzCore -framework UniformTypeIdentifiers -o $out/tests
$out/tests
