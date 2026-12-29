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
# Demucs names these for reading and writing files and for finding models, which split.py does without.
printf '%s\n' "sphn; sys_platform == 'never'" "lameenc; sys_platform == 'never'" "huggingface-hub; sys_platform == 'never'" >overrides.txt
"$uv" pip install --quiet -p env/bin/python --exclude-newer 2026-12-14 --override overrides.txt demucs==4.1.0 soundfile==0.14.0

# The model of Demucs's author, in a format that holds numbers and no code.
download htdemucs.safetensors d9fa14133cfcc034a6758923bb3a8ca9f8dfd0b582134643bbf83f72c17576dd 84025440 \
    https://huggingface.co/adefossez/HTDemucs/resolve/cbc8a9b1a87023b7fd74e7b3412e6321c0eab003/955717e8.safetensors \
    "Downloading the model"

echo "Checking that it works"
env/bin/python -I -c 'import julius, soundfile, torch, demucs.apply; from demucs.hf import load_safetensors_model; load_safetensors_model("htdemucs.safetensors")'
rm -rf cache overrides.txt
cp "$here/split.py" split.py.new
mv split.py.new split.py
echo "Stem splitting is ready"
