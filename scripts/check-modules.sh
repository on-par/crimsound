#!/bin/zsh
# Checks which modules use which. A module is a folder of src/ or packages/. Blood itself does not refuse
# a package that uses what its package.blood leaves out, so this does.
#
#   scripts/check-modules.sh           fails if a package uses the app, or a module uses one it did not before
#   scripts/check-modules.sh --write   accepts the uses there are now, in scripts/module-deps.txt
set -euo pipefail
export LC_ALL=C
cd "${0:A:h}/.."
path=($HOME/.blood/bin $path) # as in the Makefile
list=scripts/module-deps.txt

deps=$(blood map --deps --limit 100000) || { echo "modules: blood map failed (status $?)" >&2; exit 1 }
now=$(print -r -- $deps | sed -nE 's/^((src|packages)[^ ]*) -> ((src|packages)[^ ]*) \([0-9]+\)$/\1 -> \3/p' | sort -u)
[[ -n $now ]] || { echo "modules: blood map --deps listed no modules. Its output may have changed" >&2; exit 1 }

upward=$(print -r -- $now | grep -E '^packages/[^ ]* -> src' || true)
if [[ -n $upward ]]; then
    echo "modules: packages must not use the app:" >&2
    print -r -- $upward | sed 's/^/  /' >&2
    exit 1
fi

if [[ ${1:-} == --write ]]; then
    print -r -- $now > $list
    echo "modules: wrote $list"
    exit
fi

fresh=$(comm -13 <(sort -u $list) <(print -r -- $now))
if [[ -n $fresh ]]; then
    echo "modules: these uses are new:" >&2
    print -r -- $fresh | sed 's/^/  /' >&2
    echo "Do without them if you can. If they belong there, run scripts/check-modules.sh --write and commit $list" >&2
    exit 1
fi
gone=$(comm -23 <(sort -u $list) <(print -r -- $now))
[[ -z $gone ]] || { echo "modules: no longer needed in $list (--write takes them out):"; print -r -- $gone | sed 's/^/  /' }
echo "modules: ok"
