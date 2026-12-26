#!/bin/zsh
# Tests on the Mac how the iPhone app reads and replaces project files, by cutting it off in the middle: `make test-ios-files`.
set -euo pipefail
cd "${0:A:h}/.."
out=$(mktemp -d)
trap 'rm -rf $out' EXIT
xcrun clang -std=gnu23 -fobjc-arc -Wall -Wextra -Werror -framework Foundation -I host host/project_folder.m host/project_folder_tests.m -o $out/tests
$out/tests $out
