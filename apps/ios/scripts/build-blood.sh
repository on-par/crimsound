#!/bin/zsh
# Xcode runs this before it compiles the host. Puts into DERIVED_FILE_DIR what the host is built with:
# libcompanion.a and BloodApp.h, compiled from the Blood code, and `ui`, a link to Blood's package with its UIKit code.
set -euo pipefail
cd "${0:A:h}/../../.."
path=($HOME/.blood/bin $path) # as in the Makefile
command -v blood >/dev/null || { echo "error: Blood not found: run make setup in $PWD" >&2; exit 1 }

case ${PLATFORM_NAME:?Xcode sets this} in
    iphonesimulator) target=ios-sim-arm64 ;;
    iphoneos) target=ios-arm64 ;;
    *) echo "error: no Blood target for $PLATFORM_NAME" >&2; exit 1 ;;
esac
out=${DERIVED_FILE_DIR:?Xcode sets this}
mkdir -p $out

# The version that package.lock is locked to.
ui=$(blood pkg info ui | sed -n 's/^ *cached: //p')
[[ -f $ui/ios/BloodViewController.m ]] || { echo "error: Blood's ui package is not here: run make setup in $PWD" >&2; exit 1 }
ln -sfn ${ui:A} $out/ui # blood gives a path from here

# Xcode's settings for the C compiler are not meant for Blood.
env -i HOME=$HOME PATH=$PATH TMPDIR=${TMPDIR:-/tmp} ${DEVELOPER_DIR:+DEVELOPER_DIR=$DEVELOPER_DIR} \
    blood build companion --emit staticlib --target $target --emit-header $out/BloodApp.h -o $out/libcompanion.a
