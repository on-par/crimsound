import tempfile
import unittest
from pathlib import Path

import numpy as np
import mido
from run import pack_events, SR, BEAT, phase, transcribe, write_midi, score


class Harness(unittest.TestCase):
    def test_tone(self):
        t = np.arange(SR*2)/SR
        x = .2*np.sin(2*np.pi*440*t)*(t>.3)
        notes = list(transcribe(x,False,False))
        self.assertEqual(notes[0][2],69)
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp)/'test.mid'
            write_midi(path,notes,0,False)
            self.assertEqual(mido.MidiFile(path).tracks[0][1].note,69)
        self.assertEqual(score(x,x)['score'],0)
        self.assertGreater(score(x,x*.25)['lufs'],8)
        self.assertGreater(score(x,np.roll(x,SR//4))['attack'],0)
        self.assertGreater(score(x,.2*np.sin(2*np.pi*880*t))['pitch_semitones'],10)

    def test_overlapping_notes(self):
        with tempfile.TemporaryDirectory() as tmp:
            folder = Path(tmp)
            write_midi(folder/'part.mid', [(0, BEAT, 40, 1), (BEAT/2, BEAT, 40, 1)], 0, False)
            pack_events(folder)
            data = (folder/'events.bin').read_bytes()
            self.assertEqual(len(data), 14)
            for i in (0, 7):
                self.assertEqual(int.from_bytes(data[i+3:i+5], 'little'), 960)

    def test_second_player(self):
        with tempfile.TemporaryDirectory() as tmp:
            folder = Path(tmp)
            song = mido.MidiFile(type=0, ticks_per_beat=960)
            song.tracks.append(mido.MidiTrack([
                mido.Message('note_on', note=52, velocity=90),
                mido.Message('note_on', note=52, velocity=70, channel=1, time=10),
                mido.Message('note_off', note=52, time=90),
                mido.Message('note_off', note=52, channel=1, time=100)]))
            song.save(folder/'part.mid')
            pack_events(folder)
            data = (folder/'events.bin').read_bytes()
            self.assertEqual([(data[i], data[i+3], data[i+6]) for i in (0, 7)], [(0, 100, 90), (10, 190, 70 | 128)])

    def test_click(self):
        x = np.zeros(5*SR)
        x[((np.arange(5)+.2)*BEAT*SR).astype(int)] = 1
        self.assertAlmostEqual(phase(x),.2,delta=.006)
        self.assertEqual(len(list(transcribe(x,True,False))),5)


if __name__ == '__main__':
    unittest.main()
