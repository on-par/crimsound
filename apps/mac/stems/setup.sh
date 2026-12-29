#!/bin/bash
# Installs what splitting songs into stems needs, in a folder of its own. CrimSound runs this when the user agrees to it
# (ffi/local_setup.m), and it works from a terminal too. It needs neither Homebrew nor Xcode.
# Every line of its output is a step: what to tell the user and, after tabs, the file that grows and its size.
# split.py is put in place last: CrimSound takes it as the sign that all is there.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
home="$HOME/Library/Application Support/CrimSound/Stems"
mkdir -p "$home"
cd "$home"
rm -f split.py
source "$here/../local/install.sh"

echo "Installing the splitter"
find_uv
# Always a new one: a run that was cut off may have left half of it.
rm -rf env
"$uv" venv --quiet --python 3.11 env
# Demucs names these for reading and writing files, which split.py does without.
printf '%s\n' "sphn; sys_platform == 'never'" "lameenc; sys_platform == 'never'" >overrides.txt
"$uv" pip install --quiet -p env/bin/python --exclude-newer 2026-12-14 --override overrides.txt demucs==4.1.0 transformers==5.27.1 soundfile==0.14.0

# The models are in a format that holds numbers and no code. Two are of Demucs's author: one for vocals, drums and bass,
# and one that knows guitar and piano too. The third names the instruments it hears.
download htdemucs.safetensors d9fa14133cfcc034a6758923bb3a8ca9f8dfd0b582134643bbf83f72c17576dd 84025440 \
    https://huggingface.co/adefossez/HTDemucs/resolve/cbc8a9b1a87023b7fd74e7b3412e6321c0eab003/955717e8.safetensors \
    "Downloading the first model"
download htdemucs6.safetensors d2a1745f0744721f6b8ca5bf469b67c651ea5ed1b52998cab033b2158609d411 54885744 \
    https://huggingface.co/adefossez/HTDemucs-6s/resolve/3c5ee475be622df764938de97e4281a7b07ffa58/5c90dfd2.safetensors \
    "Downloading the second model"
mkdir -p tagger
download tagger/model.safetensors ae0c1e2ad4e1381d851fa9bf298ba13ebc9c5a914cdee2dbe427a6583869924d 346404948 \
    https://huggingface.co/MIT/ast-finetuned-audioset-10-10-0.4593/resolve/f826b80d28226b62986cc218e5cec390b1096902/model.safetensors \
    "Downloading what recognizes instruments"

echo "Checking that it works"
cp "$here/split.py" split.py.new
env/bin/python -I - <<'PY'
import importlib.machinery, importlib.util
loader = importlib.machinery.SourceFileLoader("split", "split.py.new")
split = importlib.util.module_from_spec(importlib.util.spec_from_loader("split", loader))
loader.exec_module(split)
for file in split.MODELS:
    split.load_safetensors_model(split.HOME / file)
split.recognizer()
PY
rm -rf cache overrides.txt __pycache__
mv split.py.new split.py
echo "Stem splitting is ready"
