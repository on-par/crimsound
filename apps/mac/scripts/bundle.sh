#!/bin/zsh
# Builds build/CrimSound.app from build/crimsound, build/crimsound-mcp and build/crimsound-plugin-check, which it compiles first unless SKIP_BUILD is set.
# BLOOD names another compiler command, LAME another folder with lib/libmp3lame.0.dylib.
set -euo pipefail
cd "${0:A:h}/../../.." # the repository: Blood's store and build/ are there
mac=apps/mac
program=build/crimsound
helper=build/crimsound-mcp
checker=build/crimsound-plugin-check
app=build/CrimSound.app
new=build/CrimSound.new
LAME=${LAME:-/opt/homebrew/opt/lame}

# Compiles all three at once. Blood lets one store serve one build at a time, and building two programs by turns in one
# makes it start over with each, so the helper has a store of its own in build/.
compile() {
    local store=.blood/store-main/k2-cache helper_log=$helper.log checker_log=$checker.log helper_pid checker_pid failed=0
    # Blood reads its store in small pieces, one after another, which can take minutes on an external disk. Reading the
    # large files from end to end first has them in memory. It only saves time, so it may fail.
    [[ ! -d $store ]] || { find $store -type f -size +512k -print0 | xargs -0 -n 1 -P 4 cat } >/dev/null 2>&1 &
    ${=BLOOD:-blood} --db build/helper-store build crimsound_mcp.main -o $helper >$helper_log 2>&1 & helper_pid=$!
    $mac/scripts/build-checker.sh $checker >$checker_log 2>&1 & checker_pid=$!
    ${=BLOOD:-blood} build daw.main -o $program || failed=1
    wait $helper_pid || failed=1
    wait $checker_pid || failed=1
    cat $helper_log $checker_log
    rm -f $helper_log $checker_log
    return $failed
}
mkdir -p build
[[ -n ${SKIP_BUILD:-} ]] || compile
for file in $program $helper $checker; do [[ -x $file ]] || { echo "bundle: $file is missing" >&2; exit 1 }; done

# Built beside its place, so that a failure leaves the last good one.
rm -rf $new
mkdir -p $new/Contents/{MacOS,Resources,Frameworks}
cp $program $new/Contents/MacOS/CrimSound
cp $helper $new/Contents/MacOS/crimsound-mcp
cp $checker $new/Contents/MacOS/crimsound-plugin-check
cp $mac/scripts/Info.plist $new/Contents/Info.plist
oldest=$(vtool -show-build $program | awk '$1 == "minos" { print $2; exit }')
plutil -replace LSMinimumSystemVersion -string $oldest $new/Contents/Info.plist
plutil -replace CFBundleVersion -string "$(git rev-list --count HEAD 2>/dev/null || echo 1)" $new/Contents/Info.plist
plutil -lint -s $new/Contents/Info.plist
printf 'APPL????' > $new/Contents/PkgInfo

# What installs local vocals and the splitter into stems when the user asks for them: see ffi/local_setup.m.
ditto $mac/vocals $new/Contents/Resources/Vocals
ditto $mac/stems $new/Contents/Resources/Stems
ditto $mac/local $new/Contents/Resources/local

# The voice of the guide track.
ditto packages/session/voice $new/Contents/Resources/Guide

icons=build/CrimSound.iconset
rm -rf $icons
mkdir $icons
for size in 16 32 128 256 512; do
    sips -z $size $size $mac/assets/crimsound-icon-1024.png --out $icons/icon_${size}x$size.png >/dev/null
    sips -z $((size * 2)) $((size * 2)) $mac/assets/crimsound-icon-1024.png --out $icons/icon_${size}x$size@2x.png >/dev/null
done
iconutil -c icns $icons -o $new/Contents/Resources/CrimSound.icns
rm -rf $icons

# LAME, and what it needs of Homebrew's, beside each other in Frameworks. Both are LGPL: they stay
# libraries of their own that anyone can replace, and their licences go along.
frameworks=$new/Contents/Frameworks
notices=$new/Contents/Resources/Licenses
bring() { # bring LIBRARY: copies it with its licence and finds its own libraries through itself
    local from=$1 file=${1:t} home=${1:h:h} part other
    [[ -e $frameworks/$file ]] && return
    cp $from $frameworks/$file
    chmod 644 $frameworks/$file
    install_name_tool -id @rpath/$file $frameworks/$file 2>/dev/null
    part=${file%%.*}
    mkdir -p $notices/${part#lib}
    for text in COPYING LICENSE AUTHORS README; do [[ -f $home/$text ]] && install -m 644 $home/$text $notices/${part#lib}/$text.txt; done
    otool -L $from | awk 'NR > 2 { print $1 }' | while read -r other; do
        [[ $other == /usr/lib/* || $other == /System/* ]] && continue
        [[ -f $other ]] || { echo "bundle: $file needs $other, which is missing" >&2; exit 1 }
        bring $other
        install_name_tool -change $other @loader_path/${other:t} $frameworks/$file 2>/dev/null
    done
}
# Where the built-in instruments' recordings come from.
mkdir -p $notices/Instruments
install -m 644 packages/engine/ffi/{FluidR3,FreePatsGuitar,PlusSounds,SalamanderGrandPiano}.txt $notices/Instruments/

if [[ -f $LAME/lib/libmp3lame.0.dylib ]]; then
    bring $LAME/lib/libmp3lame.0.dylib
    cp $mac/scripts/lgpl-notice.txt $notices/NOTICE.txt
else
    rmdir $frameworks
    echo "bundle: no $LAME/lib/libmp3lame.0.dylib, so this app exports no MP3 unless LAME is installed (brew install lame)"
fi

# Ad hoc, the libraries first. Without the hardened runtime, which would refuse other makers' plugins.
for file in $frameworks/*.dylib(N) $new/Contents/MacOS/{crimsound-mcp,crimsound-plugin-check}; do codesign --force --sign - $file; done
codesign --force --sign - --entitlements $mac/scripts/CrimSound.entitlements $new
codesign --verify --deep --strict $new

rm -rf $app
mv $new $app
echo "bundle: $app, $(du -sh $app | cut -f1 | tr -d ' '), for macOS $oldest and later"
