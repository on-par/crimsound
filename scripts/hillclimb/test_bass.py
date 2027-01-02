from itertools import combinations
import tempfile
import unittest
from pathlib import Path

import mido
import numpy as np

import run
from bass import FACTORS, settled, transcribe, write_midi
from run import BEAT, SR

EVEN = (1, .5, .33, .25, .2, .16)
WEAK = (.3, 1, .45, .3, .25, .2)            # the second partial is the strongest


def line(notes, partials=EVEN):
    """Plucked strings: (start, duration, pitch) in seconds."""
    x = np.zeros(round(SR*(max(a+d for a, d, _ in notes)+.6)))
    for start, duration, pitch in notes:
        t = np.arange(round(duration*SR))/SR
        hz = 440*2**((pitch-69)/12)
        tone = sum(a*np.sin(2*np.pi*hz*n*t+n)*np.exp(-t*(.5+.4*n)) for n, a in enumerate(partials, 1))
        i = round(start*SR)
        x[i:i+len(t)] += .15*tone*np.minimum(1, t/.004)*np.minimum(1, (duration-t)/.015)
    return (x+np.random.default_rng(1).normal(0, 1e-5, len(x))).astype('f')


def ticks(path):
    """(start, end, pitch) of a MIDI file."""
    now, held, out = 0, {}, []
    for msg in mido.MidiFile(path).tracks[0]:
        now += msg.time
        if msg.type == 'note_on' and msg.velocity:
            held.setdefault(msg.note, []).append(now)
        elif msg.type in ('note_on', 'note_off'):
            out.append((held[msg.note].pop(0), now, msg.note))
    return sorted(out)


class Bass(unittest.TestCase):
    def test_without_factors_it_is_run_py(self):
        x = line([(.3, .5, 33), (.8, .4, 40), (1.2, .9, 40), (2.4, .6, 45)], WEAK)
        notes = transcribe(x)
        self.assertEqual(notes, list(run.transcribe(x, False, True)))
        with tempfile.TemporaryDirectory() as tmp:
            a, b = Path(tmp)/'a.mid', Path(tmp)/'b.mid'
            run.write_midi(a, notes, .1, False)
            write_midi(b, notes, .1)
            self.assertEqual(a.read_bytes(), b.read_bytes())

    def test_octave(self):
        for pitch in range(28, 53):
            for partials in (EVEN, WEAK, (1, .05), (.4, .6, 1, .4, .3, .2)):
                found = transcribe(line([(.3, .8, pitch)], partials), ['octave'])
                self.assertEqual({n[2] for n in found}, {pitch}, (pitch, partials))
        self.assertEqual(transcribe(line([(.3, .8, 33)], WEAK))[0][2], 45)

    def test_repeats(self):
        played = [(.3, .4, 33), (.7, .4, 33), (1.1, .2, 33), (1.3, .8, 33)]
        x = line(played)                    # whole periods, so the pitch itself has no break
        self.assertEqual(len(transcribe(x)), 1)
        found = transcribe(x, ['repeats'])
        self.assertEqual([n[2] for n in found], [33]*4)
        for note, (start, _, _) in zip(found[1:], played[1:]):
            self.assertAlmostEqual(note[0], start, delta=.015)
        self.assertEqual(len(transcribe(line([(.3, 2.5, 35)]), ['repeats'])), 1)

    def test_attack(self):
        played = [(.3, .5, 35), (.8, .5, 40), (1.6, .5, 33)]
        found = transcribe(line(played), ['octave', 'attack'])
        self.assertEqual([n[2] for n in found], [35, 40, 33])
        for note, (start, _, _) in zip(found, played):
            self.assertAlmostEqual(note[0], start, delta=.015)

    def test_ends(self):
        found = transcribe(line([(.3, .5, 40), (1.5, .5, 40)]), ['ends'])
        for note, end in zip(found, (.8, 2.)):
            self.assertAlmostEqual(note[0]+note[1], end, delta=.03)

    def test_mono_and_free(self):
        notes = [(0, BEAT*.52, 40, 1), (BEAT*.52, BEAT*.5, 43, 1), (BEAT*1.02, BEAT, 43, 1)]
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp)/'a.mid'
            write_midi(path, notes, 0)
            self.assertGreater(ticks(path)[0][1], ticks(path)[1][0])
            write_midi(path, notes, 0, ['mono'])
            self.assertEqual(ticks(path), [(0, 480, 40), (480, 960, 43), (960, 1920, 43)])
            write_midi(path, notes, 0, ['free'])
            self.assertEqual([n[0] for n in ticks(path)], [0, 499, 979])

    def test_slides(self):
        t = np.arange(round(1.2*SR))/SR     # held, then down five semitones in 300 ms, then a new note
        pitch = np.interp(t, [0, .9, 1.2], [40, 40, 35])
        turn = 2*np.pi*np.cumsum(440*2**((pitch-69)/12))/SR
        slide = .15*sum(a*np.sin(n*turn) for n, a in enumerate(EVEN, 1))*np.minimum(1, t/.004)
        x = line([(1.5, .8, 33)])
        x[round(.3*SR):round(.3*SR)+len(t)] += slide.astype('f')
        base = ['octave', 'attack', 'repeats', 'flicker']
        def longest_hole(notes):
            return max(b[0]-a[0]-a[1] for a, b in zip(notes, notes[1:]))
        self.assertGreater(longest_hole(transcribe(x, base)), .15)
        self.assertLess(longest_hole(transcribe(x, base+['slides'])), .05)
        rest = transcribe(line([(.3, .5, 40), (1.5, .5, 40)]), ['slides'])      # a rest stays one
        self.assertGreater(longest_hole(rest), .5)

    def test_stutter(self):
        self.assertEqual(settled([[0, .5, 40, 1], [.5, .56, 40, 2], [.56, .62, 41, 1], [.62, .9, 43, 1], [.9, .96, 45, 1]],
                                 np.array([0, .5, .62, .9])),
                         [[0, .62, 40, 2], [.62, .9, 43, 1], [.9, .96, 45, 1]])

    def test_dynamics(self):
        x = line([(.3, .5, 33), (1.1, .5, 40), (1.9, .5, 33)], WEAK)
        half = round(1.05*SR), round(1.85*SR)
        x[half[0]:half[1]] *= .5
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp)/'a.mid'
            factors = ['octave', 'attack', 'mono', 'dynamics']
            write_midi(path, transcribe(x, factors), 0, factors)
            played = [m.velocity/127 for m in mido.MidiFile(path).tracks[0] if m.type == 'note_on' and m.velocity]
        gain = [f*(.4+.6*f) for f in played]
        self.assertEqual(len(gain), 3)
        self.assertAlmostEqual(gain[1]/gain[0], .5, delta=.05)
        self.assertAlmostEqual(gain[2]/gain[0], 1, delta=.05)

    def test_together(self):
        played = [(.3, .5, 35), (.8, .25, 35), (1.05, .5, 47), (1.55, .5, 40), (2.4, .9, 33), (3.3, .5, 45)]
        x = line(played, WEAK)
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp)/'a.mid'
            write_midi(path, transcribe(x, FACTORS), 0, FACTORS)
            found = ticks(path)
            self.assertEqual([n[2] for n in found], [n[2] for n in played])
            for (a, b, _), (start, duration, _) in zip(found, played):
                self.assertAlmostEqual(a*BEAT/960, start, delta=.015)
                self.assertAlmostEqual(b*BEAT/960, start+duration, delta=.04)
            self.assertTrue(all(a[1] <= b[0] for a, b in zip(found, found[1:])))
            for pair in combinations(FACTORS, 2):
                self.assertGreater(write_midi(path, transcribe(x, pair), 0, pair), 0)

    def test_errors(self):
        with self.assertRaises(ValueError):
            transcribe(line([(.3, .5, 40)]), ['louder'])
        with self.assertRaises(ValueError):
            write_midi('unused.mid', [], 0)


if __name__ == '__main__':
    unittest.main()
