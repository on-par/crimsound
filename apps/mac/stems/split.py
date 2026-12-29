"""Splits a song into vocals, drums, bass and all the rest, on this Mac. Nothing is downloaded here.

split.py FOLDER WAV writes Vocals.wav, Drums.wav, Bass.wav and Other.wav into FOLDER, as long as WAV to the frame and at
its rate. Together they are WAV again. Each line of its output is how far it is, in percent."""
import random
import sys
from pathlib import Path

import julius
import numpy as np
import soundfile as sf
import torch
from demucs.apply import apply_model
from demucs.hf import load_safetensors_model

HOME = Path(__file__).resolve().parent
LONGEST = 15 * 60  # seconds: all of a song is in memory, several times over


def say(percent):
    print(min(int(percent), 100), flush=True)


def resampled(audio, rate, to, frames):
    if rate == to:
        return audio
    # With a little silence behind it: how long julius makes a result is not exact for a long song.
    out = julius.resample_frac(torch.nn.functional.pad(audio, (0, rate // 10)), rate, to)
    if out.shape[-1] < frames:
        raise ValueError("The song could not be converted to another sample rate.")
    return out[..., :frames]


def separate(model, mix, device):
    """What the model hears in `mix`, which is stereo and at its rate: a tensor for each of `model.sources`."""
    # The scale that it was trained on.
    mono = mix.mean(0)
    mean, spread = mono.mean(), mono.std() + 1e-8
    pieces = (mix.shape[-1] + model.samplerate // 2) / (0.75 * float(model.segment) * model.samplerate)
    done = 0

    def heard(what):
        nonlocal done
        if what.get("state") == "end":
            done += 1
            say(5 + 85 * done / max(pieces, 1))

    # It shifts the song by a random time. The same song is to give the same stems.
    random.seed(0)
    out = apply_model(model, ((mix - mean) / spread)[None], device=device, callback=heard, callback_arg={})[0]
    return out * spread + mean


def split(folder, path):
    with sf.SoundFile(path) as file:
        if file.frames > LONGEST * file.samplerate:
            raise ValueError(f"Choose a song of up to {LONGEST // 60} minutes.")
        rate, subtype = file.samplerate, "FLOAT"
        song = torch.from_numpy(file.read(dtype="float32", always_2d=True).T.copy())
    if not torch.isfinite(song).all() or not song.numel() or song.abs().max() < 1e-6:
        raise ValueError("There is nothing to hear in this audio.")
    say(1)
    model = load_safetensors_model(HOME / "htdemucs.safetensors").eval()
    channels, frames = song.shape
    stereo = song[:1].expand(2, -1) if channels == 1 else song[:2]
    mix = resampled(stereo, rate, model.samplerate, -(-frames * model.samplerate // rate))
    say(5)
    device = "mps" if torch.backends.mps.is_available() else "cpu"
    try:
        found = separate(model, mix, device)
        if not torch.isfinite(found).all():
            raise RuntimeError("not a number")
    except RuntimeError:
        # The graphics processor may have too little memory, or not know what is asked of it.
        if device == "cpu":
            raise
        found = separate(model.to("cpu"), mix, "cpu")
    rest = song.clone()
    for name, stem in zip(model.sources, found):
        if name == "other":
            continue
        stem = resampled(stem, model.samplerate, rate, frames)
        stem = stem.mean(0, keepdim=True) if channels == 1 else stem
        rest -= stem
        sf.write(folder / f"{name.title()}.wav", stem.numpy().T, rate, subtype=subtype)
    # What is left over rather than what the model takes for it, so that nothing of the song is lost.
    sf.write(folder / "Other.wav", rest.numpy().T, rate, subtype=subtype)
    say(100)


if __name__ == "__main__":
    try:
        split(Path(sys.argv[1]), sys.argv[2])
    except Exception as exc:
        print(str(exc)[:600], file=sys.stderr)
        sys.exit(1)
