"""Rebuild packages/engine/ffi/instruments.bin, on a little-endian machine. Run from the repository's root:

    python3 -m venv VENV && VENV/bin/pip install numpy==2.5.5
    git clone https://github.com/sfzinstruments/SalamanderGrandPiano PIANO
    git -C PIANO checkout 3382bf9496bba2486f5ab0de55a264d1dfc38404
    git clone https://github.com/freepats/electric-guitar-FSBS-direct GUITAR
    git -C GUITAR checkout 4c1d54601836c3e1a262b0bb0f3dea0c0a881ad3
    VENV/bin/python scripts/instruments.py PIANO GUITAR

It needs `flac` on the PATH and takes about half a minute. The piano and the electric guitar come from those two. The other five
instruments are copied, byte for byte, from the bank of commit 6d17ce0, whose version of this script made them from
FluidR3_GM.sf2 (https://deb.debian.org/debian/pool/main/f/fluid-soundfont/fluid-soundfont-gm_3.1-5.3_all.deb).

What the bank holds, little-endian. packages/dsp/samples.blood reads it.

  7 x 128 entries of four u32, by instrument and key.
      A loop of 16-bit mono:  offset, loop start, end (in frames), speed x 2^24
      A key with layers:      offset, number of layers, 0, 0
  The licences.
  A layer, softest first: u32 velocity, u32 offset of its take, then f32 speed, gain and tilt at that velocity, gain and
      tilt just above the layer below, the tilt's one-pole coefficient, and how fast a let-go key is damped.
      A tilt is the gain of what is well above the pole's corner, and applied twice, one after the other.
  A take: u32 blocks, u32 first block of the loop, u32 channels, f32 the loop's decay per block, and for each channel
      four f32 of its predictor and four of what it had decoded when the loop began. Then the blocks: for each channel a
      byte e, and 32 numbers q of 3 bits, lowest first. A sample is what the predictor makes of the four before it, latest
      first, plus (q - 3.5) * 2^(e/8 - 26).
"""
from concurrent.futures import ProcessPoolExecutor, ThreadPoolExecutor
from pathlib import Path
import re
import struct
import subprocess
import sys

import numpy as np

FFI = Path('packages/engine/ffi')
OLD_BANK = '6d17ce0:packages/engine/ffi/instruments.bin'
NOTICES = ['FluidR3.txt', 'SalamanderGrandPiano.txt', 'FreePatsGuitar.txt']
ROWS, KEYS, ENTRY = 7, 128, 16
GUITAR_ROW, PIANO_ROW = 1, 3
RATE = 48000
BLOCK, ORDER, HALF = 32, 4, 4  # samples a block, taps of the predictor, half the values of a 3-bit number
NOTES = {n: i for i, n in enumerate('C C# D D# E F F# G G# A A# B'.split())}


def key_of(name):
    note, octave = re.match(r'([A-G]#?)(\d)', name).groups()
    return NOTES[note] + 12 * (int(octave) + 1)


# --- The recordings -------------------------------------------------------------------------------------------------

def read(path):
    """The samples of a 24-bit FLAC or WAV file at 48 kHz, by frame and channel, from -1 to 1."""
    if path.suffix == '.flac':
        data = subprocess.run(['flac', '-dcs', str(path)], check=True, capture_output=True).stdout
    else:
        data = path.read_bytes()
    form = data.index(b'fmt ') + 8
    channels, rate, bits = struct.unpack_from('<HI6xH', data, form + 2)
    assert (rate, bits) == (RATE, 24), path
    at = data.index(b'data', form) + 8
    size = min(struct.unpack_from('<I', data, at - 4)[0], len(data) - at)
    raw = np.frombuffer(data[at:at + size // (3 * channels) * 3 * channels], np.uint8).reshape(-1, 3).astype(np.int32)
    x = (raw[:, 0] << 8 | raw[:, 1] << 16 | raw[:, 2] << 24) >> 8
    return x.reshape(-1, channels) / 2 ** 23


def trim(x, threshold, before_ms):
    """Starts a little before the first sample over `threshold` of the peak, with a fade, so that no key is late."""
    before = round(before_ms * RATE / 1000)
    loud = np.abs(x).max(1)
    start = max(int(np.argmax(loud > loud.max() * threshold)) - before, 0)
    x = x[start:].copy()
    fade = before * 2 // 3
    x[:fade] *= (0.5 - 0.5 * np.cos(np.pi * np.arange(fade) / fade))[:, None]
    return x


def corner(key):
    """Where bright begins: above the first harmonics, which hard and soft notes have alike."""
    return min(max(3 * 440 * 2 ** ((key - 69) / 12), 500), 5000)


def spectrum(x, seconds):
    y = x[:round(seconds * RATE)]
    return np.fft.rfftfreq(len(y), 1 / RATE), (np.abs(np.fft.rfft(y, axis=0)) ** 2).mean(1)


def brightness(x, key):
    """In dB, what is above the corner over what is below it in the first half second."""
    f, s = spectrum(x, 0.5)
    high = f > corner(key)
    return 10 * np.log10(s[high].sum() / s[~high].sum())


def cents_off(x, key):
    """How far the note is from equal temperament."""
    f0, n = 440 * 2 ** ((key - 69) / 12), 1 << 20
    y = x[RATE // 10:RATE // 10 + 3 * RATE // 2, 0]
    s, f = np.abs(np.fft.rfft(y * np.hanning(len(y)), n)), np.fft.rfftfreq(n, 1 / RATE)
    near = (f > f0 * 0.97) & (f < f0 * 1.03)
    return 1200 * np.log2(f[near][s[near].argmax()] / f0)


def pole(key):  # Lower than the corner, where the tilt is not steep yet.
    return 1 - np.exp(-2 * np.pi * 0.5 * corner(key) / RATE)


def tilted(f, s, key, tilt):
    """A power spectrum behind the player's tilt."""
    a = pole(key)
    low = a / (1 - (1 - a) * np.exp(-2j * np.pi * f / RATE))
    return s * np.abs(low + tilt * (1 - low)) ** 4


def loudness(x, key, tilt):
    """The level of the first quarter second behind the player's tilt."""
    f, s = spectrum(x, 0.25)
    return np.sqrt(tilted(f, s, key, tilt).sum() * 2) / (0.25 * RATE)


def tilt_for(x, key, bright):
    """The tilt that darkens a take to this brightness, or comes as close as it can."""
    f, s = spectrum(x, 0.5)
    high, low, top = f > corner(key), 0.0, 1.0
    if brightness(x, key) <= bright:
        return 1.0
    for _ in range(12):
        tilt = (low + top) / 2
        t = tilted(f, s, key, tilt)
        if 10 * np.log10(t[high].sum() / t[~high].sum()) < bright:
            low = tilt
        else:
            top = tilt
    return tilt


# --- The loop -------------------------------------------------------------------------------------------------------

def slope(x, start, end):
    """The decay in nepers per frame between two frames, from the level of tenths of a second."""
    hop = RATE // 10
    end = min(end, len(x) - hop)
    at = np.arange(start, max(end, start + 3 * hop), hop)
    level = [0.5 * np.log(np.mean(x[i:i + hop] ** 2) + 1e-14) for i in at]
    return -np.polyfit(at, level, 1)[0]


def looped(x, seconds, loop_seconds):
    """Cuts the take and makes its end run into the loop's start. The loop holds its level: the player makes it decay,
    as fast as the recording goes on to. Returns the samples, the loop's first block and its decay per block."""
    end = round(seconds * RATE) // BLOCK * BLOCK
    size = round(loop_seconds * RATE) // BLOCK * BLOCK
    fade = size // 2
    end = min(end, (len(x) - RATE // 5) // BLOCK * BLOCK)
    begin = end - size
    assert begin > fade
    slowest = 1.5 / 8.686 / RATE
    here = max(slope(x, begin - fade, end), 0)
    after = max(slope(x, begin, end + 6 * RATE), slowest)
    # Shift the loop's length by up to a period of the lowest notes, to where its two ends are most alike.
    level = np.exp(here * (np.arange(len(x)) - begin))[:, None]
    flat = x * level
    tail = flat[end - fade:end].sum(1)
    shifts = range(0, min(RATE // 20, begin - fade) // BLOCK * BLOCK, BLOCK)

    def alike(shift):
        head = flat[begin - shift - fade:begin - shift].sum(1)
        return (head * tail).sum() / np.sqrt((head ** 2).sum() * (tail ** 2).sum())
    begin -= max(shifts, key=alike)
    y = x[:end].copy()
    y[begin:] = (x * np.exp(here * (np.arange(len(x)) - begin))[:, None])[begin:end]
    head = (x * np.exp(here * (np.arange(len(x)) - begin))[:, None])[begin - fade:begin]
    tail = y[end - fade:end].copy()
    rho = np.clip((head * tail).sum() / np.sqrt((head ** 2).sum() * (tail ** 2).sum()), 0, 1)
    a = np.linspace(0, 1, fade, endpoint=False)[:, None]
    norm = np.sqrt(a ** 2 + (1 - a) ** 2 + 2 * a * (1 - a) * rho)
    y[end - fade:] = (head * a + tail * (1 - a)) / norm
    return y, begin // BLOCK, float(np.exp(-after * BLOCK))


# --- The code -------------------------------------------------------------------------------------------------------

def predictor(x, floor):
    """Linear prediction over the whole take, each part weighed alike however loud. `floor` keeps it stable."""
    env = np.sqrt(np.convolve(x * x, np.ones(1024) / 1024, 'same')) + 1e-7
    s = np.abs(np.fft.rfft(x / env, 1 << (2 * len(x)).bit_length())) ** 2
    r = np.fft.irfft(s)[:ORDER + 1]
    r[0] *= 1 + floor
    return np.linalg.solve(r[np.abs(np.subtract.outer(range(ORDER), range(ORDER)))], r[1:]).astype('<f4').astype(float)


def encode(signals):
    """Codes signals side by side, each with several predictors, block by block with the step that comes closest.
    Returns for each its predictor, steps, numbers, what they decode to, and the signal to noise in dB."""
    floors, tries = (1e-6, 1e-5, 1e-4), np.array([-6, -3, 0, 3, 6, 10, 16, 24, 36])
    count, longest = len(signals) * len(floors), max(map(len, signals))
    x = np.zeros((longest, count))
    for i, s in enumerate(signals):
        x[:len(s), i * len(floors):(i + 1) * len(floors)] = s[:, None]
    taps = np.array([predictor(s, f) for s in signals for f in floors]).T
    padded = np.vstack([np.zeros((ORDER, count)), x])
    open_loop = x - sum(taps[k] * padded[ORDER - 1 - k:ORDER - 1 - k + longest] for k in range(ORDER))
    e_out = np.zeros((longest // BLOCK, count), np.uint8)
    q_out, y_out = np.zeros((longest, count), np.uint8), np.zeros((longest, count))
    last, each, t = np.zeros((ORDER, count, len(tries))), np.arange(count), taps[:, :, None]
    q, y = np.zeros((BLOCK, count, len(tries))), np.zeros((BLOCK, count, len(tries)))
    for b in range(0, longest, BLOCK):
        peak = np.abs(open_loop[b:b + BLOCK]).max(0) + 1e-9
        e = np.clip(np.round(8 * (np.log2(peak / HALF * 0.8) + 26))[:, None] + tries, 0, 255)
        step = 2.0 ** (e / 8 - 26)
        h, error = list(last), 0
        for i in range(BLOCK):
            guess = t[0] * h[0] + t[1] * h[1] + t[2] * h[2] + t[3] * h[3]
            want = x[b + i][:, None]
            q[i] = np.clip(np.floor((want - guess) / step), -HALF, HALF - 1)
            y[i] = guess + (q[i] + 0.5) * step
            error = error + (want - y[i]) ** 2
            h = [y[i]] + h[:-1]
        best = error.argmin(1)
        e_out[b // BLOCK] = e[each, best]
        q_out[b:b + BLOCK], y_out[b:b + BLOCK] = q[:, each, best] + HALF, y[:, each, best]
        last = np.array(h)[:, each, best][:, :, None].repeat(len(tries), 2)
    out = []
    for i, s in enumerate(signals):
        def snr(c):  # the worst quarter second, so that no moment of the note is noisy
            n = len(s) // (RATE // 4) * (RATE // 4)
            noise, sound = ((s - y_out[:len(s), c])[:n] ** 2).reshape(-1, RATE // 4), (s[:n] ** 2).reshape(-1, RATE // 4)
            return 10 * np.log10((sound.sum(1) / (noise.sum(1) + 1e-30)).min())
        c = max(range(i * len(floors), (i + 1) * len(floors)), key=snr)
        out.append((taps[:, c], e_out[:len(s) // BLOCK, c], q_out[:len(s), c], y_out[:len(s), c], snr(c)))
    return out


def pack(q):
    bits = (q[:, None] >> np.arange(3) & 1).astype(np.uint8).reshape(-1, BLOCK * 3)
    return np.packbits(bits, axis=1, bitorder='little')


def take_bytes(coded, loop, decay):
    blocks = len(coded[0][1])
    out = [struct.pack('<3If', blocks, loop, len(coded), decay)]
    for taps, _, _, y, _ in coded:
        out += [taps.astype('<f4').tobytes(), y[loop * BLOCK - ORDER:loop * BLOCK][::-1].astype('<f4').tobytes()]
    out.append(np.hstack([np.hstack([e[:, None], pack(q)]) for _, e, q, _, _ in coded]).tobytes())
    return b''.join(out)


# --- The two instruments --------------------------------------------------------------------------------------------

class Take:
    def __init__(self, x, key, tuned, seconds, loop_seconds):
        self.key = key
        self.pitch = key + (cents_off(x, key) / 100 if tuned else 0)
        self.bright = brightness(x, key)
        self.x = x
        self.cut, self.loop, self.decay = looped(x, seconds, loop_seconds)
        self.scale = 1 / np.abs(self.cut).max()


def between(key, points):
    return float(np.interp(key, *zip(*points)))


def piano(folder):
    """Five of the sixteen strengths, a recording every three keys. As tuned, which stretches the octaves a little."""
    layers = [(30, 2), (50, 6), (78, 10), (102, 13), (124, 16)]
    seconds = [(21, 6), (45, 4.8), (60, 3.8), (72, 3), (84, 2.2), (96, 1.4), (108, 1)]

    def take(job):
        path, key = job
        length = between(key, seconds)
        return Take(trim(read(path), 0.05, 4), key, False, length, length * 0.3)
    names = sorted({p.name.split('v')[0] for p in (folder / 'Samples').glob('[A-G]*v1.flac')}, key=key_of)
    with ThreadPoolExecutor(8) as pool:
        takes = list(pool.map(take, [(folder / 'Samples' / f'{n}v{v}.flac', key_of(n)) for _, v in layers for n in names]))
    rows = [takes[i:i + len(names)] for i in range(0, len(takes), len(names))]
    # The two microphones stood apart, so some keys reach them in opposite phase and would all but vanish in mono. There
    # the right channel is turned over, in every layer alike.
    for column in zip(*rows):
        if sum((t.x[:RATE // 2, 0] * t.x[:RATE // 2, 1]).sum() / (t.x[:RATE // 2] ** 2).sum() for t in column) < 0:
            for t in column:
                t.x[:, 1] *= -1
                t.cut[:, 1] *= -1
    # As loud as the middle layer was over the keyboard, without what differs from key to key.
    level = np.polyfit([t.key for t in rows[2]], [20 * np.log10(loudness(t.x, t.key, 1)) for t in rows[2]], 3)
    middle = np.polyval(level, 60)

    def damp(key):  # Felt on the bass takes longer to stop it, and the highest strings have none.
        return 0.05 if key > 88 else between(key, [(21, 0.45), (48, 0.8), (60, 1), (88, 1)])
    return layers, rows, lambda key: 10 ** ((np.polyval(level, np.clip(key, 21, 108)) - middle) / 20) * 0.22, damp


def guitar(folder):
    """The bridge pickup, played soft and hard. Of the four takes of each, which are not alike, the darkest and the
    brightest make four layers. Above D5 there are only hard ones, which the tilt darkens."""
    layers = [(45, 'soft', min), (78, 'soft', max), (104, 'hard', min), (124, 'hard', max)]
    seconds = [(36, 5), (52, 4.5), (64, 3.6), (76, 2.8), (85, 1.8)]
    hard = 'C2_s1 E2_s1 A2_s2 C3_s2 E3_s3 G3_s4 B3_s5 C#4_s5 E4_s6 G4_s6 B4_s6 D5_s6 F5_s6 G#5_s6 C#6_s6'.split()
    soft = [n + '_soft' for n in hard if n not in ('G4_s6', 'B4_s6', 'D5_s6', 'F5_s6', 'G#5_s6', 'C#6_s6')] + ['C5_s6_soft']

    def takes(name):
        key, length = key_of(name), between(key_of(name), seconds)
        found = [read(p) for p in sorted((folder / 'samples' / 'bridge').glob(f'{name}_0?.wav'))]

        def scrape(x):  # frames from the pick's first touch to the string's own sound
            loud = np.abs(x[:, 0])
            return int(np.argmax(loud > loud.max() * 0.5)) - int(np.argmax(loud > loud.max() * 0.2))
        clean = [x for x in found if scrape(x) < RATE // 50] or [min(found, key=scrape)]
        return [Take(trim(x, 0.2, 3), key, True, length, length * 0.3) for x in clean]
    with ThreadPoolExecutor(8) as pool:
        found = dict(zip(hard + soft, pool.map(takes, hard + soft)))
    rows = []
    for _, kind, pick in layers:
        row = [pick(found[n], key=lambda t: t.bright) for n in (soft if kind == 'soft' else hard)]
        if kind == 'soft':
            row += [min(found[n], key=lambda t: t.bright) for n in hard if key_of(n) > 76]
        rows.append(row)
    return layers, rows, lambda key: 0.22, lambda key: 1


def layered(bank, row, instrument, places):
    layers, rows, level, damp = instrument
    known = {}

    def bright(i, key):  # A take borrowed from a harder layer has to be darker, by 6 dB for each layer in between.
        take = min(rows[i], key=lambda t: abs(t.key - key))
        return take, take.bright - 6 * (max(j for j, r in enumerate(rows) if take in r) - i)
    for key in range(KEYS):
        struct.pack_into('<4I', bank, (row * KEYS + key) * ENTRY, len(bank), len(layers), 0, 0)
        for i, layer in enumerate(layers):
            take, own = bright(i, key)
            shaped = []
            for want in (own, bright(i - 1, key)[1] if i else own - 6):
                if (id(take), want) not in known:
                    tilt = tilt_for(take.x, take.key, want)
                    known[id(take), want] = tilt, loudness(take.x, take.key, tilt) * take.scale
                tilt, loud = known[id(take), want]
                shaped += [level(key) / loud, tilt]
            bank.extend(struct.pack('<2I7f', layer[0], places[id(take)], 2 ** ((key - take.pitch) / 12), *shaped, pole(take.key), damp(key)))


def main():
    old = subprocess.run(['git', 'show', OLD_BANK], check=True, capture_output=True).stdout
    bank = bytearray(ROWS * KEYS * ENTRY)
    for name in NOTICES:
        bank.extend((FFI / name).read_bytes() + b'\n')
    bank.extend(bytes(-len(bank) % 4))
    moved = {}
    for row in range(ROWS):
        for key in range(KEYS):
            offset, loop, end, speed = struct.unpack_from('<4I', old, (row * KEYS + key) * ENTRY)
            if row in (GUITAR_ROW, PIANO_ROW):
                continue
            if offset not in moved:
                moved[offset] = len(bank)
                bank.extend(old[offset:offset + 2 * end])
            struct.pack_into('<4I', bank, (row * KEYS + key) * ENTRY, moved[offset], loop, end, speed)
    print(f'copied from FluidR3: {len(bank) / 1e6:.2f} MB')
    for row, instrument in ((PIANO_ROW, piano(Path(sys.argv[1]))), (GUITAR_ROW, guitar(Path(sys.argv[2])))):
        takes = sorted({id(t): t for r in instrument[1] for t in r}.values(), key=lambda t: len(t.cut))
        groups = [takes[i:i + 12] for i in range(0, len(takes), 12)]
        jobs = [[c * t.scale for t in g for c in t.cut.T] for g in groups]
        with ProcessPoolExecutor() as pool:
            codes = [c for part in pool.map(encode, jobs) for c in part]
        places, before, worst = {}, len(bank), []
        for take in takes:
            mine, codes = codes[:take.cut.shape[1]], codes[take.cut.shape[1]:]
            worst.append((round(min(c[4] for c in mine), 1), take.key))
            bank.extend(bytes(-len(bank) % 4))
            places[id(take)] = len(bank)
            bank.extend(take_bytes(mine, take.loop, take.decay))
        bank.extend(bytes(-len(bank) % 4))
        layered(bank, row, instrument, places)
        print(f'row {row}: {len(takes)} takes, {(len(bank) - before) / 1e6:.2f} MB, least signal to noise (dB, key) {sorted(worst)[:6]}')
    (FFI / 'instruments.bin').write_bytes(bank)
    print(f'instruments.bin: {len(bank) / 1e6:.2f} MB')


if __name__ == '__main__':
    main()
