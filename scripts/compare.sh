#!/bin/zsh
# Checks that a change which should change nothing, such as moving files, did not: builds, tests, bundles
# and starts CrimSound as it was at BASE and as it is at HEAD, each in a fresh clone, and compares them.
#
#   scripts/compare.sh [BASE]          BASE is origin/main unless given. HEAD's changes must be committed
#   NO_LAUNCH=1 scripts/compare.sh     without starting the app, where there is no screen
#
# It knows the layout before the monorepo, with the Mac app at the root, and the one with it in apps/mac.
# The app starts with a home folder of its own, so it sees neither your settings nor your recovery files.
set -euo pipefail
export LC_ALL=C
cd "${0:A:h}/.."
path=($HOME/.blood/bin $path) # as in the Makefile
repo=$PWD
base=${1:-origin/main}

[[ -z $(git status --porcelain) ]] || { echo "compare: commit your changes first: it compares commits" >&2; exit 1 }
before=$(git rev-parse --verify --quiet "$base^{commit}") || { echo "compare: there is no commit $base" >&2; exit 1 }
after=$(git rev-parse HEAD)
[[ $before != $after ]] || { echo "compare: $base is HEAD: there is nothing to compare" >&2; exit 1 }

work=$(mktemp -d)
work=${work:A}
trap 'rm -rf $work' EXIT

# Paths of both layouts, written the same.
same_paths() { sed -E "s#$1#TREE#g; s#(^|[ /])apps/mac/#\1#g" }

# started NAME FOLDER COMMAND...: starts the app, waits for its window, stops it, and keeps what it logged
# about its icon, its project and its window.
started() {
    local name=$1 folder=$2 log=$out/$1.log pid
    shift 2
    ( cd $folder && CFFIXED_USER_HOME=$home exec "$@" ) >$log 2>&1 &
    pid=$!
    repeat 300; do
        grep -q 'op=window.open' $log && break
        kill -0 $pid 2>/dev/null || break
        sleep 0.1
    done
    # `make run` is the parent of the app.
    pkill -P $pid 2>/dev/null || kill $pid 2>/dev/null || true
    wait $pid 2>/dev/null || true
    grep -q 'op=window.open status=0' $log || { echo "compare: $name opened no window:" >&2; tail -20 $log >&2; return 1 }
    print "== $name"
    grep -E 'op=(app\.start|app\.icon|project\.[a-z_]+|window\.open) ' $log | same_paths $tree
}

# measure NAME COMMIT: writes what can be compared to $work/NAME.
measure() {
    local tree=$work/$1-tree out=$work/$1 home=$work/$1-home mac=. app
    mkdir -p $out $home
    git clone -q --shared --no-checkout $repo $tree
    cd $tree
    git checkout -q --detach $2
    [[ -d apps/mac ]] && mac=apps/mac
    make verify >$out/make.log 2>&1 && make bundle >>$out/make.log 2>&1 || { echo "compare: make verify or make bundle failed at $1:" >&2; tail -30 $out/make.log >&2; return 1 }

    # Which files there are, not what is in them: an edit shows in the rest.
    git ls-files $mac/src $mac/ffi $mac/assets packages | same_paths $tree | sort >$out/files.txt
    { blood test --list | sed -nE 's/ \(depth .*//p' | sort; grep -oE 'passed=[0-9]+ failed=[0-9]+ skipped=[0-9]+' $out/make.log } >$out/tests.txt
    same_paths $tree <scripts/module-deps.txt | sort >$out/modules.txt

    # The size of the machine code, every symbol, and the libraries.
    app=build/CrimSound.app
    {
        size -m build/crimsound | grep 'Section __text:'
        nm build/crimsound | sed -E 's/^[0-9a-f ]{17}//' | sort
        otool -L build/crimsound | tail -n +2
    } >$out/program.txt
    {
        (cd $app && find . | sort)
        # The version is the number of commits.
        plutil -convert xml1 -o - $app/Contents/Info.plist | sed '/CFBundleVersion/{n;s/>.*</>COMMITS</;}'
        codesign -d --entitlements - --xml $app 2>/dev/null
        print
        (cd $app/Contents && shasum -a 256 Resources/**/*(.))
    } >$out/bundle.txt

    [[ -z ${NO_LAUNCH:-} ]] || return 0
    # A project that is there and the last one used. The bundle opens it. A start in the repository must
    # not: it belongs to projects/default there, which nothing but the log's silence shows.
    local song=$home/Song
    mkdir -p $song "$home/Library/Application Support/CrimSound"
    print '{"version":7,"bpm":120,"metronome":false,"loop_on":false,"loop_from":0,"loop_to":4,"master_db":0,
        "tracks":[{"name":"Keys","kind":"midi","db":0,"pan":0,"mute":false,"solo":false}],"clips":[],
        "midi_clips":[{"track":0,"start":0,"len":3840,"notes":[{"start":0,"len":960,"pitch":60,"velocity":100}]}]}' >$song/project.json
    print -r -- "{\"last\":\"$song\",\"reopen\":true}" >"$home/Library/Application Support/CrimSound/settings.json"
    {
        started run $tree make run
        started run-project $tree make run PROJECT=$song
        started bundle / $tree/$app/Contents/MacOS/CrimSound
    } | sed "s#$home#HOME#g" >$out/launch.txt
}

echo "compare: $base (${before[1,7]}) with HEAD (${after[1,7]})"
measure before $before & first=$!
measure after $after & second=$!
failed=0
wait $first || failed=1
wait $second || failed=1
(( ! failed )) || exit 1

for facts in files tests modules program bundle launch; do
    [[ -f $work/after/$facts.txt ]] || { echo "compare: $facts: SKIPPED (NO_LAUNCH)"; continue }
    if diff -u $work/before/$facts.txt $work/after/$facts.txt >$work/$facts.diff; then
        echo "compare: $facts: same ($(wc -l <$work/after/$facts.txt | tr -d ' ') lines)"
    else
        echo "compare: $facts: DIFFERENT"
        sed 's/^/    /' $work/$facts.diff | head -60
        failed=1
    fi
done
(( ! failed )) || { echo "compare: not the same. Is every difference meant?" >&2; exit 1 }
echo "compare: ok"
