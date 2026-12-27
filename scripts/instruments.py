"""Rebuild instruments.bin with little-endian Python 3 from FluidR3_GM.sf2.
Source https://deb.debian.org/debian/pool/main/f/fluid-soundfont/fluid-soundfont-gm_3.1-5.3_all.deb
Run from the repository root with the extracted SoundFont as the only argument.
"""
from pathlib import Path
import struct
import sys

from array import array
from math import sqrt

ffi = Path('packages/engine/ffi')
data = Path(sys.argv[1]).read_bytes()


def records(tag, fmt):
    start = data.rindex(tag) + 8
    size, = struct.unpack_from('<I', data, start - 4)
    return list(struct.iter_unpack('<' + fmt, data[start:start + size]))


samples = records(b'shdr', '20sIIIIIBbHH')
inst = records(b'inst', '20sH')
bag = records(b'ibag', 'HH')
gen = records(b'igen', 'Hh')
pcm = data.index(b'smpl') + 8
# Seven instruments, one direct lookup per key. Keep the notice in distributed binaries.
bank = bytearray(7 * 128 * 16)
bank.extend((ffi / 'FluidR3.txt').read_bytes() + b'\n')
bank.extend(bytes(len(bank) % 2))
for row, instrument in enumerate([125, 63, 124, 148, 118, 70, 63]):
    zones = {}
    for n in range(inst[instrument][1], inst[instrument + 1][1]):
        g = dict(gen[bag[n][0]:bag[n + 1][0]])
        # One channel and one copy of each zone, retaining the original loop points.
        if 53 not in g or g.get(17, 0) > 0 or g[43] in zones:
            continue
        _, start, end, loop, stop, rate, *_ = samples[g[53]]
        assert start < loop < stop <= end
        x = array('h', data[pcm + start * 2:pcm + stop * 2])
        if row == 6:
            # Volume-pedal swell for the slide voice. Follow a slow local RMS envelope,
            # freezing the gain at the loop so the two ends still meet.
            energy = [0]
            for v in x:
                energy.append(energy[-1] + v * v)

            def lift(i):
                i = min(i, loop - start)
                a, b = max(i - rate // 10, 0), min(i + rate // 10, len(x))
                return min(16, 5000 / sqrt(1 + (energy[b] - energy[a]) / (b - a)))

            x = [v * lift(i) for i, v in enumerate(x)]
        # Match early energy without clipping sharp attacks.
        early = x[:rate // 2]
        rms = sqrt(sum(v * v for v in early) / len(early))
        gain = min(31000 / max(map(abs, x)), 7200 / rms)
        offset = len(bank)
        bank.extend(array('h', (round(v * gain) for v in x)).tobytes())
        root = g[58] - g.get(52, 0) / 100
        zones[g[43]] = (offset, loop - start, stop - start, root, rate)
    for key in range(128):
        zone = min(zones, key=lambda z: max(0, (z & 255) - key, key - (z >> 8)))
        offset, loop, end, root, rate = zones[zone]
        step = rate / 48000 * 2 ** ((key - root) / 12)
        struct.pack_into('<4I', bank, (row * 128 + key) * 16,
                         offset, loop, end, round(step * 2 ** 24))
(ffi / 'instruments.bin').write_bytes(bank)
