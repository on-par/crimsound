#!/bin/bash
# Optional installation. The renderer itself needs no network access.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
home="$HOME/Library/Application Support/CrimSound/Vocals"
mkdir -p "$home"
cd "$home"
if [[ ! -x env/bin/python ]]; then uv venv --python 3.11 env; fi
uv pip install -p env/bin/python praat-parselmouth==0.4.7 \
  'warble @ https://github.com/erz0r/warble/archive/c5b692adc89c963c9a81ecbba9d3fff9c46759bc.zip'

download() {
    local file=$1 sha=$2 url=$3
    if ! echo "$sha  $file" | shasum -a 256 -c - >/dev/null 2>&1; then
        curl --fail --location --retry 2 "$url" -o "$file.part"
        echo "$sha  $file.part" | shasum -a 256 -c -
        mv "$file.part" "$file"
    fi
}
download Chiaki.zip 2fe632a2b28c7151422da4b1c9d706477717b1d86bbd69615d5c3c33ad6540b3 \
    https://huggingface.co/chiakic/chiaki-diffsinger/resolve/284a6806999769eb1f5845c725583246ca10fcb3/Chiaki.zip
unzip -qo Chiaki.zip -d bank
download vec-768-layer-12.onnx b3886e7dff1495cda514f94f4680a7b1261e05d6929f5c764cdb17934b413c2a \
    https://huggingface.co/ozada/onnx_rvc/resolve/73aba2944d5e02d7b64b99cb9fb6efb6d0ad0eea/vec-768-layer-12.onnx
install -m 644 "$here/render.py" render.py
echo "Ready. Enable Local vocals in Settings > Labs."
