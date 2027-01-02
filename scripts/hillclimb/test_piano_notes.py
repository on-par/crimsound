"""The transcriber of pianos on made-up strings. Nothing recorded, and no song."""
import contextlib
import io
import shutil
import tempfile
import unittest
from pathlib import Path

import mido
import numpy as np
from scipy.io import wavfile

import piano_notes
import run
from piano_notes import Note, pulse, transcribe, write_midi

SR = run.SR


def string(rng, pitch, length, force, slope=1.4, beat=0., opposite=False, strong=24):
    """One struck note: stretched partials, each of a strength of its own, two strings, a hammer and a damper. Past the
    first `strong` partials there is next to nothing."""
    t = np.arange(round((length+.3)*SR))/SR
    f0 = 440*2**((pitch-69)/12)
    own = np.random.default_rng(pitch).normal(0, 2, 25)
    out = np.zeros(len(t))
    for n in range(1, 25):
        hz = n*f0*np.sqrt(1+3e-4*2**((pitch-60)/10)*n*n)
        if hz > 8000:
            break
        fall = (.8+.3*n)*2**((pitch-60)/24)
        wave = np.sin(2*np.pi*hz*t+rng.uniform(0, 6.28))
        if beat:
            wave += .6*np.sin(2*np.pi*(hz+beat)*t+rng.uniform(0, 6.28))
        out += (1 if n <= strong else .01)*n**-slope*10**(own[n]/20)*(.5*np.exp(-2*fall*t)+.5*np.exp(-.3*fall*t))*wave
    out += rng.normal(0, .2, len(t))*np.exp(-t/.008)
    out *= np.minimum(1, t/.003)*np.exp(-np.maximum(0, t-length)/.04)*force*.1
    return np.stack([out, -out if opposite else out], axis=1)


def play(notes, seconds, **how):
    """`notes` are start, length, pitch and force from 0 to 1."""
    rng = np.random.default_rng(1)
    x = rng.normal(0, 5e-5, (round(seconds*SR), 2))
    for start, length, pitch, force in notes:
        y = string(rng, pitch, length, force, **how)
        at = round(start*SR)
        x[at:at+len(y)] += y[:len(x)-at]
    return x.astype('f4')


def found(true, got, within=.03):
    """How many of the notes are there, and how many others."""
    left = list(got)
    for start, _, pitch, _ in true:
        near = [n for n in left if n.pitch == pitch and abs(n.start-start) < within]
        if near:
            left.remove(near[0])
    return len(got)-len(left), len(left)


class PianoNotes(unittest.TestCase):
    def test_one_note_is_one_note(self):
        for slope in (1.1, 1.5, 2.):
            true = [(.5+i*1.2, 1., p, .7) for i, p in enumerate((36, 43, 52, 60, 69, 77, 84))]
            got = transcribe(play(true, 9.5, slope=slope), SR)
            self.assertEqual([n.pitch for n in got], [p for _, _, p, _ in true], slope)
            for n, (start, length, _, _) in zip(got, true):
                self.assertAlmostEqual(n.start, start, delta=.015)
                self.assertAlmostEqual(n.length, length, delta=.12)

    def test_chords_with_octaves(self):
        chords = [(40, 52, 59, 64, 68), (45, 57, 60, 64, 69), (38, 50, 57, 62, 66), (43, 59, 62, 67, 74)]
        true = [(.5+i*1.5, 1.3, p, .6) for i, c in enumerate(chords) for p in c]
        there, others = found(true, transcribe(play(true, 7), SR))
        self.assertGreaterEqual(there, 18)
        self.assertLessEqual(others, 2)

    def test_a_dull_note_among_bright_ones(self):
        bright = [(.5+i*.8, .7, p, .6) for i, p in enumerate((48, 52, 55, 60, 64, 59, 62, 57, 53, 50))]
        dull = [(9.5+i*1.2, 1., p, .6) for i, p in enumerate((52, 57, 60, 64))]
        x = play(bright, 15)+play(dull, 15, strong=2)
        there, others = found(bright+dull, transcribe(x, SR))
        self.assertEqual(there, 14)
        self.assertLessEqual(others, 3)

    def test_held_notes_are_not_struck_again(self):
        # Strings that beat under a moving line: the first pass broke such notes into many.
        held = [(.5, 5., 48, .7), (.5, 5., 64, .6)]
        line = [(1.3+i*.4, .35, p, .6) for i, p in enumerate((71, 74, 73, 69, 71, 78, 76))]
        got = transcribe(play(held+line, 6.5, beat=2.3), SR)
        for p in (48, 64):
            notes = [n for n in got if n.pitch == p]
            self.assertEqual(len(notes), 1, p)
            self.assertGreater(notes[0].length, 1.5)
        self.assertGreaterEqual(found(line, got)[0], 6)

    def test_repeats_are_all_struck(self):
        # Damped between strokes, or ringing on under a pedal, where sums of strings make an octave appear now and then.
        for step, length, most in ((.242, .2, 2), (.16, .13, 2), (.484, .48, 2), (.968, 2.5, 4)):
            true = [(.5+i*step, length, p, .65) for i in range(8) for p in (62, 69)]
            there, others = found(true, transcribe(play(true, 9), SR))
            self.assertGreaterEqual(there, 14, (step, length))
            self.assertLessEqual(others, most, (step, length))

    def test_sides_in_opposite_phase(self):
        true = [(.5+i*.8, .7, p, .6) for i in range(3) for p in (50, 62, 66)]
        x = play(true, 3.5, opposite=True)
        self.assertLess(abs(x.mean(axis=1)).max(), .01*abs(x).max())
        there, others = found(true, transcribe(x, SR))
        self.assertGreaterEqual(there, 8)
        self.assertLessEqual(others, 1)

    def test_velocity_follows_the_strike(self):
        forces = (.15, .3, .55, 1.)
        got = transcribe(play([(.5+i, .8, 60, f) for i, f in enumerate(forces)], 5), SR)
        v = np.array([n.velocity/127 for n in got])
        self.assertEqual(len(v), 4)
        played = 20*np.log10(v*(.4+.6*v))
        self.assertLess(abs(np.diff(played)-np.diff(20*np.log10(forces))).max(), 3)

    def test_feel_and_source_time_stay(self):
        true = [(.5+i*.3+d, .25, 57+i, .6) for i, d in enumerate((0, .021, -.017, .03, -.024, .012))]
        x = play(true, 3)
        grid = pulse(clicks(.5, .6, 20), SR, 1.2)
        a = transcribe(x, SR, grid)
        self.assertEqual(found(true, a, .012), (6, 0))
        lead = np.zeros((round(1.37*SR), 2), 'f4')
        b = transcribe(np.concatenate([lead, x]), SR)
        self.assertEqual(found([(n.start+1.37, 0, n.pitch, 0) for n in a], b, .012), (6, 0))

    def test_pulse_of_any_division(self):
        for beat in (60/62, 60/240):
            for part in (1, .5, .25):
                for first in (.05, .31, .77):
                    p = pulse(clicks(first, beat*part, 24), SR, beat)
                    off = (first-p.offset)/p.step
                    self.assertLess(abs(off-round(off)), .03, (beat, part, first))
        for none in (np.zeros(SR), np.zeros(0)):
            with self.assertRaises(ValueError):
                pulse(none, SR, beat)

    def test_midi_keeps_time_and_renders(self):
        notes = [Note(.1234, .5, 60, 80), Note(.1234, .4, 64, 70), Note(.6234, .3, 60, 90), Note(7.0071, .01, 60, 20)]
        with tempfile.TemporaryDirectory() as tmp:
            write_midi(Path(tmp)/'part.mid', notes, 62)
            tick, starts = 0, []
            for m in mido.MidiFile(Path(tmp)/'part.mid').tracks[0]:
                tick += m.time
                if m.type == 'note_on' and m.velocity:
                    starts.append((tick*run.BEAT/960, m.note, m.velocity))
            run.pack_events(Path(tmp))
            self.assertEqual((Path(tmp)/'events.bin').stat().st_size, 7*len(notes))
        for (at, pitch, velocity), n in zip(starts, notes):
            self.assertAlmostEqual(at, n.start, delta=.0006)
            self.assertEqual((pitch, velocity), (n.pitch, n.velocity))

    def test_high_notes_with_hardly_any_partials(self):
        # Bright notes teach what partials to expect. A dull high one among them is a note all the same.
        bright = [(.5+i*.6, .5, 60+i*7 % 37, .6) for i in range(37)]
        high = [(.5+i*.9, .7, p, .5) for i, p in enumerate(range(67, 97, 3))]
        for strong in (1, 2):
            x = np.concatenate([play(bright, 23, slope=1.1), play(high, 10, strong=strong)])
            got = [n._replace(start=n.start-23) for n in transcribe(x, SR) if n.start > 23]
            there, others = found(high, got)
            self.assertEqual(there, len(high), strong)
            self.assertLessEqual(others, 1, strong)

    def test_edges_of_a_recording(self):
        chord = [(.5, .8, p, .6) for p in (48, 64, 67)]
        x = play(chord, 2)
        at = round(.5*SR)
        # Begins with the strike, or in the middle of the sound.
        for cut, length in ((at, .8), (at+SR//5, .6)):
            got = transcribe(x[cut:], SR)
            self.assertEqual(found([(0, 0, p, 0) for _, _, p, _ in chord], got), (3, 0), cut)
            for n in got:
                self.assertGreaterEqual(n.start, 0)
                self.assertAlmostEqual(n.length, length, delta=.12)
        # Cut off while it sounds: no strike where the cut is.
        got = transcribe(play([(.5, 5, p, .6) for _, _, p, _ in chord], 2), SR)
        self.assertEqual(found(chord, got), (3, 0))
        # Most of it is silence.
        long = np.zeros((150*SR, 2), 'f4')
        long[100*SR:102*SR] = x
        self.assertEqual(found([(100.5, 0, p, 0) for _, _, p, _ in chord], transcribe(long, SR)), (3, 0))
        for bad in (np.zeros(4095), np.full(SR, np.nan), np.zeros((0, 2))):
            with self.assertRaises(ValueError):
                transcribe(bad, SR)

    def test_silence(self):
        self.assertEqual(transcribe(np.zeros((SR, 2)), SR), [])
        with self.assertRaises(ValueError):
            write_midi('unused.mid', [], 62)
        with self.assertRaises(ValueError):
            transcribe(np.zeros(SR), 44100)


@unittest.skipUnless(shutil.which('ffmpeg') and shutil.which('ffprobe'), 'needs ffmpeg')
class CommandLine(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.dir = Path(tmp.name)
        self.true = [(.4+i*.5, .4, p, .6) for i, p in enumerate((60, 64, 67, 72))]
        # At another rate than the transcriber's, and a name that needs care.
        self.wav = self.dir/'-a take: 100%.wav'
        x = np.repeat(play(self.true, 3), 2, axis=0)
        wavfile.write(self.wav, 2*SR, x)

    def run_it(self, *args):
        """Exit code and what was said."""
        said = io.StringIO()
        with contextlib.redirect_stdout(said), contextlib.redirect_stderr(said):
            try:
                piano_notes.main([str(a) for a in args])
                code = 0
            except SystemExit as e:
                code = e.code
        return code, said.getvalue()

    def starts(self, path, bpm):
        tick, out, tempo = 0, [], None
        for m in mido.MidiFile(path).tracks[0]:
            tick += m.time
            if m.type == 'set_tempo':
                tempo = mido.tempo2bpm(m.tempo)
            if m.type == 'note_on' and m.velocity:
                out.append((tick/960*60/bpm, 0, m.note, 0))
        self.assertAlmostEqual(tempo, bpm, places=2)
        return out

    def test_writes_midi_at_any_tempo(self):
        wavfile.write(self.dir/'click.wav', SR, clicks(.4, .25, 10).astype('f4'))
        for bpm, more in ((62, []), (137.5, []), (120, ['--click', self.dir/'click.wav'])):
            out = self.dir/f'{bpm}.mid'
            code, said = self.run_it('--bpm', bpm, *more, '--', self.wav, out)
            self.assertEqual(code, 0, said)
            got = [Note(s, 0, p, 1) for s, _, p, _ in self.starts(out, bpm)]
            self.assertEqual(found(self.true, got), (4, 0))

    def test_replaces_nothing_unasked(self):
        out = self.dir/'out.mid'
        out.write_bytes(b'mine')
        code, said = self.run_it('--bpm', 62, '--', self.wav, out)
        self.assertEqual((code, out.read_bytes()), (2, b'mine'))
        self.assertIn('PIANO-EXISTS 2', said)
        self.assertEqual(self.run_it('--bpm', 62, '--force', '--', self.wav, out)[0], 0)
        self.assertEqual(len(self.starts(out, 62)), 4)
        # The input stays what it was, even if it is named as the output.
        source = self.dir/'sound.mid'
        shutil.copyfile(self.wav, source)
        self.assertEqual(self.run_it('--bpm', 62, '--force', source, source)[0], 2)
        self.assertEqual(source.read_bytes(), self.wav.read_bytes())

    def test_says_what_is_wrong(self):
        out = self.dir/'out.mid'
        (self.dir/'text.wav').write_text('no audio')
        wavfile.write(self.dir/'silent.wav', SR, np.zeros(SR, 'f4'))
        wavfile.write(self.dir/'short.wav', SR, np.zeros(100, 'f4'))
        for args, code, name in (
                (['--bpm', 62, self.dir/'none.wav', out], 2, 'PIANO-INPUT'),
                (['--bpm', 62, self.dir/'text.wav', out], 3, 'PIANO-DECODE'),
                (['--bpm', 62, self.dir/'short.wav', out], 4, 'PIANO-AUDIO'),
                (['--bpm', 62, '--click', self.dir/'silent.wav', '--', self.wav, out], 4, 'PIANO-AUDIO'),
                (['--bpm', 62, self.dir/'silent.wav', out], 5, 'PIANO-NOTES'),
                (['--bpm', 62, '--', self.wav, self.dir/'none'/'out.mid'], 2, 'PIANO-OUTPUT'),
                (['--bpm', 'nan', '--', self.wav, out], 2, '--bpm'), (['--bpm', 0, '--', self.wav, out], 2, '--bpm'),
                (['--bpm', 62, '--', out, self.wav], 2, 'has to end in'), (['--', self.wav, out], 2, '--bpm')):
            got, said = self.run_it(*args)
            self.assertEqual(got, code, said)
            self.assertIn(name, said)
        self.assertEqual(sorted(p.name for p in self.dir.iterdir()), sorted(['-a take: 100%.wav', 'short.wav', 'silent.wav', 'text.wav']))


def clicks(first, step, count):
    """Ticks with every other one softer, as a click in eighths has."""
    x = np.zeros(round((first+step*count)*SR)+SR)
    for i in range(count):
        at = round((first+i*step)*SR)
        x[at:at+300] += np.exp(-np.arange(300)/60)*(1 if i % 2 == 0 else .6)
    return x


if __name__ == '__main__':
    unittest.main()
