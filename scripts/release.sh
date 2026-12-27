#!/bin/bash
# A release in one command that asks nothing: the Mac app, signed and notarized, and the iPhone app, to TestFlight.
# For T3 Code and people alike. docs/release.md has what it needs, and the summary it ends with.
set -euo pipefail
cd "$(dirname "$0")/.."
PROG=release
source scripts/release-lib.sh

usage() {
    cat <<'TEXT'
Usage: scripts/release.sh [--mac | --ios | --all] [--version X.Y.Z] [--build N] [--skip-upload] [--dry-run]
  --mac, --ios, --all  what to release. Without one of them: all
  --version            the version of what is built. Without it, each app has its own from its project
  --build              the build number of both. Without it: the number of commits up to HEAD
  --skip-upload        iPhone: archive and .ipa, no upload. The Mac app is notarized all the same
  --dry-run            only checks that all is there that the release needs
TEXT
}

mac= ios= version= build= skip= dry=
while [[ $# -gt 0 ]]; do
    case $1 in
        --mac) mac=1; shift ;;
        --ios) ios=1; shift ;;
        --all) mac=1 ios=1; shift ;;
        --version) need_value "$@"; version=$2; shift 2 ;;
        --build) need_value "$@"; build=$2; shift 2 ;;
        --skip-upload) skip=1; shift ;;
        --dry-run) dry=1; shift ;;
        -h | --help) usage; exit 0 ;;
        *) usage >&2; fail "unknown argument $1" ;;
    esac
done
if [[ -z $mac && -z $ios ]]; then mac=1 ios=1; fi

mkdir -p build/release
RELEASE_RESULTS=$(mktemp build/release/results.XXXXXX)
RELEASE_RESULTS=$PWD/$RELEASE_RESULTS
export RELEASE_RESULTS

# Printed however it ends. The children's own lines are in between.
mac_status=not-attempted ios_status=not-attempted finished=
summary() {
    local code=$?
    trap - EXIT
    if [[ $code -eq 0 && -z $finished ]]; then code=1; fi # bash 3.2 says 0 here when a signal ended it
    if [[ $ios_status != ok ]] && ! grep -q '^ios_testflight=' "$RELEASE_RESULTS"; then echo "ios_testflight=not-attempted" >>"$RELEASE_RESULTS"; fi
    {
        echo "release_status=$([[ $code -eq 0 ]] && echo ok || echo failed)"
        echo "release_dry_run=$([[ -n $dry ]] && echo yes || echo no)"
        echo "release_commit=$commit"
        echo "release_dirty=$dirty"
        echo "release_build=$build"
        echo "mac_status=$mac_status"
        echo "ios_status=$ios_status"
        cat "$RELEASE_RESULTS"
    } >build/release/summary.txt
    rm -f "$RELEASE_RESULTS"
    echo
    echo "=== CrimSound release ==="
    cat build/release/summary.txt
    exit "$code"
}
commit=$(git rev-parse HEAD)
dirty=no
if [[ -n $(git status --porcelain) ]]; then
    dirty=yes
    warn "there are changes that are not committed: they go into this release"
fi
trap summary EXIT

check_version "$version"
check_build "$build"
build=${build:-$(next_build)}

arguments=()
if [[ -n $version ]]; then arguments+=(--version "$version"); fi
mac_release=(./apps/mac/scripts/release.sh --build "$build" ${arguments[@]+"${arguments[@]}"})
ios_release=(./apps/ios/scripts/testflight.sh --build-number "$build" ${arguments[@]+"${arguments[@]}"})
if [[ -n $skip ]]; then ios_release+=(--skip-upload); fi

# Both are checked before either is built.
if [[ -n $mac ]]; then
    "${mac_release[@]}" --check || { mac_status=not-ready; fail "the Mac release lacks something: see above"; }
    mac_status=ready
fi
if [[ -n $ios ]]; then
    "${ios_release[@]}" --check || { ios_status=not-ready; fail "the iPhone release lacks something: see above"; }
    ios_status=ready
fi
if [[ -n $dry ]]; then
    say "dry run: nothing was built or sent"
    finished=1
    exit 0
fi
: >"$RELEASE_RESULTS" # they say it again

if [[ -n $mac ]]; then
    mac_status=failed
    "${mac_release[@]}" || fail "the Mac release failed: see above"
    mac_status=ok
fi
if [[ -n $ios ]]; then
    ios_status=failed
    "${ios_release[@]}" || fail "the iPhone release failed: see above"
    ios_status=ok
fi
finished=1
