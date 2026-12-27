"""Offline, short monophonic previews. No model downloads during rendering."""
import sys
from pathlib import Path
from tempfile import TemporaryDirectory

import numpy as np
import onnxruntime as ort
import parselmouth
import soundfile as sf
from parselmouth.praat import call
from scipy.signal import resample_poly

HOME = Path(__file__).resolve().parent
RATE = 48000

# Ways for one singer to sound: what the model is told (OpenUtau's gender, breath and tension, for -100 to 100), then
# how far the resonances of the throat move, and by how many semitones it sings lower or higher.
# ffi/vocals_voices.m has their names.
TIMBRES = {
    "natural": ({}, 1, 0),
    "soft": (dict(brec=60, tenc=-60), 1, 0),
    "powerful": (dict(tenc=80, brec=-40), 1, 0),
    "bright": (dict(gender=-60, tenc=20), 1.12, 0),
    "deep": (dict(gender=60), 0.88, 0),
    "baritone": (dict(gender=80, tenc=20), 0.82, -12),
}


def guide(score, lyrics, bank="Chiaki", timbre="natural", mode=None):
    from warble.score import Note, Score, Track
    from warble.sing import sing

    rows = [list(map(int, line.split())) for line in score.splitlines()]
    words = lyrics.split() or ["la"] * len(rows)
    if len(words) != len(rows):
        raise ValueError(f"Enter {len(rows)} syllables separated by spaces, or leave blank.")
    controls, throat, transpose = TIMBRES[timbre]
    track = Track("Vocal", bank=str(HOME / "bank" / bank), lang="en", voice=mode)
    # At 120 BPM, Warble's 480 ticks per beat give exactly 50 project frames per tick.
    for (start, end, pitch), word in zip(rows, words):
        pos = round(start / 50)
        note = Note(word, pitch + transpose, pos, round(end / 50) - pos)
        note.controls.update(controls)
        track.notes.append(note)
    with TemporaryDirectory() as tmp:
        wav = str(Path(tmp) / "guide.wav")
        report = sing(Score(tracks=[track]), wav, sample_rate=RATE, seed=42, use_cache=False)
        audio, rate = sf.read(wav)
    audio = audio[round(report["score_offset_ms"] * rate / 1000):]
    if throat != 1:
        # Keeps the pitch, the timing and the length.
        sound = parselmouth.Sound(audio, sampling_frequency=rate)
        audio = call(sound, "Change gender", 60, 1100, throat, 0, 1, 1).values[0]
    return audio


def convert(audio, model):
    # RVC v2, single speaker, no retrieval index. Match 20 ms ContentVec
    # embeddings to 10 ms pitch frames. Reflect context at both edges.
    source = np.pad(resample_poly(audio, 1, 3), 8000, mode="reflect")
    sound = parselmouth.Sound(source, sampling_frequency=16000)
    pitch = sound.to_pitch_ac(time_step=0.01, pitch_floor=50, pitch_ceiling=1100)
    encoder = ort.InferenceSession(str(HOME / "vec-768-layer-12.onnx"))
    features = encoder.run(None, {"source": source[None, None].astype("float32")})[0]
    phone = np.repeat(features, 2, axis=1)
    n = phone.shape[1]
    hz = np.interp(np.arange(n) / 100, pitch.xs(), pitch.selected_array["frequency"])
    low, high = np.log1p(np.array([50, 1100]) / 700)
    coarse = 1 + 254 * (np.log1p(hz / 700) - low) / (high - low)
    voice = ort.InferenceSession(str(model))
    out = voice.run(None, dict(phone=phone, phone_lengths=np.array([n]),
                               pitch=np.clip(coarse.round(), 1, 255).astype("int64")[None],
                               pitchf=hz.astype("float32")[None], ds=np.array([0]),
                               rnd=np.random.default_rng(42).standard_normal((1, 192, n), dtype=np.float32)))[0].flatten()
    hop = len(out) // n
    if hop not in (320, 400, 480) or len(out) != n * hop:
        raise ValueError("Expected a 32, 40 or 48 kHz RVC v2 voice.")
    return resample_poly(out[50 * hop:], 480, hop)[:len(audio)]


def dry(path, part):
    with sf.SoundFile(path) as wav:
        if wav.channels > 2 or not 8000 <= wav.samplerate <= 192000:
            raise ValueError("Choose a mono or stereo WAV at 8–192 kHz.")
        first, count = (round(int(n) * wav.samplerate / RATE) for n in part.split()) if part else (0, wav.frames)
        if not 0.2 <= count / wav.samplerate <= 30:
            raise ValueError("Choose audio between 0.2 and 30 seconds.")
        wav.seek(first)
        audio = wav.read(count, always_2d=True).mean(axis=1)
        if not np.isfinite(audio).all() or np.max(np.abs(audio)) < 1e-6:
            raise ValueError("Choose a non-silent vocal.")
        return resample_poly(audio, RATE, wav.samplerate)


def render(folder, score, lyrics, voice, wav):
    # "sing:BANK:TIMBRE:MODE", where MODE is one of the bank's own and may be empty, or the path of a converter.
    if wav:
        audio = dry(wav, score)
    elif voice.startswith("sing:"):
        _, bank, timbre, mode = voice.split(":", 3)
        audio = guide(score, lyrics, bank, timbre, mode or None)
    else:
        audio = guide(score, lyrics)
    if voice and not voice.startswith("sing:"):
        audio = convert(audio, Path(voice))
    peak = np.max(np.abs(audio))
    if not np.isfinite(peak) or peak < 1e-6:
        raise ValueError("No usable vocal was generated.")
    sf.write(folder / "Vocal.wav", audio * (0.8 / peak), RATE, subtype="PCM_24")


if __name__ == "__main__":
    try:
        render(Path(sys.argv[1]), *sys.argv[2:])
    except Exception as exc:
        print(str(exc)[:600], file=sys.stderr)
        sys.exit(1)
