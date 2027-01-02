"""Transcribe a monophonic electric bass, as an addition to run.py, whose behaviour stays as it is.

With no factors the MIDI is the one run.py writes. Each factor is one change, so that trials can
tell them apart:
  octave   the fundamental, where run.py takes the strongest partial
  flicker  pitches and holes of up to three frames are taken for errors of the tracker
  attack   notes begin at the pluck that is heard, not at the frame that first has the pitch
  repeats  a pluck within a held pitch begins a new note
  ends     notes end when their sound has fallen by 30 dB, not when a long window has left it
  mono     a note ends where the next one begins, also after both went to the grid
  slides   a slide leaves no hole: the note before it is held through it, or from its pluck a note begins
  stutter  what lasts less than a 32nd and was not plucked, or repeats a pitch, belongs to the note before
  free     no note goes to the grid
  dynamics velocity follows how loud a note is, not its strongest partial, which a tracker's window blurs

Run from the repository root. Writes $H/v2/renders/bass/midi/NAME.mid and NAME.json.
"""
import argparse
import json
import re
import sys

import mido
import numpy as np
from scipy import fft, signal

import run
from run import BEAT, HOP, SR

FACTORS = ('octave', 'flicker', 'attack', 'repeats', 'ends', 'slides', 'stutter', 'mono', 'free', 'dynamics')
OUT = run.ROOT / 'v2/renders/bass/midi'
SIZE = 4096
LOW, HIGH = 30, 250         # Hz, as in run.transcribe
SHORTEST = .075             # seconds, as in run.transcribe
THIRTYSECOND = BEAT/8       # seconds, 121 ms at 62 bpm
FINE = 110                  # samples between two values of the envelopes


def fundamental(row, hz):
    """The strongest partial may be the second or third one of the string. Then the partials
    between its multiples are there too, and stand out from what is halfway to the next."""
    def at(f):
        k = round(f*SIZE/SR)
        return row[k-1:k+2].max()

    def stands(f, apart):
        return max(0, at(f)-(row[round((f-apart)*SIZE/SR)]+row[round((f+apart)*SIZE/SR)])/2)
    between = {d: np.mean([stands(hz*n/d, hz/d/2) for n in range(1, 3*d) if n % d])
               for d in (2, 3) if hz/d >= LOW}
    d = max(between, key=between.get, default=1)
    return hz/d if d > 1 and between[d] > .12*np.mean([at(hz*n) for n in (1, 2, 3)]) else hz


def track(x, octave):
    """MIDI pitch (0 for none) and strength of every frame."""
    mag = run.spectrum(x, SIZE, HOP)
    freq = fft.rfftfreq(SIZE, 1/SR)
    floor = mag.max()*.013
    pitches, strengths = np.zeros(len(mag), int), np.zeros(len(mag))
    for i, row in enumerate(mag):
        peaks = signal.find_peaks(row, height=max(floor, row.max()*.22))[0]
        peaks = peaks[(freq[peaks] >= LOW) & (freq[peaks] <= HIGH)]
        if len(peaks):
            k = max(peaks, key=row.__getitem__)
            a, b, c = row[k-1:k+2]
            hz = (k + .5*(a-c)/(a-2*b+c))*SR/SIZE
            if octave:
                hz = fundamental(row, hz)
            pitches[i], strengths[i] = round(69 + 12*np.log2(hz/440)), b
    return pitches, strengths


def steady(pitches):
    """Short runs take the pitch that stands on both sides of them."""
    out = pitches.copy()
    edges = np.flatnonzero(np.diff(out, prepend=-1, append=-1))
    for a, b in zip(edges, edges[1:]):
        if 0 < a and b < len(out) and b-a <= 3 and out[a-1] == out[b]:
            out[a:b] = out[b]
    return out


def envelopes(x):
    """Loudness in dB of three bands, every FINE samples."""
    out = []
    smooth = signal.butter(2, 25, fs=SR, output='sos')
    for band in ((40, 250), (250, 1000), (1000, 4000)):
        part = signal.sosfiltfilt(signal.butter(2, band, 'band', fs=SR, output='sos'), x)
        level = np.maximum(signal.sosfiltfilt(smooth, abs(part)), 0)[::FINE]
        out.append(20*np.log10(level + level.max()*.003 + 1e-9))
    return np.array(out)


def plucks(bands):
    """Seconds at which all bands together rise fastest."""
    rise = np.zeros(bands.shape[1])
    rise[2:-2] = np.maximum(0, bands[:, 4:]-bands[:, :-4]).mean(axis=0)
    return signal.find_peaks(rise, height=3, prominence=2, distance=14)[0]*FINE/SR


def bridged(notes, pitches, strengths, whole, hits):
    """A slide changes pitch too fast to be a note, so a hole is left in which the string sounds."""
    out = []
    for n, note in enumerate(notes):
        out.append(note)
        if n+1 == len(notes):
            break
        start, end = note[1], notes[n+1][0]
        i, j = round(start*SR/FINE), round(end*SR/FINE)
        if j-i < 4:                         # 20 ms
            continue
        top = whole[round(note[0]*SR/FINE):i+1].max()
        plucked = hits[(hits > start-.05) & (hits < end-SHORTEST)]
        stop = plucked[0] if len(plucked) else end
        quiet = np.flatnonzero(whole[i:round(stop*SR/FINE)] < top-20)
        note[1] = max(start, (i+quiet[0])*FINE/SR if len(quiet) else stop)
        for a, b in zip(plucked, [*plucked[1:], end]):
            at = slice(*(max(0, round((t*SR-SIZE/2)/HOP)) for t in (a+.02, b)))
            heard = pitches[at][pitches[at] > 0]
            if b-a >= SHORTEST and len(heard) and whole[round(a*SR/FINE):round(b*SR/FINE)].mean() > top-20:
                out.append([a, b, int(np.median(heard)), strengths[at].max()])
    return out


def settled(notes, hits):
    out = []
    for note in notes:
        touches = out and note[0]-out[-1][1] < .03
        plucked = len(hits) and abs(hits-note[0]).min() < .03
        brief = min(note[1]-note[0], note[0]-out[-1][0] if touches else 1) < .9*THIRTYSECOND
        if touches and brief and (note[2] == out[-1][2] or note[1]-note[0] < .9*THIRTYSECOND and not plucked):
            out[-1][1] = max(out[-1][1], note[1])
            out[-1][3] = max(out[-1][3], note[3])
            continue
        out.append(note)
    return out


def transcribe(x, factors=()):
    """(start, duration, pitch, strength) in seconds, as run.write_midi takes them."""
    unknown = set(factors)-set(FACTORS)
    if unknown:
        raise ValueError(f'transcribe: unknown factors {sorted(unknown)}')
    pitches, strengths = track(x, 'octave' in factors)
    if 'flicker' in factors:
        pitches = steady(pitches)
    bands = envelopes(x) if {'attack', 'repeats', 'ends', 'slides', 'stutter'} & set(factors) else None
    hits = plucks(bands) if {'attack', 'repeats', 'slides', 'stutter'} & set(factors) else np.zeros(0)

    def seconds(frame):
        return (frame*HOP + SIZE/2)/SR
    notes = []
    edges = np.flatnonzero(np.diff(pitches, prepend=0, append=0))
    for a, b in zip(edges, edges[1:]):
        if not pitches[a] or seconds(b)-seconds(a) < SHORTEST:
            continue
        cuts = [seconds(a)]
        if 'repeats' in factors:            # the first pluck belongs to the note's own beginning
            cuts += [t for t in hits if cuts[0]+.08 < t < seconds(b)-SHORTEST]
        for start, end in zip(cuts, cuts[1:]+[seconds(b)]):
            i, j = (round((t*SR-SIZE/2)/HOP) for t in (start, end))
            notes.append([start, end, int(pitches[a]), strengths[i:max(j, i+1)].max()])
    if 'attack' in factors and len(hits):
        for n, note in enumerate(notes):
            near = hits[np.argmin(abs(hits-note[0]))]
            if abs(near-note[0]) <= .08 and near < note[1]:
                if n and note[0]-notes[n-1][1] < SHORTEST:      # the one before rang until then
                    notes[n-1][1] = max(near, notes[n-1][0])
                note[0] = near
    if 'ends' in factors:
        whole = bands[0]
        for note in notes:
            i, j = (round(t*SR/FINE) for t in note[:2])
            part = whole[i:j]
            if len(part):
                below = np.flatnonzero(part[part.argmax():] < part.max()-30)
                if len(below):
                    note[1] = (i+part.argmax()+below[0])*FINE/SR
    if 'slides' in factors:
        notes = bridged(notes, pitches, strengths, bands[0], hits)
    if 'stutter' in factors:
        notes = settled(notes, hits)
    if 'dynamics' in factors:
        power = np.r_[0, np.cumsum(x.astype('f8')**2)]
        for note in notes:                  # past the pluck, and before a long note has faded
            i = min(len(x)-1, round((note[0]+.02)*SR))
            j = min(len(x), max(i+1, round(min(note[1], note[0]+.3)*SR)))
            note[3] = np.sqrt((power[j]-power[i])/(j-i))
    return [(s, e-s, p, v) for s, e, p, v in notes if e-s > .03]


def write_midi(path, notes, offset, factors=()):
    """run.write_midi, in which notes may stay off the grid and need not overlap."""
    if not notes:
        raise ValueError('transcribe: no notes')
    scale = np.percentile([n[3] for n in notes], 95)
    timed = []
    for start, duration, pitch, strength in notes:
        beat = start/BEAT-offset
        grid = round(beat*4)/4
        if 'free' not in factors and abs(grid-beat) < .03:
            beat = grid
        tick = max(0, round(960*(offset+beat)))
        if 'dynamics' in factors:           # an instrument's gain is f*(.4+.6*f), see synth.blood
            full = 102/127
            loud = full*(.4+.6*full)*strength/scale
            velocity = int(np.clip(round(127*(np.sqrt(.16+2.4*loud)-.4)/1.2), 1, 120))
        else:
            velocity = min(120, round(28+74*np.sqrt(strength/scale)))
        timed.append([tick, tick+round(duration*960/BEAT), pitch, velocity])
    if 'mono' in factors:
        timed.sort()
        kept = []
        for note in timed:
            if kept and note[0]-kept[-1][0] < 30:       # 30 ms: both are one pluck
                longer = max(kept[-1], note, key=lambda n: n[1]-n[0])
                kept[-1] = [kept[-1][0], *longer[1:]]
                continue
            if kept:
                kept[-1][1] = min(kept[-1][1], note[0])
            kept.append(note)
        timed = kept
    events = sorted(e for a, b, p, v in timed for e in ((a, v, p), (b, 0, p)))
    song = mido.MidiFile(type=0, ticks_per_beat=960)
    out = song.add_track()
    out.append(mido.MetaMessage('set_tempo', tempo=mido.bpm2tempo(62)))
    last = 0
    for tick, v, p in events:
        out.append(mido.Message('note_on' if v else 'note_off', note=p, velocity=v, time=tick-last))
        last = tick
    song.save(path)
    return len(timed)


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('name', help='lowercase letters, digits, dots and dashes')
    parser.add_argument('--factors', nargs='*', choices=(*FACTORS, 'all'), default=[])
    args = parser.parse_args()
    factors = list(FACTORS) if 'all' in args.factors else args.factors
    path = OUT/f'{args.name}.mid'
    if not re.fullmatch(r'[a-z0-9][a-z0-9.-]*', args.name) or path.exists():
        raise ValueError(f'name: {args.name} is taken or has other characters')
    OUT.mkdir(parents=True, exist_ok=True)
    notes = transcribe(run.read(run.REF/'Bass.m4a'), factors)
    count = write_midi(path, notes, run.phase(run.read(run.REF/'Click Track.m4a', 30)), factors)
    path.with_suffix('.json').write_text(json.dumps(dict(factors=factors, notes=count))+'\n')
    print(f'{count} notes, {path}')


if __name__ == '__main__':
    try:
        main()
    except (ValueError, OSError) as error:
        sys.exit(f'hillclimb-bass: {type(error).__name__} code {getattr(error, "errno", None) or 1}: {error}')
