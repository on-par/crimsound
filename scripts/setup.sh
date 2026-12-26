#!/bin/zsh
# Prepares this Mac to build CrimSound: checks the tools, installs Blood if there is none, and fetches
# the packages. Safe to run again. LAME names another folder with lib/libmp3lame.0.dylib.
set -euo pipefail
cd "${0:A:h}/.."
wanted=0.0.22 # the version package.lock is locked to
LAME=${LAME:-/opt/homebrew/opt/lame}
path=($HOME/.blood/bin $path) # as in the Makefile

fail() { echo "setup: $1" >&2; exit 1 }

if [[ $(uname) == Linux ]]; then # only for make verify-portable: the apps need a Mac
    for tool in clang git curl; do
        command -v $tool >/dev/null || fail "$tool is missing. Install it with your package manager"
    done
else
    # /usr/bin has stand-ins for the command line tools even where those are not installed: xcrun tells.
    tools=$(xcode-select -p) || fail "the Xcode Command Line Tools are missing (xcode-select -p: status $?). Run: xcode-select --install"
    for tool in clang vtool otool install_name_tool git; do
        xcrun --find $tool >/dev/null || fail "$tool is missing from $tools (xcrun --find: status $?). Run: xcode-select --install"
    done
    for tool in codesign plutil sips iconutil curl; do
        command -v $tool >/dev/null || fail "$tool is missing. It is part of macOS: check that /usr/bin is on your PATH"
    done
    echo "setup: build tools found in $tools"
    [[ -f $LAME/lib/libmp3lame.0.dylib ]] ||
        echo "setup: note: no $LAME/lib/libmp3lame.0.dylib. Only MP3 export needs it; to add it: brew install lame"
fi

if ! command -v blood >/dev/null; then
    echo "setup: Blood not found, installing $wanted"
    tmp=$(mktemp -d) || fail "could not make a temporary folder (mktemp: status $?)"
    trap 'rm -rf $tmp' EXIT
    curl -fsSL -o $tmp/install.sh https://raw.githubusercontent.com/anomalyco/blood/v$wanted/tools/install/install.sh ||
        fail "downloading the Blood installer failed (curl: status $?)"
    sh $tmp/install.sh --version $wanted || fail "installing Blood $wanted failed (install.sh: status $?)"
    rehash
    command -v blood >/dev/null || fail "the installer finished, but blood is neither in ~/.blood/bin nor on your PATH"
fi

version=$(blood --version) || fail "Blood does not run (blood --version: status $?). It is at $(command -v blood)"
echo "setup: $version, at $(command -v blood)"
[[ ${${=version}[2]:-} == $wanted ]] ||
    echo "setup: warning: CrimSound is written for Blood $wanted, but this is $version. Leaving it as it is; the build may fail" >&2

blood pkg fetch || fail "fetching the packages failed (blood pkg fetch: status $?)"
[[ $(uname) == Linux ]] && echo "setup: done. Next: make verify-portable" || echo "setup: done. Next: make run, or make app"
