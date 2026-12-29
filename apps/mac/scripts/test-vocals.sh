#!/bin/zsh
# Tests vocals/setup.sh and stems/setup.sh without a network: curl, uv and shasum are stand-ins. `make test-vocals`.
set -euo pipefail
setup=${0:A:h}/../vocals/setup.sh
out=$(mktemp -d)
trap 'rm -rf $out' EXIT
vocals="$out/home/Library/Application Support/CrimSound/Vocals"
mkdir -p $out/bin $out/home

# A download is whole once it says so. `offline` cuts it off after half of it.
cat >$out/bin/curl <<'S'
#!/bin/bash
while [[ $# -gt 1 ]]; do [[ $1 == --output ]] && file=$2; shift; done
echo "$file" >>"$FAKE/fetched"
if [[ -e $FAKE/offline ]]; then printf 'ha' >>"$file"; echo "curl: no connection" >&2; exit 6; fi
if [[ -s $file ]]; then printf 'lf' >>"$file"; else printf 'half' >"$file"; fi
S
cat >$out/bin/shasum <<'S'
#!/bin/bash
read -r _ file
[[ $(cat "$file") == half ]]
S
cat >$out/bin/uv <<'S'
#!/bin/bash
[[ $1 == venv ]] || exit 0
mkdir -p env/bin
printf '#!/bin/bash\n[[ ! -e "$FAKE/broken" ]]\n' >env/bin/python
chmod +x env/bin/python
S
printf '#!/bin/bash\nmkdir -p bank/Chiaki\n' >$out/bin/unzip
chmod +x $out/bin/*

run() { FAKE=$out HOME=$out/home PATH=$out/bin:/usr/bin:/bin bash ${1:-$setup} >$out/steps 2>$out/log }
bad() { echo "test-vocals: $1" >&2; cat $out/steps $out/log >&2; exit 1 }

touch $out/offline
run && bad "a download that was cut off passed"
[[ ! -e $vocals/render.py ]] || bad "it looks ready without the singer"
[[ $(cat $vocals/Chiaki.zip.part) == ha ]] || bad "what had arrived is gone"
grep -q $'^Downloading the singer\tChiaki.zip.part\t451352979$' $out/steps || bad "the step does not say what grows"

rm $out/offline
touch $out/broken
run && bad "software that does not start passed"
[[ ! -e $vocals/render.py ]] || bad "it looks ready though it does not start"

rm $out/broken $out/fetched
run || bad "it did not finish"
cmp -s $vocals/render.py ${setup:h}/render.py || bad "the renderer is not there"
[[ ! -e $out/fetched ]] || bad "it downloaded again what was there"
[[ ! -e $vocals/Chiaki.zip && ! -e $vocals/cache ]] || bad "it left what is not needed"

# An installation that is run again and fails is no longer ready, instead of half there.
touch $out/broken
run && bad "a broken second run passed"
[[ ! -e $vocals/render.py ]] || bad "a broken second run looks ready"

# The splitter into stems keeps to the same.
stems=${0:A:h}/../stems/setup.sh
there="$out/home/Library/Application Support/CrimSound/Stems"
rm $out/broken
touch $out/offline
run $stems && bad "stems: a download that was cut off passed"
[[ ! -e $there/split.py && $(cat $there/htdemucs.safetensors.part) == ha ]] || bad "stems: it looks ready, or what had arrived is gone"
rm $out/offline
run $stems || bad "stems: it did not finish"
cmp -s $there/split.py ${stems:h}/split.py || bad "stems: the splitter is not there"
[[ -e $there/htdemucs.safetensors && ! -e $there/cache ]] || bad "stems: the model is missing, or it left what is not needed"
touch $out/broken
run $stems && bad "stems: a broken second run passed"
[[ ! -e $there/split.py ]] || bad "stems: a broken second run looks ready"
echo "test-vocals: ok"
