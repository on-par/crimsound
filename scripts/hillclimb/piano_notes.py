"""Notes of a recorded piano, chords and all, as a MIDI file. See piano.md, or run it with -h. An alternative to
`transcribe` in run.py, which nothing uses unless asked.

Every pitch has a template, a row of slightly stretched partials, and the spectrum is taken apart into how much of each
there is. Long windows first, which tell neighbouring notes apart and learn how strong the partials of this piano are,
then short ones, only for the pitches found, which tell when. A note begins where its pitch is struck and at no other
place, so one that flickers, beats or dips behind a louder one stays one note. Nothing here knows a song, a key or a
time. All times are the recording's own.
"""
import argparse
import math
import os
from pathlib import Path
import subprocess
import sys
import tempfile
from typing import NamedTuple

import mido
import numpy as np
from scipy import fft, ndimage, signal

SR = 22050
LOW, HIGH = 21, 108
TOP_HZ = 4200
BACKGROUND = 3e-4                         # of the loudest partial: what is never explained by notes
HATS = np.array([1, 2, 3, 4, 5, 6, 7, 8, 10, 13, 17, 21])  # partials whose strength is learned, the others lie between
HOP_S = .01                               # of the second pass, in which notes are followed
HARMONIC = (12, 19, 24, 28, 31, 34, 36)   # semitones from a note to its partials
NEEDED = 1.5                              # how much worse a strike must fit without a note, see `needed`
DOUBT = 4                                 # so much more for a weak note on a partial of a stronger one
UNHEARD = 3                               # and so much for one that rises where nothing is heard to be struck
RINGS_DB = 9                              # a ringing note is a stronger one even if it is this much softer
AGAIN_DB = 3                              # what a sounding note's partials gain when it is struck again
SHARE = .15                               # of its partials, this many may gain less
FAINT = .07                               # of the strongest note struck with it: below this it is none
TREBLE = 67                               # from here on a note may have hardly more than its fundamental
GRID_EASE = .85                           # of any proof, where a strike falls on the grid
OVER_DB, SILENT_DB = 40, -58              # a note is over this far below its strike, or the loudest there is
FLOOR_DB = -60


def usual(peaks, percent):
    """What counts as loud: nearly the loudest, so that one thump does not decide. But where little is played most of a
    recording is silence, and nearly the loudest would be too."""
    return max(np.percentile(peaks, percent), .1*peaks.max())


class Note(NamedTuple):
    start: float     # seconds of the recording
    length: float
    pitch: int
    velocity: int


class Pulse(NamedTuple):
    step: float      # a sixteenth, in seconds
    offset: float    # of the first one


def pulse(click, sr, beat):
    """The sixteenths of a click. Found modulo a sixteenth, so a click in quarters, eighths or sixteenths, accented or
    not, gives the same answer. A phase found modulo a beat is undefined when a click ticks in eighths."""
    block = max(1, round(sr*.002))
    if len(click) < block:
        raise ValueError('pulse: the click is empty')
    peaks = abs(click[:len(click)//block*block]).reshape(-1, block).max(axis=1)
    loud = np.flatnonzero(peaks > peaks.max()*.25)
    ticks = loud[np.diff(loud, prepend=-99) > min(40, beat/8*sr/block)]*block/sr
    if peaks.max() <= 0 or len(ticks) < 3:
        raise ValueError('pulse: fewer than three clicks')
    step = beat/4
    turn = np.mean(np.exp(2j*np.pi*ticks/step))
    if abs(turn) < .5:
        raise ValueError(f'pulse: the clicks do not keep a beat of {beat:.3f} s')
    return Pulse(step, float(np.angle(turn)/(2*np.pi)*step % step))


def spectrum(x, size, hop):
    """Frequency by time, magnitude. Of the energy of all channels: in a mono sum, opposite phases cancel."""
    window = signal.windows.hann(size, sym=False).astype('f')
    total = 0
    for side in x.T:
        side = np.pad(side, (size//2, size//2))
        frames = np.lib.stride_tricks.sliding_window_view(side, size)[::hop]
        total = total+abs(fft.rfft(frames*window, axis=1, workers=4)*(2/window.sum()))**2
    return np.sqrt(total/x.shape[1]).astype('f').T


def tuning(mag, hz):
    """How far the piano is from A = 440, in semitones, from -0.5 to 0.5."""
    use = (hz > 200) & (hz < 1200)
    row = mag[use]
    top = row[1:-1]
    k, t = np.nonzero((top > row[:-2]) & (top >= row[2:]) & (top > mag.max()*.02))
    if not len(k):
        return 0.
    a, b, c = (np.log(row[k+i, t]+1e-9) for i in range(3))
    at = hz[use][k+1]+np.clip(.5*(a-c)/np.minimum(a-2*b+c, -1e-6), -.5, .5)*(hz[1]-hz[0])
    turn = np.sum(top[k, t]*np.exp(2j*np.pi*12*np.log2(at/440)))
    return float(np.angle(turn)/(2*np.pi))


def partial_hz(pitch, n, tune):
    """Strings are stiff: the higher a partial, the sharper."""
    stretch = max(1e-4, 3.5e-4*2**((pitch-60)/9))
    return n*440*2**((pitch-69+tune)/12)*np.sqrt(1+stretch*n*n)


def partials(size, sr, tune):
    """Pitch by frequency by hat: the partials around each hat, as a window of this size shows them."""
    bins = int(TOP_HZ*size/sr)
    out = np.zeros((HIGH-LOW+1, bins, len(HATS)), 'f')
    for p in range(LOW, HIGH+1):
        for n in range(1, HATS[-1]+1):
            at = partial_hz(p, n, tune)*size/sr
            if at > bins-2:
                break
            # The lobe of a Hann window, wider where a few cents are more than a bin.
            d = (np.arange(bins)-at)/np.sqrt(1+(.004*at)**2)
            near = abs(d) < 2
            d = d[near]
            with np.errstate(divide='ignore', invalid='ignore'):
                lobe = np.where(abs(abs(d)-1) < 1e-4, .5, np.sinc(d)/(1-d*d))
            for k in range(len(HATS)):
                share = np.interp(n, HATS, np.eye(len(HATS))[k])
                if share > 0:
                    out[p-LOW, near, k] += share/n*abs(lobe)
    return out


def bands(bins, count=8):
    """Broad bumps for what has no pitch: hammers, the room, hiss."""
    x = np.linspace(0, count-1, bins)
    return np.maximum(0, 1-abs(x[:, None]-np.arange(count))).astype('f')


def compose(shapes, heights):
    w = np.einsum('pfk,pk->fp', shapes, heights, optimize=True)
    # As strong as its partials together, whatever the window.
    n = np.arange(1, HATS[-1]+1)
    amp = np.stack([np.interp(n, HATS, h)/n for h in heights])
    return (w/np.linalg.norm(amp, axis=1)).astype('f')


def take_apart(v, shapes, heights, h, rounds, learn=False, old=None):
    """Nonnegative factors of `v` by multiplicative steps for a beta divergence of a half, which hears soft partials
    beside loud ones. Returns the activations of the pitches, and how strong the partials are. What is 0 in `h` stays 0.
    `old` is a spectrum for each column that may go on in some strength."""
    noise = bands(len(v))
    count = len(shapes)
    h = np.concatenate([h, np.full((noise.shape[1], v.shape[1]), BACKGROUND)]).astype('f')
    w = np.concatenate([compose(shapes, heights), noise], axis=1)
    v = v+np.float32(BACKGROUND)
    goes = np.full(v.shape[1], .5, 'f')
    for i in range(rounds):
        y = w@h+np.float32(BACKGROUND)
        if old is not None:
            y += old*goes
        s = 1/np.sqrt(y)
        q = v*s*s*s
        if learn and i % 6 == 5 and i < rounds-8:
            up, down = (heights*np.einsum('pfk,fp->pk', shapes, m@h[:count].T, optimize=True) for m in (q, s))
            # Learned with some help from the neighbours: a pitch alone could learn to be the octave above it.
            up, down = (m+ndimage.gaussian_filter1d(m, 3, axis=0, mode='nearest') for m in (up, down))
            least = 1e-3*down.max()+1e-12
            heights = np.clip(heights*(up+least)/(down+least), .02, 20)
            heights /= np.maximum(heights[:, :3].mean(axis=1, keepdims=True), 1e-6)
            w[:, :count] = compose(shapes, heights)
            continue
        h *= (w.T@q)/(w.T@s+np.float32(1e-3))
        if old is not None:
            goes = np.minimum(1, goes*(old*q).sum(axis=0)/((old*s).sum(axis=0)+np.float32(1e-6)))
    return h[:count], heights


def strikes(x, sr):
    """Where something begins, whatever its pitch: how much the spectrum gains, in dB. And that spectrum, every 5 ms."""
    hop = round(sr*HOP_S/2)
    mag = spectrum(x, 1024, hop)
    edges = np.unique(np.geomspace(3, min(400, len(mag)-1), 49).astype(int))
    rows = np.add.reduceat(mag[:edges[-1]], edges[:-1], axis=0)
    loud = max(1e-9, usual(rows.max(axis=0), 99))
    rows = 20*np.log10(np.maximum(rows/loud, 10**(-55/20)))
    gain = np.zeros(rows.shape[1])
    gain[3:-3] = np.maximum(0, rows[:, 6:]-rows[:, :-6]).mean(axis=0)
    gain = np.maximum(0, gain-ndimage.median_filter(gain, 201))
    at = signal.find_peaks(gain, height=1.2, prominence=.8, distance=8)[0]
    # The gain is steepest when a strike enters the window, 8 ms before its middle stands on it.
    return at*hop/sr+.008, gain[at], mag


def struck(a, hits, on_grid):
    """The frames in which one pitch may be struck. `a` is its level in dB. Generous: `needed` decides."""
    step = np.zeros(len(a))
    step[3:-3] = a[6:]-a[:-6]
    found = []
    for t in signal.find_peaks(step, height=1.5, distance=5)[0]:
        before, after = a[max(0, t-9):t+1].min(), a[t:t+10].max()
        rise = after-before
        if a[min(len(a)-1, t+5)]-a[max(0, t-5)] < .6*rise:
            continue                       # swells: two strings that beat, not a hammer
        need = 8. if before <= -40 else 3. if hits[max(0, t-5):t+6].any() else 10.
        if after < -42 or rise < need*(GRID_EASE if on_grid(t) else 1):
            continue
        if found and t-found[-1][0] < 9:
            if rise <= found[-1][1]:
                continue
            found.pop()
        found.append((int(t), rise))
    return [t for t, _ in found]


def fit(u, atoms, h, rounds):
    """Each row of `h` explains the spectrum `u` by itself. Returns them refined, and how far from it each stays. The last
    atom is what rang before. It only decays: if it could grow, a chord struck again would be the old one, louder."""
    for _ in range(rounds):
        s = 1/np.sqrt(h@atoms.T+np.float32(BACKGROUND))
        h = h*((u*s*s*s)@atoms)/(s@atoms+np.float32(1e-6))
        h[:, -1] = np.minimum(1, h[:, -1])
    y = np.sqrt(h@atoms.T+np.float32(BACKGROUND))
    return h, (2*y+2*u/y-4*np.sqrt(u)).sum(axis=1)


def needed(u, old, w, pitches, trust, others, own):
    """Which of `pitches` a strike cannot do without, and how strong each is. `u` is the spectrum after it and `old` the
    one before, which goes on in some strength. `trust` is how far to believe each pitch, `others` are struck soon after,
    and `own` has the bins of every pitch's first partials. The least needed note goes first, then all are weighed anew,
    so that of an octave and its ghost the right one stays."""
    u = u+np.float32(BACKGROUND)
    atoms = np.concatenate([w[:, pitches+others], bands(len(u))*.1, old[:, None]], axis=1).astype('f')
    h, _ = fit(u, atoms, np.full((1, atoms.shape[1]), .1, 'f'), 40)
    h, far = fit(u, atoms, h, 10)
    left = list(range(len(pitches)))
    while left:
        tries = np.repeat(h, len(left), axis=0)
        tries[np.arange(len(left)), left] = 0
        tries, worse = fit(u, atoms, tries, 15)
        proof = (worse-far[0])*np.take(trust, left)
        for k, i in enumerate(left):
            at = own[pitches[i], [0, 1, 2, 4]]
            # Partials past the spectrum were given its last bin, where anything would do.
            there = (at < len(u)-1) & (u[at] > .3*h[0, i]*w[at, pitches[i]])
            # A phantom an octave or a twelfth below what really sounds lacks most of its first partials, and always the
            # lowest. A real note may be duller than the piano usually is, and in the treble have that one alone.
            stands = there.sum() >= 3 or there[0] and (there[1] or pitches[i]+LOW >= TREBLE)
            if h[0, i] < FAINT*h[0, left].max() or not stands:
                proof[k] = 0
            # A weak note on a partial of a stronger one is mostly that partial, so it has to prove more.
            elif any(pitches[i]-pitches[j] in HARMONIC and h[0, i] < .35*h[0, j] for j in left):
                proof[k] /= DOUBT
        i = int(np.argmin(proof))
        if proof[i] > NEEDED:
            break
        h, far = tries[i:i+1], worse[i:i+1]
        left.pop(i)
    return {pitches[i]: float(h[0, i]) for i in left}


def ending(a, t, top):
    """The frame at which a note struck at `t` is over: `OVER_DB` below its strike for 60 ms."""
    low = a[t+9:] < max(top-OVER_DB, SILENT_DB)
    stay = np.flatnonzero(np.convolve(low, np.ones(6), 'valid') == 6) if len(low) >= 6 else []
    if not len(stay):
        return len(a)-1
    end = t+9+int(stay[0])
    # A damper falls fast: the key was let go where the fall begins.
    back = a[max(t+3, end-25):end+1]
    if back.max()-back[-1] > 10:
        fall = np.flatnonzero(back > back[-1]+.7*(back.max()-back[-1]))
        end = max(t+5, end-len(back)+1+int(fall[-1]))
    return end


def transcribe(x, sr, grid=None):
    """`x` is mono, or frames by channels. `grid` is what `pulse` makes of a click. Returns notes in order."""
    x = np.asarray(x, 'f')
    x = x[:, None] if x.ndim == 1 else x
    if sr != SR:
        raise ValueError(f'transcribe: needs {SR} Hz, got {sr}')
    if len(x) < 4096 or not np.isfinite(x).all():
        raise ValueError('transcribe: too short, or not a number')
    end = len(x)/sr
    # A strike is a gain, so a recording that begins with one needs a moment of silence before it.
    lead = sr//2 if abs(x[:sr//10]).max() > .01*abs(x).max() else 0
    x = np.pad(x, ((lead, 0), (0, 0)))
    hz = fft.rfftfreq(4096, 1/sr)
    long = spectrum(x, 4096, 441)
    loud = usual(long.max(axis=0), 99.5)
    if loud < 1e-6:
        return []
    long /= loud
    tune = tuning(long, hz)
    shapes = partials(4096, sr, tune)
    flat = np.ones((len(shapes), len(HATS)))
    start = np.full((len(shapes), long.shape[1]), .05, 'f')*long.max(axis=0)
    h, heights = take_apart(long[:shapes.shape[1]], shapes, flat, start, 60, learn=True)
    hop = round(sr*HOP_S)
    short = spectrum(x, 2048, hop)/loud
    shapes = partials(2048, sr, tune)
    times = np.arange(short.shape[1])*hop/sr
    # Only what the long windows have, or had a moment ago, may sound in the short ones.
    wide = ndimage.maximum_filter1d(h, 11, axis=1)
    may = wide > np.maximum(10**(-50/20)*h.max(), 10**(-36/20)*wide.max(axis=0))
    place = np.clip(np.round(times*sr/441).astype(int), 0, h.shape[1]-1)
    h, _ = take_apart(short[:shapes.shape[1]], shapes, heights, (h[:, place]+1e-4)*may[:, place], 30)
    notes = notes_of(h, *strikes(x, sr), spectrum(x, 512, round(sr*HOP_S/2)), hop/sr,
                     grid and grid._replace(offset=grid.offset+lead/sr),
                     long, partials(4096, sr, tune), heights, 441/sr, tune)
    notes = [n._replace(start=max(0., n.start-lead/sr)) for n in notes] if lead else notes
    # Where a recording is cut off while it sounds, the cut is heard as a strike.
    return [n for n in notes if n.start < end-.03]


def notes_of(h, hit_times, hit_gains, brief, sharp, frame, grid, long, shapes, heights, long_frame, tune):
    """Strikes from the levels `h`, proven by the spectra: `long` windows, and the `brief` and `sharp` ones twice a
    `frame`."""
    ref = usual(h.max(axis=0), 99)
    if ref <= 0:
        return []
    level = 20*np.log10(np.maximum(h/ref, 10**(FLOOR_DB/20)))
    hits = np.zeros(h.shape[1], bool)
    hits[np.clip(np.round(hit_times/frame).astype(int), 0, len(hits)-1)] = True

    def on_grid(t):
        if grid is None:
            return False
        off = (t*frame-grid.offset)/grid.step
        return abs(off-round(off)) < .12

    maybe = []
    for i, a in enumerate(level):
        for t in struck(a, hits, on_grid) if a.max() > -42 else []:
            # Where half of the gain has come: the middle of a window then stands on the strike.
            part = h[i, max(0, t-9):t+10]
            low, peak = part[:10].min(), part[-10:].max()
            at = (max(0, t-9)+int(np.flatnonzero(part >= (low+peak)/2)[0]))*frame
            near = np.flatnonzero(abs(hit_times-at) <= .04)
            if len(near):
                at = float(hit_times[near[np.argmax(hit_gains[near])]])
            maybe.append((at, i, t))
    # Struck again while it sounds, or a moment after it was damped, a note may hardly rise. So whatever sounds at a
    # strike may be part of it.
    seen = {(i, t+d) for _, i, t in maybe for d in range(-8, 9)}
    for at in hit_times:
        t = min(level.shape[1]-1, round(at/frame))
        now = level[:, t+2:t+10].max(axis=1, initial=FLOOR_DB)
        for i in np.flatnonzero(now > max(-36, now.max()-22)):
            if (i, t) not in seen:
                maybe.append((float(at), int(i), t))
    maybe.sort()
    groups = []
    for m in maybe:
        if groups and m[0]-groups[-1][0][0] < .035:
            groups[-1].append(m)
        else:
            groups.append([m])
    bins = shapes.shape[1]
    bins_hz = 4096/22050
    def moments(shift):
        at = np.round((np.array([g[0][0] for g in groups])+shift)/long_frame).astype(int)
        return long[:bins, np.clip(at, 0, long.shape[1]-1)]
    if not groups:
        return []
    new, old = moments(.11), moments(-.11)
    # The long window before a strike also has what was damped just before it, so a repeated note would pass for one that
    # goes on. The short windows know how much is left of each region at the last moment.
    def last(shift):
        at = np.round((np.array([g[0][0] for g in groups])+shift)/(frame/2)).astype(int)
        return ndimage.uniform_filter1d(brief[:bins//4+2, np.clip(at, 0, brief.shape[1]-1)], 5, axis=0)
    left = np.minimum(1, (last(-.03)+1e-6)/(last(-.11)+1e-6))
    old = old*left[np.round(np.arange(bins)/4).astype(int)]
    size = np.maximum(new.max(axis=0), 1e-6)
    new, old = new/size, old/size
    pitches = [sorted({m[1] for m in g}) for g in groups]
    own = np.array([[min(bins-1, round(partial_hz(p, n, tune)*bins_hz)) for n in (1, 2, 3, 4, 5, 6, 7, 8)]
                    for p in range(LOW, HIGH+1)])
    # A string that is struck again gains at all of its partials at once. One that only sounds on gains where it shares
    # some with a new note.
    def gains(i, at):
        t = round(at/(frame/2))
        # The shortest window that still keeps its partials apart sees best what is between a damper and a hammer.
        mag, size, back = (sharp, 512, 3) if i+LOW >= 53 else (brief, 1024, 6)
        rise = []
        for n in range(1, 9):
            k = round(partial_hz(i+LOW, n, tune)*size/22050)
            if k > len(mag)*.8:
                break
            part = mag[max(0, k-1):k+2]
            rise.append(part[:, t+2:t+12].max(initial=1e-6)/max(part[:, max(0, t-back)].max(initial=0), 1e-6))
        return 20*np.log10(np.quantile(rise, SHARE))
    trust = []
    for k, (group, those) in enumerate(zip(groups, pitches)):
        at, t = group[0][0], group[0][2]
        heard = len(hit_times) > 0 and abs(hit_times-at).min() < .04
        # A strike is likelier on a sixteenth. That is all the grid does: its time stays as played.
        sure = (1 if heard else 1/UNHEARD)/(GRID_EASE if on_grid(t) else 1)
        row = []
        for i in those:
            before = level[:, max(0, t-12):max(1, t-4)].max(axis=1)
            now = level[i, t:t+10].max()
            under = max(before[i-far] for far in HARMONIC if i >= far) if i >= HARMONIC[0] else FLOOR_DB
            if before[i] <= -36:
                # New, but on a partial of one that rings as strongly: most likely that one, and surely if nothing was
                # struck.
                shared = under > now-RINGS_DB
                row.append(0. if shared and not heard else sure/DOUBT if shared else sure)
                continue
            g = gains(i, at)
            # One that sounds on may be such a partial too, if it is much softer.
            row.append(0. if g < AGAIN_DB else sure/DOUBT if under > now+6 else sure)
            if g >= AGAIN_DB and heard:
                # It was stopped and struck anew, so what the long window still has of it is no excuse. Twice the gain,
                # because the short window too has some of both sides.
                near = np.unique(own[i][:, None]+np.arange(-2, 3))
                old[near[near < bins], k] *= 10**(-min(g, 15)/10)
        trust.append(row)
    soon = [sorted({m[1] for g in groups[k+1:k+8] if g[0][0] < groups[k][0][0]+.2 for m in g}-set(pitches[k]))
            for k in range(len(groups))]
    # A struck string is brighter than one that rings, so the partials are learned again from the strikes alone: first
    # from all notes there may be, then from those that were needed.
    stay = pitches
    for _ in range(2):
        may = np.zeros((len(shapes), len(groups)), 'f')
        for k in range(len(groups)):
            may[list(stay[k])+soon[k], k] = .1
        _, heights = take_apart(new, shapes, heights, may, 60, learn=True, old=old)
        w = compose(shapes, heights)
        stay = [needed(new[:, k], old[:, k], w, pitches[k], trust[k], soon[k], own) for k in range(len(groups))]
    kept = [[] for _ in level]
    for group, which, loud in zip(groups, stay, size):
        for _, i, t in group:
            if i in which:
                # As loud as when it was struck: until the long window looks, a high note has lost much of it.
                fell = h[i, t:t+10].max()/max(h[i, t+2:t+20].mean(), 1e-9)
                kept[i].append((group[0][0], t, which[i]*loud*min(fell, 4)))
    rows = []
    for i, found in enumerate(kept):
        ends = [ending(level[i], t, level[i, t:t+10].max())*frame for _, t, _ in found]
        for k, (at, _, gain) in enumerate(found):
            end = min(ends[k], found[k+1][0]) if k+1 < len(found) else ends[k]
            rows.append([at, max(.06, end-at), i+LOW, gain])
    return tidy(rows)


def tidy(rows):
    """Velocities from what each strike added, and no pitch over itself."""
    if not rows:
        return []
    full = np.percentile([r[3] for r in rows], 95)
    # CrimSound plays a velocity of v as loud as v (0.4 + 0.6 v): this is the way back, with 104 for the loud ones.
    top = 104/127*(.4+.6*104/127)
    out, last = [], {}
    for at, length, pitch, gain in sorted(rows):
        want = top*gain/full
        v = (-.4+np.sqrt(.16+2.4*want))/1.2
        note = Note(float(at), float(length), int(pitch), int(np.clip(round(127*v), 8, 124)))
        if pitch in last:
            i = last[pitch]
            before = out[i]
            if note.start-before.start < .05:
                continue
            out[i] = before._replace(length=min(before.length, note.start-before.start))
        last[pitch] = len(out)
        out.append(note)
    return out


def write_midi(path, notes, bpm):
    """Ticks are seconds of the recording at this tempo, so nothing moves to a grid."""
    if not notes:
        raise ValueError('write_midi: no notes')
    per = 960*bpm/60
    events = []
    for n in notes:
        on = max(0, round(n.start*per))
        events += [(on, 1, n.pitch, n.velocity), (max(on+1, round((n.start+n.length)*per)), 0, n.pitch, 0)]
    song = mido.MidiFile(type=0, ticks_per_beat=960)
    track = song.add_track()
    track.append(mido.MetaMessage('set_tempo', tempo=mido.bpm2tempo(bpm)))
    last = 0
    for tick, on, pitch, velocity in sorted(events):
        track.append(mido.Message('note_on' if on else 'note_off', note=pitch, velocity=velocity, time=tick-last))
        last = tick
    song.save(path)


def fail(name, code, text):
    print(f'{name} {code} {text}', file=sys.stderr)
    raise SystemExit(code)


def decode(path, channels=None):
    """A local file at the rate the transcriber needs, with the channels it has."""
    local = ['-protocol_whitelist', 'file', '-i', f'file:{path}']
    def ran(command, **how):
        try:
            done = subprocess.run(command, capture_output=True, stdin=subprocess.DEVNULL, **how)
        except FileNotFoundError:
            fail('PIANO-FFMPEG', 3, f'{command[0]} is not on the PATH')
        if done.returncode:
            fail('PIANO-DECODE', 3, f'{path}: {command[0]} {done.returncode}, {done.stderr.decode(errors="replace").strip()}')
        return done.stdout
    if channels is None:
        found = ran(['ffprobe', '-v', 'error', '-select_streams', 'a:0', '-show_entries', 'stream=channels',
                     '-of', 'default=nw=1:nk=1', *local]).split()
        if not found:
            fail('PIANO-DECODE', 3, f'{path}: no audio in it')
        channels = int(found[0])
    raw = ran(['ffmpeg', '-v', 'error', '-nostdin', *local, '-map', '0:a:0', '-ac', str(channels), '-ar', str(SR),
               '-f', 'f32le', 'pipe:1'])
    return np.frombuffer(raw, '<f4').reshape(-1, channels)


def save(path, notes, bpm, force):
    """Whole or not at all, and over another file only if asked."""
    handle, name = tempfile.mkstemp(prefix='.'+path.name, suffix='.part', dir=path.parent)
    os.close(handle)
    part = Path(name)
    try:
        write_midi(part, notes, bpm)
        if force:
            part.chmod(0o644)
            part.replace(path)
        else:
            with path.open('xb') as out:   # it may have come into being since main looked
                out.write(part.read_bytes())
    finally:
        part.unlink(missing_ok=True)


def main(argv=None):
    parser = argparse.ArgumentParser(description='Write the notes of a recorded solo piano as MIDI, in its own time.')
    parser.add_argument('input', type=Path, help='a local audio file, anything ffmpeg reads')
    parser.add_argument('output', type=Path, help='the .mid file to write')
    parser.add_argument('--bpm', type=float, required=True, help='tempo of the MIDI file, 10 to 400. Moves no note')
    parser.add_argument('--click', type=Path, help='a click at that tempo with the same start as the input')
    parser.add_argument('--force', action='store_true', help='replace the output if it exists')
    args = parser.parse_args(argv)
    if not (math.isfinite(args.bpm) and 10 <= args.bpm <= 400):
        parser.error('--bpm has to be from 10 to 400')
    if args.output.suffix.lower() not in ('.mid', '.midi'):
        parser.error('the output has to end in .mid or .midi')
    sources = [args.input]+([args.click] if args.click else [])
    for path in sources:
        if not path.is_file():
            fail('PIANO-INPUT', 2, f'{path}: no such file')
        if args.output.exists() and args.output.samefile(path):
            fail('PIANO-OUTPUT', 2, f'{args.output}: is read from, so it is not written to')
    if not args.output.parent.is_dir():
        fail('PIANO-OUTPUT', 2, f'{args.output.parent}: no such folder')
    if (args.output.exists() or args.output.is_symlink()) and not args.force:
        fail('PIANO-EXISTS', 2, f'{args.output}: exists, --force replaces it')
    try:
        grid = pulse(decode(args.click, 1)[:, 0], SR, 60/args.bpm) if args.click else None
        notes = transcribe(decode(args.input), SR, grid)
    except ValueError as e:
        fail('PIANO-AUDIO', 4, str(e))
    if not notes:
        fail('PIANO-NOTES', 5, f'{args.input}: no notes found, nothing written')
    try:
        save(args.output, notes, args.bpm, args.force)
    except FileExistsError:
        fail('PIANO-EXISTS', 2, f'{args.output}: exists, --force replaces it')
    except OSError as e:
        fail('PIANO-OUTPUT', 6, str(e))
    print(f'{args.output}: {len(notes)} notes, {notes[0].start:.2f} to {max(n.start+n.length for n in notes):.2f} s')


if __name__ == '__main__':
    main()
