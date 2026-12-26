#!/bin/zsh
# Tests the MCP server's socket without the app: who gets in, and what a hostile program can do. `make test-gate`.
set -euo pipefail
cd "${0:A:h}/.."
# Not $TMPDIR: a socket's path has at most 103 bytes.
out=$(mktemp -d /tmp/gate.XXXXXX)
trap 'rm -rf $out' EXIT
# The test says whose connection it is, as nobody can be another user here.
xcrun clang -std=c17 -fobjc-arc -Wall -Wextra -Werror -fsanitize=address,undefined -Dgetpeereid=test_peer -I ffi ffi/gate.m ffi/gate_tests.c -o $out/tests
$out/tests $out/s
