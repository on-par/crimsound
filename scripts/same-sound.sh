#!/bin/zsh
# Checks that a change leaves every sound as it was, to the last bit: renders every instrument and every effect, and a song
# with what the engine does around them, at BASE and at HEAD, and compares the files.
#
#   scripts/same-sound.sh [BASE]     BASE is origin/main unless given. HEAD's changes must be committed
#
# It starts no app and opens no window. BASE is a clone of its own in build/same-sound, kept from one run to the next.
set -euo pipefail
export LC_ALL=C
cd "${0:A:h}/.."
path=($HOME/.blood/bin $path) # as in the Makefile
repo=$PWD
base=${1:-origin/main}

[[ -z $(git status --porcelain) ]] || { echo "same-sound: commit your changes first: it compares commits" >&2; exit 1 }
before=$(git rev-parse --verify --quiet "$base^{commit}") || { echo "same-sound: there is no commit $base" >&2; exit 1 }
after=$(git rev-parse HEAD)
work=$repo/build/same-sound
mkdir -p $work

# render NAME COMMIT: writes what was heard to $work/NAME.txt, unless that is there from the same commit and the same test.
render() {
    local tree=$work/$1 made="$2 $(shasum scripts/same-sound/same_sound_tests.blood)"
    [[ -f $work/$1.made && $(<$work/$1.made) == $made ]] && return
    [[ -d $tree/.git ]] || git clone -q --shared --no-checkout $repo $tree
    git -C $tree fetch -q origin $2 2>/dev/null || true
    git -C $tree checkout -q --detach $2
    cp $repo/scripts/same-sound/same_sound_tests.blood $tree/apps/ios/src/player/
    rm -f $tree/same-sound-*.txt(N)
    (cd $tree && blood test --release apps/ios/src/player/same_sound_tests.blood -k "same sound:" --timeout 110) >$work/$1.log 2>&1 \
        || { echo "same-sound: rendering $2 failed:" >&2; tail -30 $work/$1.log >&2; exit 1 }
    rm $tree/apps/ios/src/player/same_sound_tests.blood
    cat $tree/same-sound-*.txt >$work/$1.txt
    print -r -- $made >$work/$1.made
}

echo "same-sound: $base (${before[1,7]}) with HEAD (${after[1,7]})"
render before $before
render after $after
diff $work/before.txt $work/after.txt || { echo "same-sound: it does NOT sound the same" >&2; exit 1 }
echo "same-sound: the same ($(grep -c bytes $work/after.txt) files to the last byte)"
