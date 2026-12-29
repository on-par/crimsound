#!/bin/bash
# Installs what local vocals need, in a folder of their own. CrimSound runs this when the user agrees to it
# (ffi/local_setup.m), and it works from a terminal too. It needs neither Homebrew nor Xcode, and what an
# interrupted run has downloaded is used by the next one.
# Every line of its output is a step: what to tell the user and, after tabs, the file that grows and its size.
# render.py is put in place last: CrimSound takes it as the sign that all is there.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
home="$HOME/Library/Application Support/CrimSound/Vocals"
mkdir -p "$home"
cd "$home"
rm -f render.py

source "$here/../local/install.sh"

echo "Preparing the singing software"
find_uv
# Always a new one: a run that was cut off may have left half of it.
rm -rf env
"$uv" venv --quiet --python 3.11 env
# Warble names these two, but not for singing, and pyworld would need a compiler.
printf '%s\n' "pyworld; sys_platform == 'never'" "matplotlib; sys_platform == 'never'" >overrides.txt
"$uv" pip install --quiet -p env/bin/python --exclude-newer 2026-12-27 --override overrides.txt \
    praat-parselmouth==0.4.7 \
    'warble @ https://github.com/erz0r/warble/archive/c5b692adc89c963c9a81ecbba9d3fff9c46759bc.zip'

if [[ ! -f bank/.complete ]]; then
    download Chiaki.zip 2fe632a2b28c7151422da4b1c9d706477717b1d86bbd69615d5c3c33ad6540b3 451352979 \
        https://huggingface.co/chiakic/chiaki-diffsinger/resolve/284a6806999769eb1f5845c725583246ca10fcb3/Chiaki.zip \
        "Downloading the singer"
    echo "Unpacking the singer"
    unzip -qo Chiaki.zip -d bank
    touch bank/.complete
    rm Chiaki.zip
fi
download vec-768-layer-12.onnx b3886e7dff1495cda514f94f4680a7b1261e05d6929f5c764cdb17934b413c2a 377655729 \
    https://huggingface.co/ozada/onnx_rvc/resolve/73aba2944d5e02d7b64b99cb9fb6efb6d0ad0eea/vec-768-layer-12.onnx \
    "Downloading the voice converter"

echo "Checking that it works"
env/bin/python -I -c 'import onnxruntime, parselmouth, scipy.signal, soundfile, warble.score, warble.sing'
rm -rf cache overrides.txt
cp "$here/render.py" render.py.new
mv render.py.new render.py
echo "Local vocals are ready"
