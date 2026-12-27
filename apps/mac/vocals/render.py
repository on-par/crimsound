"""Offline, short monophonic previews. No model downloads during rendering."""
import sys
from pathlib import Path
from tempfile import TemporaryDirectory

import numpy as np
import onnxruntime as ort
import parselmouth
import soundfile as sf
from scipy.signal import resample_poly

HOME = Path(__file__).resolve().parent
RATE = 48000


def guide(score, lyrics):
    from warble.score import Note, Score, Track
    from warble.sing import sing

    rows = [list(map(int, line.split())) for line in score.splitlines()]
    words = lyrics.split() or ["la"] * len(rows)
    if len(words) != len(rows):
        raise ValueError(f"Enter {len(rows)} syllables separated by spaces, or leave blank.")
    track = Track("Vocal", bank=str(HOME / "bank/Chiaki"), lang="en")
    # At 120 BPM, Warble's 480 ticks per beat give exactly 50 project frames per tick.
    for (start, end, pitch), word in zip(rows, words):
        pos = round(start / 50)
        track.notes.append(Note(word, pitch, pos, round(end / 50) - pos))
    with TemporaryDirectory() as tmp:
        wav = str(Path(tmp) / "guide.wav")
        report = sing(Score(tracks=[track]), wav, sample_rate=RATE, seed=42, use_cache=False)
        audio, rate = sf.read(wav)
    return audio[round(report["score_offset_ms"] * rate / 1000):]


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


def dry(path):
    with sf.SoundFile(path) as wav:
        if wav.channels > 2 or not 8000 <= wav.samplerate <= 192000:
            raise ValueError("Choose a mono or stereo WAV at 8–192 kHz.")
        if not 0.2 <= wav.frames / wav.samplerate <= 30:
            raise ValueError("Choose a WAV between 0.2 and 30 seconds.")
        audio = wav.read(always_2d=True).mean(axis=1)
        if not np.isfinite(audio).all() or np.max(np.abs(audio)) < 1e-6:
            raise ValueError("Choose a non-silent vocal.")
        return resample_poly(audio, RATE, wav.samplerate)


def render(folder, score, lyrics, voice, wav):
    audio = dry(wav) if wav else guide(score, lyrics)
    if voice:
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
