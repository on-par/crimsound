#!/bin/zsh
# Checks which modules use which. A module is a folder of an app's src/ or of packages/. Blood itself refuses
# only a package that uses what its package.blood leaves out, and knows nothing of an app's modules.
#
#   scripts/check-modules.sh           fails if a package uses an app, an app another app, or a module uses one it did not before
#   scripts/check-modules.sh --write   accepts the uses there are now, in scripts/module-deps.txt
set -euo pipefail
export LC_ALL=C
cd "${0:A:h}/.."
path=($HOME/.blood/bin $path) # as in the Makefile
list=scripts/module-deps.txt

deps=$(blood map --deps --limit 100000) || { echo "modules: blood map failed (status $?)" >&2; exit 1 }
now=$(print -r -- $deps | sed -nE 's/^((apps|packages)\/[^ ]*) -> ((apps|packages)\/[^ ]*) \([0-9]+\)$/\1 -> \3/p' | sort -u)
[[ -n $now ]] || { echo "modules: blood map --deps listed no modules. Its output may have changed" >&2; exit 1 }

upward=$(print -r -- $now | grep -E '^packages/[^ ]* -> apps/' || true)
if [[ -n $upward ]]; then
    echo "modules: packages must not use an app:" >&2
    print -r -- $upward | sed 's/^/  /' >&2
    exit 1
fi

# The two apps are the first folders below apps/ on either side.
across=$(print -r -- $now | awk '{ split($1, a, "/"); split($3, b, "/") } a[1] == "apps" && b[1] == "apps" && a[2] != b[2]')
if [[ -n $across ]]; then
    echo "modules: an app must not use another app. What both need belongs in packages/:" >&2
    print -r -- $across | sed 's/^/  /' >&2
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
