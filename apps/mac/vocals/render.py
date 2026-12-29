"""Sings the phrases of a song, or gives a recording another voice. Offline: nothing is downloaded while rendering.

It reads job.json in the folder it is given. To sing: {"voice", "middle", "phrases": [{"score", "words"}]}. To convert:
{"voice", "wav", "part"}. What comes of it are 1.wav, 2.wav and so on, one for each phrase."""
import json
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

# Ways for one singer to sound: what the model is told, OpenUtau's breath and tension, from -100 to 100.
# ffi/vocals_voices.m has their names. None moves the pitch or the throat: that garbles the words.
TIMBRES = {
    "natural": {},
    "soft": dict(brec=60, tenc=-60),
    "powerful": dict(tenc=80, brec=-40),
}

# Men's voices, as BANK:MODE. They sing an octave lower if the middle of the whole vocal lies above this pitch, middle C.
LOW = {"Lem:Quoll"}
LOW_TOP = 60

LOUDNESS, PEAK = -20.0, 0.9


def sung_words(lyrics, known):
    """What Warble sings on each note. "mem- o- ries" or "mem-o-ries" is looked up as one word, for on
    their own its syllables would be read as other words. "+" on a note goes to the word's next syllable,
    "+~" holds the one before. `known` says whether the dictionary has a word."""
    # The dictionary has no curly apostrophes, and reads "light," as another word than "light".
    text = lyrics.replace("\u2019", "'").replace("\u2018", "'").replace("-", "- ")
    out, word = [], []  # places in `out` and syllables of the word under way

    def close():
        parts = [part for _, part in word]
        whole = "".join(parts)
        # Not "oh-oh-oh", nor "well-known", whose parts are words and the whole is none.
        if len(parts) > 1 and len(set(parts)) > 1 and (known(whole) or not all(map(known, parts))):
            for at, _ in word:
                out[at] = "+"
            out[word[0][0]] = whole
        word.clear()

    for token in text.split():
        syllable = token.rstrip("-")
        if syllable == "+":
            out.append("+~")
        elif syllable:
            syllable = syllable.strip(".,;:!?\"()\u201c\u201d\u2026") or syllable
            word.append((len(out), syllable.lower()))
            out.append(syllable)
        if not token.endswith("-"):
            close()
    close()
    return out


def guide(score, lyrics, bank="Chiaki", timbre="natural", mode=None, shift=0):
    from warble.g2p.arpabet import ArpabetG2p
    from warble.score import Note, Score, Track
    from warble.sing import sing
    from warble.tuning.auto import run

    rows = [list(map(int, line.split())) for line in score.splitlines()]
    dictionary = ArpabetG2p().dict
    words = sung_words(lyrics, lambda w: dictionary.query(w) is not None) or ["la"] * len(rows)
    if len(words) != len(rows):
        raise ValueError(f"There are {len(words)} syllables for {len(rows)} notes.")
    folder = HOME / "bank" / bank
    track = Track("Vocal", bank=str(folder), lang="en", voice=mode)
    # At 120 BPM, Warble's 480 ticks per beat give exactly 50 project frames per tick.
    for (start, end, pitch), word in zip(rows, words):
        pos = round(start / 50)
        if word.startswith("+") and track.notes:
            # Warble only goes on with a word where its last note ends, so a word is sung through its rests.
            track.notes[-1].duration = pos - track.notes[-1].position
        note = Note(word, pitch + shift, pos, round(end / 50) - pos)
        note.controls.update(TIMBRES[timbre])
        track.notes.append(note)
    whole = Score(tracks=[track])
    if not (folder / "dspitch").is_dir():
        # A singer that has not learned how pitch moves would hold every note dead straight, like a robot.
        run(whole, "rule")
    with TemporaryDirectory() as tmp:
        wav = str(Path(tmp) / "guide.wav")
        report = sing(whole, wav, sample_rate=RATE, seed=42, use_cache=False)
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


def even(parts):
    """All phrases by one gain, so that a soft line stays softer than a loud one."""
    whole = np.concatenate(parts)
    peak = np.max(np.abs(whole))
    if not np.isfinite(peak) or peak < 1e-6:
        raise ValueError("No usable vocal was generated.")
    gain = PEAK / peak
    if len(whole) >= RATE // 2:
        import pyloudnorm
        loud = pyloudnorm.Meter(RATE).integrated_loudness(whole)
        if np.isfinite(loud):
            gain = min(gain, 10 ** ((LOUDNESS - loud) / 20))
    return [part * gain for part in parts]


def takes(job):
    """What each phrase comes to, one after the other."""
    voice = job["voice"]
    singer = voice.startswith("sing:")
    if job.get("wav"):
        yield convert(dry(job["wav"], job.get("part")), Path(voice))
        return
    # "sing:BANK:TIMBRE:MODE", where MODE is one of the bank's own and may be empty, or the path of a converter.
    _, bank, timbre, mode = voice.split(":", 3) if singer else ("", "Chiaki", "natural", "")
    shift = -12 if f"{bank}:{mode}" in LOW and job.get("middle", 0) > LOW_TOP else 0
    for phrase in job["phrases"]:
        audio = guide(phrase["score"], phrase["words"], bank, timbre, mode or None, shift)
        yield audio if singer else convert(audio, Path(voice))


def render(folder):
    parts, failed = [], None
    try:
        for audio in takes(json.loads((folder / "job.json").read_text())):
            parts.append(audio)
    except Exception as exc:
        failed = exc
    # What was sung before a failure is still good.
    for i, audio in enumerate(even(parts) if parts else []):
        sf.write(folder / f"{i + 1}.wav", audio, RATE, subtype="PCM_24")
    if failed:
        raise failed


if __name__ == "__main__":
    try:
        render(Path(sys.argv[1]))
    except Exception as exc:
        print(str(exc)[:600], file=sys.stderr)
        sys.exit(1)
