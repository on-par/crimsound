#!/bin/zsh
# Builds crimsound-listener, which turns speech into text for the app: build-listener.sh OUTPUT. The app looks for it beside
# itself, and only on macOS 26 and later.
set -euo pipefail
out=${1:A}
cd "${0:A:h}/.."
mkdir -p ${out:h}
work=$(mktemp -d)
trap 'rm -rf $work' EXIT
cp listener/listener.swift $work/main.swift # top-level code is only allowed in a file of that name
xcrun swiftc -O -swift-version 5 -target arm64-apple-macosx26.0 $work/main.swift -o $out
