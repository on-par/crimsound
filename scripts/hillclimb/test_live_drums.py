"""A kit made of sines and noise, whose strokes are known."""
import tempfile
import unittest
from pathlib import Path

import mido
import numpy as np
from scipy import signal

from live_drums import (CLOSED, KICK, LEFT_CRASH, RIGHT_CRASH, SNARE, SR, TOMS, attacks, lengthen, read_midi, retime,
                        transcribe, velocity, write_midi)
from run import pack_events

BEAT = 60/62
NOISE = np.random.default_rng(7).normal(size=4*SR)


def tone(hz, ms, seconds=1.):
    t = np.arange(int(seconds*SR))/SR
    return np.sin(2*np.pi*hz*t)*np.exp(-6.9*t/(ms/1000))


def hiss(low, high, ms, seconds=1.):
    t = np.arange(int(seconds*SR))/SR
    return signal.sosfilt(signal.butter(2, (low, high), 'bp', fs=SR, output='sos'), NOISE[:len(t)])*np.exp(-6.9*t/(ms/1000))


SOUNDS = {      # and how loud each side has it
    'kick': (.5*tone(48, 250)+.05*hiss(1500, 9000, 25), 1, 1),
    'snare': (.3*tone(185, 180)+.5*hiss(400, 9000, 160), 1, 1),
    'tom': (.35*tone(76, 700)+.06*hiss(300, 6000, 60), 1, .45),
    'rack': (.3*tone(116, 500)+.06*hiss(300, 6000, 60), .5, 1),
    'hat': (.09*hiss(7000, 15000, 180), .6, 1),
    'crash': (.25*hiss(3000, 15500, 2600, 3.5), 1, .6),
}


def play(strokes, seconds):
    """Strokes as (s, sound, gain)."""
    x = 1e-5*np.random.default_rng(3).normal(size=(int(seconds*SR), 2))
    for t, name, gain in strokes:
        sound, left, right = SOUNDS[name]
        i = round(t*SR)
        part = sound[:len(x)-i, None]*gain*[left, right]
        x[i:i+len(part)] += part
    return x.astype('f4')


def groove():
    """Four bars: kicks, a backbeat, toms in triplets and hats between."""
    out = []
    for bar in range(4):
        b = .31+bar*4*BEAT
        out += [(b+k*BEAT, 'kick', 1-.15*(k % 2)) for k in range(4)]
        out += [(b+(k+.5)*BEAT, 'snare', 1-.1*(k % 2)) for k in range(3)]
        out += [(b+(k+1/3)*BEAT, 'hat', 1) for k in range(3)]
        out += [(b+(3+1/3)*BEAT, 'rack', 1), (b+(3+2/3)*BEAT, 'tom', .8), (b+(3+5/6)*BEAT, 'tom', 1)]
    return sorted(out), 16*BEAT+2


ROLES = {'kick': {KICK}, 'snare': {SNARE}, 'tom': {41}, 'rack': {45}, 'hat': {CLOSED}, 'crash': {LEFT_CRASH, RIGHT_CRASH}}


class LiveDrums(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.strokes, cls.seconds = groove()
        cls.x = play(cls.strokes, cls.seconds)
        cls.notes = transcribe(cls.x)

    def near(self, notes, t, keys, within=.006):
        found = [n for n in notes if n[2] in keys and abs(n[0]-t) < within]
        self.assertTrue(found, f'no {keys} at {t:.3f}: {[n for n in notes if abs(n[0]-t) < .1]}')
        return found[0]

    def test_every_stroke_is_found_where_it_was_played(self):
        for t, name, _ in self.strokes:
            self.near(self.notes, t, ROLES[name])
        self.assertEqual(len(self.notes), len(self.strokes), self.notes)

    def test_a_beater_is_no_hat(self):
        kicks = [(.3+k*BEAT/2, 'kick', 1-.1*(k % 3)) for k in range(16)]
        self.assertEqual({n[2] for n in transcribe(play(kicks, 9))}, {KICK})

    def test_drums_together(self):
        strokes, seconds = groove()
        both = [(t, 'snare', 1.) for t, name, _ in strokes if name == 'kick'][1::4]
        crash = .31+8*BEAT
        notes = transcribe(play(strokes+both+[(crash, 'crash', 1.)], seconds))
        for t, _, _ in both:
            self.near(notes, t, {KICK})
            self.near(notes, t, {SNARE})
        self.near(notes, crash, {KICK})
        self.near(notes, crash, {LEFT_CRASH})
        self.assertLessEqual(sum(n[2] in (LEFT_CRASH, RIGHT_CRASH) for n in notes), 2)

    def test_level_and_delay_come_through(self):
        quiet = transcribe(self.x*.25)
        self.assertEqual([n[2] for n in quiet], [n[2] for n in self.notes])
        np.testing.assert_allclose([n[3] for n in quiet], [n[3] for n in self.notes], atol=1)
        late = transcribe(np.concatenate([np.zeros((round(.037*SR), 2), 'f4'), self.x]))
        self.assertEqual([n[2] for n in late], [n[2] for n in self.notes])
        for a, b in zip(self.notes, late):
            self.assertAlmostEqual(b[0]-a[0], .037, delta=.004)

    def test_velocities_follow_the_hand(self):
        for name in ('kick', 'snare', 'tom'):
            hard, soft = ([self.near(self.notes, t, ROLES[name])[3] for t, n, g in self.strokes if n == name and (g == 1) == loud]
                          for loud in (True, False))
            self.assertGreater(min(hard), max(soft), name)
        self.assertEqual(velocity(-20, -20, 112), 112)
        # Half as loud, by the law the kits play velocities with.
        v = velocity(-26.02, -20, 112)/127
        self.assertAlmostEqual(v*(.35+.65*v)/(112/127*(.35+.65*112/127)), .5, delta=.01)

    def test_a_swell_is_a_roll_that_grows(self):
        t = np.arange(5*SR)/SR
        x = play([], 5)
        x[:, 0] += .06*signal.sosfilt(signal.butter(2, (5000, 15000), 'bp', fs=SR, output='sos'), np.tile(NOISE, 2)[:len(t)])*10**(np.minimum(0, t-4)*15/20)*(t < 4)
        notes = transcribe(x)
        self.assertGreater(len(notes), 8)
        self.assertEqual({n[2] for n in notes}, {LEFT_CRASH})
        self.assertGreater(np.mean([n[3] for n in notes[-4:]]), 2*np.mean([n[3] for n in notes[:4]]))
        self.assertEqual(transcribe(x, swells=False), [])

    def test_silence(self):
        self.assertEqual(transcribe(np.zeros((2*SR, 2), 'f4')), [])

    def test_old_notes_only_move(self):
        times = attacks(self.x)/SR
        frame = 441/22050
        # What an analysis by frames writes: the start of the frame before the one that got louder.
        old = [(max(0, np.floor((t-.0432)/frame)*frame), .11, 36+i % 3, 50+i) for i, t in enumerate(times)]
        old.append((old[-1][0]+.8, .11, 38, 99))                   # where nothing is heard
        new, heard = retime(old, self.x)
        self.assertEqual(heard, len(times))
        self.assertEqual([n[1:] for n in new], [n[1:] for n in old])
        np.testing.assert_allclose([n[0] for n in new[:-1]], times, atol=1e-9)
        self.assertAlmostEqual(new[-1][0]-old[-1][0], .0432, delta=.001)

    def test_the_file_plays(self):
        notes = lengthen([(0., 41, 90), (.05, 41, 80), (.05, 36, 70), (.055, 36, 60), (1., 49, 50)])
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp)/'part.mid'
            write_midi(path, self.notes+[(t+30, *rest) for t, *rest in notes])
            song = mido.MidiFile(path)
            self.assertEqual((song.type, song.ticks_per_beat, len(song.tracks)), (0, 960, 1))
            back = read_midi(path)
            self.assertEqual(sorted(n[2:] for n in back), sorted([n[2:] for n in self.notes]+[n[2:] for n in notes]))
            pack_events(Path(tmp))
            self.assertEqual(len((Path(tmp)/'events.bin').read_bytes()), 7*len(back))
            for key in TOMS:
                held = sorted((a, a+n) for a, n, k, _ in back if k == key)
                self.assertTrue(all(end <= start+1e-6 for (_, end), (start, _) in zip(held, held[1:])))


if __name__ == '__main__':
    unittest.main()
