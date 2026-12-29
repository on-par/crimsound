"""Splits a song into its instruments, on this Mac. Nothing is downloaded here.

split.py FOLDER WAV writes a file for each instrument it finds, such as Vocals.wav or Acoustic Guitar.wav, into FOLDER, as
long as WAV to the frame and at its rate. Together they are WAV again. stems.txt, written last, has their names, one to a
line. Each line of its output is how far it is, in percent.

Two models take the song apart: into vocals, drums, bass, guitar, piano and what is left. A third one, which knows the
sound of instruments, listens to the last three, and says which instrument each stretch of them is."""
import os
import random
import sys
from pathlib import Path

import julius
import numpy as np
import soundfile as sf
import torch
from demucs.apply import apply_model
from demucs.hf import load_safetensors_model

os.environ["HF_HUB_OFFLINE"] = "1"
from transformers import ASTConfig, ASTFeatureExtractor, ASTForAudioClassification  # noqa: E402

HOME = Path(__file__).resolve().parent
LONGEST = 15 * 60  # seconds: all of a song is in memory, several times over
MODELS = ("htdemucs.safetensors", "htdemucs6.safetensors")
RHYTHM = ("vocals", "drums", "bass")
# The names of the stems that come from listening, and the AudioSet classes that speak for them.
FAMILIES = {
    "Acoustic Guitar": (143, 146),
    "Electric Guitar": (141, 144, 145),
    "Piano": (153,),
    "Keys": (154, 155, 156, 157, 158, 159, 160),
    "Strings": (184, 189, 190, 191, 193),
    "Woodwinds": (195, 196, 197, 198),
    "Brass": (185, 186, 187, 188),
    "Plucked Strings": (147, 148, 149, 151, 199),
    "Mallets": (179, 180, 181, 182, 183),
    "Harmonica": (208,),
    "Accordion": (209,),
    "Other": (),
}
GUITAR = 140  # which of the two it is, the class does not say
KNOWN = list(FAMILIES)
PARTS = ("Acoustic Guitar", "Electric Guitar", "Piano", "Keys", "Other")  # what the models leave is often keys
RARE = ("Plucked Strings", "Mallets", "Harmonica", "Accordion")
WINDOW, HOP = 10, 5  # seconds: the listener was trained on 10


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


def separate(model, mix, device, start, share):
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
            say(start + share * min(done / max(pieces, 1), 1))

    # It shifts the song by a random time. The same song is to give the same stems.
    random.seed(0)
    out = apply_model(model, ((mix - mean) / spread)[None], device=device, callback=heard, callback_arg={})[0]
    return out.mul_(spread).add_(mean)


def take_apart(mix, device, start, share):
    """The song in six parts by name. Both models know vocals, drums and bass, and do best together."""
    found = {}
    for number, file in enumerate(MODELS):
        model = load_safetensors_model(HOME / file).eval()
        for name, stem in zip(model.sources, separate(model, mix, device, start + share * number / 2, share / 2).cpu()):
            if name in RHYTHM:
                found[name] = found.get(name, 0) + stem / 2
            elif number:
                found[name] = stem.clone()  # and not a view that keeps all of them
        del model, stem
        if device == "mps":
            torch.mps.empty_cache()
    if not all(torch.isfinite(stem).all() for stem in found.values()):
        raise RuntimeError("not a number")
    return found


def recognizer():
    return ASTForAudioClassification.from_pretrained(HOME / "tagger", config=ASTConfig(num_labels=527), local_files_only=True).eval()


def listen(parts, rate, device, start, share):
    """How sure the listener is of every class, and how loud it is, in dB: for each part, by window."""
    listener = recognizer().to(device)
    features = ASTFeatureExtractor()
    windows, loud = [], []
    for part in parts:
        mono = julius.resample_frac(part.mean(0, keepdim=True), rate, features.sampling_rate)[0].numpy()
        # The last window begins where it still hears something of its own.
        starts = range(0, max(1, len(mono) - (WINDOW - HOP) * features.sampling_rate), HOP * features.sampling_rate)
        heard = [mono[at : at + WINDOW * features.sampling_rate] for at in starts]
        loud.append([10 * np.log10(np.mean(x**2) + 1e-12) for x in heard])
        windows += [x / (np.abs(x).max() + 1e-6) * 0.7 for x in heard]
    sure = []
    for i in range(0, len(windows), 8):
        values = features(windows[i : i + 8], sampling_rate=features.sampling_rate, return_tensors="pt").input_values
        with torch.no_grad():
            sure.append(torch.sigmoid(listener(values.to(device)).logits).cpu().numpy())
        say(start + share * i / len(windows))
    sure = np.concatenate(sure).reshape(len(parts), -1, 527)
    if not np.isfinite(sure).all():
        raise RuntimeError("not a number")
    return sure, np.array(loud)


def steady(scores, change=0.3):
    """The best family for each window, where every change of it has a price: an instrument does not come for a moment."""
    best, back = scores[0].copy(), []
    for row in scores[1:]:
        stay, other = best, best.max() - change
        back.append(np.where(stay >= other, np.arange(len(best)), best.argmax()))
        best = np.maximum(stay, other) + row
    path = [int(best.argmax())]
    for came in reversed(back):
        path.append(int(came[path[-1]]))
    return path[::-1]


def who_plays(sure, loud):
    """The family of each window of the guitar, the piano and what is left, as numbers in KNOWN."""
    scores = np.zeros((*loud.shape, len(KNOWN)))
    for number, classes in enumerate(FAMILIES.values()):
        if classes:
            scores[..., number] = sure[..., classes].max(-1)
    # Where a part is far below the loudest one, it is a trace of that, whatever it resembles.
    trace = loud < loud.max(0) - 12
    # An instrument that the models have no part for has to be clear at least once.
    for name in KNOWN:
        if name not in PARTS and scores[~trace][:, KNOWN.index(name)].max() < 0.3:
            scores[..., KNOWN.index(name)] = 0
    # These need surer signs: leftovers of guitars and pianos resemble them.
    for name in RARE:
        scores[..., KNOWN.index(name)] -= 0.1
    scores[..., KNOWN.index("Other")] = 0.06
    # The listener often says no more than "guitar" of an electric one, and seldom of an acoustic one.
    scores[..., KNOWN.index("Acoustic Guitar")] += 0.3 * sure[..., GUITAR]
    scores[..., KNOWN.index("Electric Guitar")] += 0.35 * sure[..., GUITAR]
    # What the models took it for counts too.
    scores[0, :, KNOWN.index("Acoustic Guitar")] += 0.02
    scores[0, :, KNOWN.index("Electric Guitar")] += 0.02
    scores[1, :, KNOWN.index("Piano")] += 0.2
    scores[2, :, KNOWN.index("Keys")] += 0.03
    scores[trace] = 0
    path = np.array([steady(part) for part in scores])
    # And so it is with a guitar or a piano that does not sound like any.
    trace[:2] |= path[:2] == KNOWN.index("Other")
    loudest = loud.argmax(0)
    return np.where(trace, path[loudest, np.arange(loud.shape[1])], path)


def quiet_moment(part, rate, at):
    """Where the part is quietest around `at`, a frame: there it can go from one track to another."""
    step = rate // 20
    first = max(0, at - HOP * rate // 2)
    near = part[:, first : at + HOP * rate // 2].pow(2).mean(0)
    count = len(near) // step
    if not count:
        return at
    return first + int(near[: count * step].reshape(count, step).mean(1).argmin()) * step + step // 2


def hand_out(part, rate, path, stems):
    """Adds each stretch of a part to the stem of its family. They fade into each other, and add up to the part."""
    frames, fade = part.shape[-1], max(1, rate // 50)
    begin = torch.ones(frames)
    for i in range(len(path)):
        if i + 1 < len(path) and path[i + 1] == path[i]:
            continue
        end = torch.zeros(frames)
        if i + 1 < len(path):
            # Around the middle of what both windows hear.
            at = quiet_moment(part, rate, min(frames - 1, (i + 1) * HOP * rate + (WINDOW - HOP) * rate // 2))
            ramp = torch.linspace(0, 1, fade)[: max(0, frames - at)]
            end[at : at + len(ramp)] = ramp
            end[at + len(ramp) :] = 1
        name = KNOWN[path[i]]
        stems[name] = stems.get(name, 0) + part * (begin - end)
        begin = end


def split(folder, path):
    with sf.SoundFile(path) as file:
        if file.frames > LONGEST * file.samplerate:
            raise ValueError(f"Choose a song of up to {LONGEST // 60} minutes.")
        rate = file.samplerate
        song = torch.from_numpy(file.read(dtype="float32", always_2d=True).T.copy())
    if not torch.isfinite(song).all() or not song.numel() or song.abs().max() < 1e-6:
        raise ValueError("There is nothing to hear in this audio.")
    say(1)
    channels, frames = song.shape
    stereo = song[:1].expand(2, -1) if channels == 1 else song[:2]
    mix = resampled(stereo, rate, 44100, -(-frames * 44100 // rate))
    say(3)

    def on_either(work):
        """The graphics processor may have too little memory, or not know what is asked of it."""
        if torch.backends.mps.is_available():
            try:
                return work("mps")
            except RuntimeError:
                torch.mps.empty_cache()
        return work("cpu")

    found = on_either(lambda device: take_apart(mix, device, 3, 57))
    del mix
    for name in found:
        stem = resampled(found[name], 44100, rate, frames)
        found[name] = stem.mean(0, keepdim=True) if channels == 1 else stem
    # What is left over rather than what the models take for it, so that nothing of the song is lost.
    rest = song - sum(stem for name, stem in found.items() if name != "other")
    parts = [found["guitar"], found["piano"], rest]
    path = who_plays(*on_either(lambda device: listen(parts, rate, device, 60, 30)))
    stems = {name.title(): found[name] for name in RHYTHM}
    for part, families in zip(parts, path):
        hand_out(part, rate, families, stems)
    write(folder, rate, song, stems)


def write(folder, rate, song, stems):
    # What can hardly be heard is no instrument, but a trace of others. It goes with what is left, or with the loudest.
    power = {name: float(stem.pow(2).mean()) for name, stem in stems.items()}
    least = float(song.pow(2).mean()) * 10**-3
    names = [name for name in [*(x.title() for x in RHYTHM), *KNOWN] if power.get(name, 0) >= least]
    names = names or [max(power, key=power.get)]
    home = "Other" if "Other" in names else max(names, key=power.get)
    for name in names:
        if name != home:
            sf.write(folder / f"{name}.wav", stems[name].numpy().T, rate, subtype="FLOAT")
    # The rest of the song to the last bit, traces and all.
    left = song - sum(stems[name] for name in names if name != home)
    sf.write(folder / f"{home}.wav", left.numpy().T, rate, subtype="FLOAT")
    (folder / "stems.txt").write_text("\n".join(names) + "\n")
    say(100)


if __name__ == "__main__":
    try:
        split(Path(sys.argv[1]), sys.argv[2])
    except Exception as exc:
        print(str(exc)[:600], file=sys.stderr)
        sys.exit(1)
