# Comparing instruments locally

Run from the repository root on the Mac with the reference drive mounted.
The executable expects Blood and ffmpeg on PATH. Set up once with Python 3.11.

```sh
export H=/Volumes/UnrealT7/crimsound-hillclimb
mkdir -p "$H/scratch"
export TMPDIR="$H/scratch" PIP_CACHE_DIR="$H/pip" XDG_CACHE_HOME="$H/cache" PYTHONPYCACHEPREFIX="$H/pycache"
python3.11 -m venv "$H/venv"
"$H/venv/bin/python" -m pip install numpy scipy pyloudnorm mido
"$H/venv/bin/python" scripts/hillclimb/test_run.py
./hillclimb bass --render --score
./hillclimb bass --render --reuse-midi --score
```

Use `./hillclimb -h` for instrument names. Each run replaces files in
`$H/renders/<instrument>/`. Preserve a baseline before experimenting.
Keep MIDI fixed across trials. Score alone reads the last render. Use
one render per worktree at a time. The command temporarily installs a
Blood test in the iOS test host to bounce bus zero through the shared
48 kHz engine. The test contains paths and settings only. All audio,
MIDI and packed note events stay on the external drive outside git.

The reference directory is the local MultiTracks folder specified in
run.py. Source time zero is preserved. Click phase sets the grid for
snapping onsets within 3% of a beat at 62 BPM. The pitched tracker follows
up to five spectral peaks (one for bass) and suppresses likely overtones.
Drum onsets use flux and three frequency bands. Expect missed chords,
octave errors, merged repeats and approximate drum assignments. Vocal
presets approximate timbre and cannot sing words.

The score is the equal-weight mean of six errors divided by fixed scales.
Log-mel averages three FFT sizes (10 dB scale), MFCC excludes coefficient
zero (20), momentary K-weighted loudness uses 400 ms windows (10 LU),
brightness uses centroid (1000 Hz), attacks use positive log-mel changes
(3 dB), and pitch tracks the strongest partial (12 semitones). Lower is
better. These mono metrics include rests and level differences. Pitch is
a rough proxy for chords and noise. Peak is a separate mono diagnostic.
Check stereo clipping and listen before keeping a change.

## Bass

`bass.py` is a transcriber for a bass line that plays one note at a time. `run.py`
keeps its own. Each factor is one change, and `all` takes them together:

```sh
"$H/venv/bin/python" scripts/hillclimb/bass.py NAME --factors all
"$H/venv/bin/python" scripts/hillclimb/test_bass.py
```

It writes `$H/v2/renders/bass/midi/NAME.mid`, which a render takes as `part.mid`.
`presets/bass.blood.in` plays Jazz Bass from the pack Plus through an EQ and a
compressor. The pack has to be downloaded in the Mac app first, or the render
fails. Slides are held notes: the harness sends no pitch bend.
