# Notes of a recorded piano

`piano_notes.py` writes what a solo piano plays, chords included, as a MIDI file. It knows no song, key or folder, and
nothing else here uses it. It needs Python 3.11 with numpy, scipy and mido, and `ffmpeg` and `ffprobe` on the PATH.
Nothing leaves the computer.

```sh
python scripts/hillclimb/piano_notes.py take.wav take.mid --bpm 92
python scripts/hillclimb/piano_notes.py take.wav take.mid --bpm 92 --click click.wav --force
python scripts/hillclimb/test_piano_notes.py
```

- `--bpm` is the tempo written into the MIDI file, so that bars fall right. It moves no note: ticks are the recording's
  own seconds, from its first sample, at 960 to a beat.
- `--click` is a click at that tempo which starts when the recording does, in quarters, eighths or sixteenths. Weak
  strikes near a sixteenth are then believed a little sooner. Nothing is quantized.
- An output that exists is left alone without `--force`. The input is never written to.

Errors are one line with a name and the exit code: 2 for arguments and files, 3 for decoding, 4 for audio or a click
that cannot be used, 5 if no notes were found, 6 if the file could not be written. Nothing is written then.

From Python, `transcribe(x, 22050, grid)` takes samples, mono or frames by channels, and returns `Note`s. `grid` is
`None` or what `pulse` makes of a click.

## What to expect

- One piano alone. Other instruments come out as wrong notes.
- Keep it in stereo: a mono sum cancels what the sides have in opposite phase.
- A note struck again quickly under the held pedal is often taken for one that rings on. An octave above a loud note may
  be added, or missed if it is real and soft.
- High notes with few partials, over a chord that has the same partials, are missed more often than others.
- Lengths say how long a note is heard, which with the pedal is longer than the key was held. No pedal is written.
- Velocities compare strikes within one recording. They are made for CrimSound's velocity curve, with 104 for the loud
  ones.
- Where a recording begins in the middle of a sound, its notes start at 0. What is struck in the last 30 ms is left out.
- A click in triplets, or one that drifts from `--bpm`, is refused or of no use.
- Six minutes take about 15 seconds and 3 GB of memory. Cut much longer recordings into parts.

## Hearing it in CrimSound

`presets/piano.blood.in` has the track that goes with such notes, for the Grand Piano (preset 20): less below 150 Hz and
more above 4.5 kHz, light compression so that chords ring on, and the sides twice as wide. `run.py piano --render` uses
it with its own notes too. Use `render` of `run.py` with a folder called `piano` that has a `part.mid` of this script.
