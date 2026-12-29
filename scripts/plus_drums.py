"""The strokes of a drum kit in SFZ, for scripts/plus.py: asks a sampler for each of them. The kit has several microphones and
mixes them as it plays, so what is kept is that mix. Each drum is played with the parts of the kit that have it, side by side.

    python scripts/plus_drums.py sfizz_render karoryfer.swirly-drums/Programs OUT

leaves a WAV file for each drum in the folder OUT, and a program for each beside the kit's.
"""
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
import re
import struct
import subprocess
import sys

VELOCITIES = (28, 56, 84, 106, 127)
TURNS = 3
# A key of the kit, the keys of General MIDI that play it and by how many semitones they move it, how long it rings,
# which of the kit's files have it, and how loud 0.8 s of it are in dB, struck well: about as loud as in the Maple Kit.
STROKES = [
    (36, {35: 0, 36: 0}, 1.2, 'kick|kick_buzz', -25.5), (38, {38: 0}, 1.4, 'snare_main_.*', -30.5), (40, {40: 0}, 1.4, 'snare_edge_.*', -30.5),
    (41, {41: 0}, 2.4, 'tom_floor', -28), (43, {43: 0}, 2.2, 'tom_mlow', -28.5), (45, {45: 0}, 2.0, 'tom_xmed', -29), (47, {47: 0}, 1.8, 'tom_mhi', -29.5),
    (48, {48: 0, 50: 2}, 1.8, 'tom_vhi', -30), (42, {42: 0}, 0.6, 'hat_tight', -40), (44, {44: 0}, 0.6, 'hat_foot', -43), (46, {46: 0}, 2.4, 'hat_open', -34),
    (49, {49: 0}, 5.0, 'crash', -31), (57, {57: 0}, 5.0, 'crash_broken', -32), (51, {51: 0, 59: 1}, 4.0, 'ride', -37.5), (53, {52: 0}, 3.5, 'china', -34),
    (55, {55: 0}, 2.0, 'splash', -34), (66, {56: 0}, 0.8, 'cowbell', -35),
]
LEAD = 0.5
# Controllers of the kit: the pedal of the hats is up, and hats and toms stand less far aside than the kit has them.
SETTINGS = {4: 127, 71: 82, 16: 36, 21: 47, 25: 58, 29: 71, 33: 82}


def strokes(rings):
    """Every stroke of one drum: when it begins in seconds, and its velocity. The turns follow each other."""
    return [(1 + i * (rings + LEAD), velocity) for i, velocity in enumerate(v for v in VELOCITIES for _ in range(TURNS))]


def midi(key, rings):
    ticks, tempo = 960, 500000  # 1920 ticks a second
    events = [(0, bytes([0xb0, number, value])) for number, value in SETTINGS.items()]
    for at, velocity in strokes(rings):
        events += [(round(at * 1920), bytes([0x90, key, velocity])), (round((at + rings) * 1920), bytes([0x80, key, 0]))]
    events.sort(key=lambda e: e[0])
    track, now = b'\0\xff\x51\x03' + struct.pack('>I', tempo)[1:], 0
    for at, message in events + [(events[-1][0] + 3840, b'\xff\x2f\0')]:
        wait, size = at - now, []
        while wait or not size:
            size.insert(0, wait & 127 | (128 if size else 0))
            wait >>= 7
        track, now = track + bytes(size) + message, at
    return b'MThd' + struct.pack('>IHHH', 6, 0, 1, ticks) + b'MTrk' + struct.pack('>I', len(track)) + track


def play(render, programs, out, key, rings, parts):
    def kept(line):
        part = re.match(r'#include "mappings/(?:\w+/)?(\w+)\.sfz"', line)
        return not part or part[1] == 'curves' or re.fullmatch(parts, part[1])
    kit = programs / f'drum_{key}.sfz'
    kit.write_text('\n'.join(filter(kept, (programs / 'Full_kit.sfz').read_text().splitlines())) + '\n')
    (out / f'{key}.mid').write_bytes(midi(key, rings))
    subprocess.run([render, '--sfz', kit, '--midi', out / f'{key}.mid', '--wav', out / f'{key}.wav', '--samplerate', '48000'], check=True, capture_output=True)


if __name__ == '__main__':
    out = Path(sys.argv[3])
    out.mkdir(exist_ok=True)
    with ThreadPoolExecutor(3) as pool:
        for done in [pool.submit(play, sys.argv[1], Path(sys.argv[2]), out, key, rings, parts) for key, _, rings, parts, _ in STROKES]:
            done.result()
