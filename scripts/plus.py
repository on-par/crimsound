"""Builds the sound pack Plus, which both apps download when asked to. On a little-endian machine, from the repository's root:

    python3 -m venv VENV && VENV/bin/pip install numpy==2.5.5
    VENV/bin/python scripts/plus.py SOURCES plus-1.bank

SOURCES has a folder or a file for each of these, and it needs `ffmpeg` on the PATH:

  bass, steel       the WAV files of meta-electric-bass-v1.0.0 and meta-steel-guitar-v1.0.1, from the releases of
                    https://github.com/facebookincubator/Meta-open-sound, unpacked
  hollow            https://github.com/sfzinstruments/karoryfer.black-and-green-guitars. Git damages its WAV files: put `* -text`
                    into .git/info/attributes before the files are checked out
  tines             https://github.com/sfzinstruments/jlearman.jRhodes3d at 4508215
  strings           https://github.com/sgossner/VSCO-2-CE, the branch SFZ
  choir             https://github.com/freepats/synth-pad-choir
  strokes           what scripts/plus_drums.py leaves of https://github.com/sfzinstruments/karoryfer.swirly-drums, played by
                    the sfizz_render of https://github.com/sfztools/sfizz 1.2.3

What the pack holds is what `scripts/instruments.py` says of the bank, with these differences:

  It begins with four u32: 0x31505343, 1, the number of instruments, 0. The table follows.
  A key with layers: offset, number of layers, 0, how many turns a repeated note takes. A turn's layers follow the last one's.
      A key without any plays nothing.
  A take whose channels have 256 added has no predictor. After its first four words come the blocks: for each channel a byte e,
      and 32 signed bytes q. A sample is q * 2^(e/8 - 26).
"""
from concurrent.futures import ProcessPoolExecutor, ThreadPoolExecutor
from pathlib import Path
import hashlib
import re
import struct
import subprocess
import sys

import numpy as np

import instruments as bank_of
from instruments import BLOCK, ENTRY, KEYS, NOTES, RATE, brightness, cents_off, encode, loudness, pole, take_bytes, tilt_for, trim
from plus_drums import STROKES, VELOCITIES, strokes

MAGIC, HEADER, PLAIN = 0x31505343, 16, 256
# The least signal to noise of a coded take, in dB.
CLEAN = 32
NOTICE = Path('packages/engine/ffi/PlusSounds.txt')


def read(path, rate=RATE):
    """The samples of any file, by frame and channel."""
    about = ['ffprobe', '-v', 'error', '-show_entries', 'stream=channels', '-of', 'csv=p=0', str(path)]
    channels = int(subprocess.run(about, check=True, capture_output=True).stdout.split(b',')[0])
    raw = subprocess.run(['ffmpeg', '-v', 'error', '-i', str(path), '-ar', str(rate), '-f', 'f32le', '-'], check=True, capture_output=True).stdout
    x = np.frombuffer(raw, '<f4').reshape(-1, channels).astype(float)
    if channels == 2 and np.abs(x[:, 0] - x[:, 1]).max() < 1e-4:
        x = x[:, :1]
    return x


def key(text):
    if re.fullmatch(r'\d+', text):
        return int(text)
    note, flat, octave = re.fullmatch(r'([A-G]#?)(b?)(-?\d)', text[0].upper() + text[1:]).groups()
    return NOTES[note] - len(flat) + 12 * (int(octave) + 1)


def regions(path):
    """The regions of an SFZ file, each with what holds for its group, its master and all."""
    text = re.sub(r'//[^\n]*', '', path.read_text(errors='replace').replace('\r', ''))
    levels, here, folder, out = ['control', 'global', 'master', 'group', 'region'], {}, '', []
    for name, body in re.findall(r'<(\w+)>([^<]*)', text):
        if name not in levels:
            continue
        said = {k: v.strip() for k, v in re.findall(r'(\w+)=(.*?)(?=\s+\w+=|\n|$)', body)}
        folder = said.get('default_path', folder)
        level = levels.index(name)
        here = {k: v for k, v in here.items() if k < level} | {level: said}
        if name == 'region':
            r = {}
            for k in sorted(here):
                r |= here[k]
            r['path'] = path.parent / (folder + r['sample']).replace('\\', '/')
            out.append(r)
    return out


class Take:
    """`cut` is what is kept, at a peak of 1 after `scale`. From block `loop` on it goes round, `decay` as loud each block."""
    def __init__(self, x, at, tuned, seconds, sustains=False, loop=None):
        self.key = at
        self.x = x
        self.pitch = at + (cents_off(x, at) / 100 if tuned else 0)
        self.bright = brightness(x, at)
        self.plain = False
        if loop:
            self.cut, self.loop, self.decay = x[:loop[1]].copy(), loop[0] // BLOCK, 1.0
            assert loop[0] % BLOCK == 0 and loop[1] % BLOCK == 0 and len(self.cut) == loop[1]
        else:
            self.cut, self.loop, self.decay = bank_of.looped(x, seconds, seconds * (0.45 if sustains else 0.3))
            if sustains:
                self.decay = 1.0
        self.scale = 1 / np.abs(self.cut).max()


def between(at, points):
    return float(np.interp(at, *zip(*points)))


def pitched(found, seconds, tuned=True, threshold=0.05, before=4, level=0.22, sustains=False, keep=lambda r: True):
    """An instrument from regions: for each key its turns, and in them its layers, each a velocity and a take."""
    found = [r for r in found if keep(r)]
    paths = {}
    for r in found:
        root = key(r.get('pitch_keycenter') or r.get('key') or '60')
        loop = (int(r['loop_start']), int(r['loop_end']) + 1) if 'loop_start' in r else None
        paths[r['path']] = root, loop

    def take(job):
        path, (root, loop) = job
        if loop:
            # Its loop is in frames of its own, so it stays at 44.1 kHz and is played that much slower.
            t = Take(read(path, 44100), root, False, 0, loop=loop)
            t.pitch += 12 * np.log2(RATE / 44100)
            return path, t
        x = trim(read(path), threshold, before)
        # The loop needs some more than is kept.
        length = min(between(root, seconds), len(x) / RATE - 0.25)
        return path, Take(x, root, tuned, length, sustains)
    with ThreadPoolExecutor(6) as pool:
        takes = dict(pool.map(take, paths.items()))
    lowest = min(key(r.get('lokey') or r['key']) for r in found)
    highest = max(key(r.get('hikey') or r['key']) for r in found)
    out = []
    for at in range(KEYS):
        near = min(max(at, lowest), highest)
        here = [r for r in found if key(r.get('lokey') or r['key']) <= near <= key(r.get('hikey') or r['key'])]
        turns = []
        for turn in sorted({int(r.get('seq_position', 1)) for r in here}):
            layers = {}
            for r in here:
                if int(r.get('seq_position', 1)) == turn:
                    layers.setdefault(min(int(r.get('hivel', 127)), 124), takes[r['path']])
            turns.append(sorted(layers.items()))
        out.append(turns)
    return out, lambda t, at: level


def drums(folder):
    heard, out = {}, [[] for _ in range(KEYS)]
    for k, _, rings, _, _ in STROKES:
        x = read(folder / f'{k}.wav')
        x -= np.median(x, 0)
        for at, velocity in strokes(rings):
            y = x[round((at - 0.02) * RATE):round((at + rings) * RATE)]
            assert np.abs(y).max() > 1e-3, f'key {k} at velocity {velocity} is silent'
            heard.setdefault((k, velocity), []).append(y)
    levels = {}

    def rms(y):
        return np.sqrt((y[:round(0.8 * RATE)] ** 2).sum() / round(0.8 * RATE) / y.shape[1])
    for k, plays, _, _, level in STROKES:
        # The player's curve makes velocity 100 this loud, KIT_GAIN and all. A take that came out softer than its velocity's
        # others stays so.
        full = 10 ** (level / 20) / (100 / 127 * (0.35 + 0.65 * 100 / 127) * 0.5)
        usual = {v: np.mean([rms(trim(y, 0.1, 1.5)) for y in heard[k, v]]) for v in VELOCITIES}
        turns = []
        for turn in range(len(heard[k, 127])):
            row = []
            for velocity in VELOCITIES:
                y = trim(heard[k, velocity][turn], 0.1, 1.5)
                # Until it is 66 dB down.
                loud = np.convolve(np.abs(y).max(1), np.ones(480) / 480, 'same')
                size = min(int(np.nonzero(loud > loud.max() / 2000)[0][-1]) + 4800, len(y)) // BLOCK * BLOCK
                y = y[:size].copy()
                fade = size // 4
                y[-fade:] *= (0.5 + 0.5 * np.cos(np.pi * np.arange(fade) / fade))[:, None]
                y[-BLOCK:] = 0
                t = Take.__new__(Take)
                t.key, t.pitch, t.x, t.cut, t.loop, t.decay, t.plain, t.bright = k, k, y, y, size // BLOCK - 1, 0.0, True, None
                t.scale = 1 / np.abs(y).max()
                levels[id(t)] = full / usual[velocity] / t.scale
                row.append((min(velocity, 124), t))
            turns.append(row)
        for to, moved in plays.items():
            out[to] = [[(v, t, moved) for v, t in row] for row in turns]
    return out, lambda t, at: levels[id(t)]


def strings(folder):
    """One keyboard of three sections, each where it sounds best."""
    sections = [('CelloEnsSusVib', 0, 51), ('ViolaEnsSusVib', 52, 59), ('ViolinEnsSusVib', 60, 127)]
    out = [[] for _ in range(KEYS)]
    level = None
    for name, low, high in sections:
        rows, level = pitched(regions(folder / f'{name}.sfz'), [(36, 5.5), (90, 4.5)], tuned=False, threshold=0.08, before=20, sustains=True)
        out[low:high + 1] = rows[low:high + 1]
    return out, level


def lowest_fret(found, style):
    """One region a pitch and layer: on the string where it is played nearest to the nut."""
    opens = {'LowE': 40, 'A': 45, 'D': 50, 'G': 55, 'B': 59, 'HighE': 64} if style is None else {'E': 28, 'A': 33, 'D': 38, 'G': 43}
    best = {}
    for path in sorted(found):
        parts = path.stem.split('_')
        string, kind, note = parts[1][6:], parts[2], parts[3]
        if style and kind != style:
            continue
        at = key(note[:-1].replace('s', '#') + note[-1])
        high = {'Vel01': 48, 'Vel02': 96}.get(kind, 127)
        fret = at - opens[string]
        if (at, high) not in best or fret < best[at, high][0]:
            best[at, high] = fret, path
    return [{'key': str(at), 'hivel': str(high), 'path': path} for (at, high), (_, path) in best.items()]


def build(sources):
    steel, bass = lowest_fret((sources / 'steel').glob('*.wav'), None), lowest_fret((sources / 'bass').glob('*.wav'), 'Finger')
    hollow = regions(sources / 'hollow/Programs/modules/maps_green/ord.sfz')
    for r in hollow:
        r['path'] = sources / 'hollow' / r['sample'].replace('../', '')
        r['hivel'] = r.get('hivel', '127')
    yield 'bass', pitched(bass, [(28, 5), (43, 4), (55, 3)], threshold=0.1, before=3)
    yield 'steel', pitched(steel, [(40, 4.5), (64, 3.5), (84, 2)], threshold=0.1, before=3)
    yield 'hollow', pitched(hollow, [(36, 4), (60, 3.2), (86, 1.6)], threshold=0.1, before=3)
    yield 'tines', pitched(regions(sources / 'tines/jRhodes3d-st/_jRhodes3d-st-no-xfade-flac.sfz'), [(29, 6), (60, 5), (84, 3), (96, 1.8)], threshold=0.05, before=3)
    yield 'strings', strings(sources / 'strings')
    yield 'choir', pitched(regions(next((sources / 'choir').glob('*.sfz'))), [(36, 6), (90, 6)], tuned=False)
    yield 'drums', drums(sources / 'strokes')


def plain_bytes(take):
    y = take.cut * take.scale
    blocks, channels = len(y) // BLOCK, y.shape[1]
    y = y.reshape(blocks, BLOCK, channels).transpose(0, 2, 1)
    e = np.clip(np.ceil(8 * (np.log2(np.abs(y).max(2) / 127 + 1e-12) + 26)), 0, 255)
    q = np.round(y / 2 ** (e / 8 - 26)[:, :, None]).clip(-127, 127).astype(np.int8)
    head = struct.pack('<3If', blocks, take.loop, PLAIN + channels, take.decay)
    return head + np.concatenate([e.astype(np.uint8)[:, :, None], q.view(np.uint8)], 2).tobytes()


def main():
    made = list(build(Path(sys.argv[1])))
    pack = bytearray(HEADER + len(made) * KEYS * ENTRY)
    struct.pack_into('<4I', pack, 0, MAGIC, 1, len(made), 0)
    pack.extend(NOTICE.read_bytes() + b'\n')
    for row, (name, (rows, level)) in enumerate(made):
        before, places, worst = len(pack), {}, []
        rows = [[[(*layer, 0)[:3] for layer in turn] for turn in turns] for turns in rows]
        takes = sorted({id(l[1]): l[1] for turns in rows for turn in turns for l in turn}.values(), key=lambda t: len(t.cut))
        coded = [t for t in takes if not t.plain]
        jobs = [[c * t.scale for t in coded[i:i + 12] for c in t.cut.T] for i in range(0, len(coded), 12)]
        with ProcessPoolExecutor() as pool:
            codes = iter([c for part in pool.map(encode, jobs) for c in part])
        for take in takes:
            pack.extend(bytes(-len(pack) % 4))
            places[id(take)] = len(pack)
            mine = [] if take.plain else [next(codes) for _ in range(take.cut.shape[1])]
            # What the predictor does not follow well, such as the noise of a pick on a high string, goes without one.
            least = min([float(c[4]) for c in mine], default=0)
            if least < CLEAN:
                pack.extend(plain_bytes(take))
            else:
                worst.append(round(least, 1))
                pack.extend(take_bytes(mine, take.loop, take.decay))
        pack.extend(bytes(-len(pack) % 4))
        known = {}

        def shaped(take, want):
            if take.plain:
                return 1.0, 1.0
            if (id(take), want) not in known:
                tilt = tilt_for(take.x, take.key, want)
                known[id(take), want] = tilt, loudness(take.x, take.key, tilt) * take.scale
            return known[id(take), want]
        for at, turns in enumerate(rows):
            if not turns:
                continue
            # A key's turns must have as many layers each.
            most = max(map(len, turns))
            turns = [t for t in turns if len(t) == most]
            struct.pack_into('<4I', pack, HEADER + (row * KEYS + at) * ENTRY, len(pack), most, 0, len(turns))
            for turn in turns:
                for i, (velocity, take, moved) in enumerate(turn):
                    lower = None if take.plain else min(take.bright, turn[i - 1][1].bright) if i else take.bright - 6
                    sound = []
                    for want in (take.bright, lower):
                        tilt, loud = shaped(take, want)
                        sound += [level(take, at) / loud, tilt]
                    speed = 2 ** ((moved if take.plain else at - take.pitch) / 12)
                    pack.extend(struct.pack('<2I7f', velocity, places[id(take)], speed, *sound, pole(take.key), 1))
        print(f'{name}: {len(takes)} takes, {(len(pack) - before) / 1e6:.1f} MB, {len(worst)} coded, at {min(worst, default=0)} dB of signal to noise or more', flush=True)
    Path(sys.argv[2]).write_bytes(pack)
    print(f'{sys.argv[2]}: {len(pack)} bytes, sha256 {hashlib.sha256(pack).hexdigest()}')


if __name__ == '__main__':
    main()
