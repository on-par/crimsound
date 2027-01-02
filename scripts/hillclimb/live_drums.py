"""A played drum kit, from a stereo recording to a MIDI file for CrimSound's kits. Offline, and by itself.

    python live_drums.py drums.m4a part.mid                  a new transcription
    python live_drums.py drums.m4a part.mid --retime old.mid the notes of old.mid, put where the strokes are heard

Strokes stay where they were played: nothing is snapped to a grid. Every threshold is relative to the
recording's own strokes or to what sounded just before, so none knows a song, a level or a delay.
"""
import argparse
from collections import defaultdict, deque
import subprocess

import mido
import numpy as np
from scipy import fft, ndimage, signal

SR = 44100
TICKS = 960
MS = SR // 1000                     # the step of the contours, close to a millisecond
STEP = MS / SR
LENGTH = .11                        # of a note: the kits play a stroke to its end whatever it is

KICK, SNARE, CLOSED, OPEN, LEFT_CRASH, RIGHT_CRASH = 36, 38, 42, 46, 49, 57
TOMS = {41: 82., 43: 97.5, 45: 116., 47: 138., 48: 150., 50: 179.}      # where the kits tune them, in Hz
# The velocity of a drum's loud strokes. Plates are played with restraint.
LOUD = {KICK: 112, SNARE: 112, 'tom': 104, 'plate': 96}

LOW, TOM, CRACK, BODY = (38, 58), (62, 130), (150, 260), (300, 900)
CLICK, AIR = (2000, 4500), (8000, 15500)


def read(path, seconds=None):
    limit = ['-t', str(seconds)] if seconds else []
    raw = subprocess.check_output(['ffmpeg', '-v', 'error', '-i', str(path), *limit,
                                   '-ac', '2', '-ar', str(SR), '-f', 'f32le', '-'])
    return np.frombuffer(raw, '<f4').reshape(-1, 2)


def db(power):
    return 10 * np.log10(np.maximum(power, 1e-11))


def contour(x, band, ms=6):
    """Power in a band per millisecond, left and right."""
    sos = signal.butter(4, band, 'bp', fs=SR, output='sos')
    return np.stack([ndimage.uniform_filter1d(signal.sosfilt(sos, side).astype(float)**2, ms*MS)[::MS]
                     for side in x.T], axis=1)


# ---------- where strokes begin

def sharpen(sums, near):
    """The moment in reach of `near` when what follows most exceeds what was there before, in any of the `sums`."""
    at = np.arange(max(12*MS, near-35*MS), min(len(sums[0])-1-6*MS, near+35*MS), 11)
    if not len(at):
        return near
    found = []
    for total in sums:
        after, before = (total[at+5*MS]-total[at])/(5*MS), (total[at-MS]-total[at-11*MS])/(10*MS)
        more = (after+1e-10)/(before+1e-10)
        found.append((more.max(), int(at[np.argmax(more)])))
    return max(found)[1]


def attacks(x):
    """Sample indices of strokes, loud or soft: of drums by all of their spectrum, of plates by its top."""
    size, hop = 1024, 220
    mono = np.pad(x.mean(axis=1), size//2)
    frames = np.lib.stride_tricks.sliding_window_view(mono, size)[::hop]
    window = signal.windows.hann(size).astype('f4')
    hz = fft.rfftfreq(size, 1/SR)
    edges = np.geomspace(60, 16000, 37)
    bank = np.array([(hz >= a) & (hz < max(b, a+50)) for a, b in zip(edges, edges[1:])], 'f4')
    bank /= np.maximum(1, bank.sum(axis=1, keepdims=True))
    level = np.concatenate([np.log1p(2000/window.sum()*abs(fft.rfft(frames[i:i+8192]*window, axis=1)) @ bank.T)
                            for i in range(0, len(frames), 8192)])
    wide = ndimage.maximum_filter1d(level, 3, axis=1)
    novelty = np.pad(np.maximum(0, level[3:]-wide[:-3]).mean(axis=1), (3, 0))
    novelty -= ndimage.median_filter(novelty, 81)
    found = [i*hop for i in signal.find_peaks(novelty, height=.22, distance=10)[0]]

    top = db(contour(x, AIR).mean(axis=1))
    smooth = ndimage.uniform_filter1d(top, 8)
    lag = 25
    rise = np.pad(smooth[lag:]-ndimage.minimum_filter1d(ndimage.uniform_filter1d(top, 20), 15)[:-lag], (lag, 0))
    loud = top > np.percentile(top, 99.5)-35
    found += [i*MS for i in signal.find_peaks(np.where(loud, rise, 0), height=3.5, distance=70)[0]]

    bright = signal.sosfilt(signal.butter(2, AIR[0], 'hp', fs=SR, output='sos'), x, axis=0)
    sums = [np.concatenate([[0], np.cumsum((z.astype(float)**2).sum(axis=1))]) for z in (np.diff(x, axis=0, prepend=x[:1]), bright)]
    out = []
    for i in sorted(sharpen(sums, i) for i in found):
        if not out or i-out[-1] > 35*MS:
            out.append(i)
    return np.array(out, dtype=int)


# ---------- what is struck

HZ = fft.rfftfreq(8192, 1/SR)
SLOW = signal.windows.hann(4410)                       # 100 ms, which tells 45 Hz from 75
MEDIUM = signal.windows.hann(2205)                     # 50 ms, which keeps a kick out of a snare's shell
FAST = np.concatenate([np.linspace(0, 1, MS), np.hanning(2*1400)[1400:]])      # 33 ms from the stroke on


def added(x, at, window):
    """Power per bin and side that a stroke adds, what there is after it, and what there was before."""
    size = len(window)
    def power(begin):
        rows = np.arange(begin, begin+size)
        seg = np.where(((rows >= 0) & (rows < len(x)))[:, None], x[np.clip(rows, 0, len(x)-1)], 0)
        return abs(fft.rfft(seg*window[:, None], 8192, axis=0))**2*4/window.sum()**2
    after, before = power(at-2*MS), power(at-5*MS-size)
    return np.maximum(0, after-before), after, before


def strokes(x):
    """What each attack adds: levels in dB per band, the pitch of a tom, and the shape of the top end."""
    at = attacks(x)
    air = contour(x, AIR)
    both = air.mean(axis=1)
    rows = []
    for n, i in enumerate(at):
        r = dict(at=i/SR, grows={})
        slow, medium, fast = (added(x, i, w) for w in (SLOW, MEDIUM, FAST))
        for name, band, (new, after, before) in (('low', LOW, slow), ('tom', TOM, slow), ('crack', CRACK, medium),
                                                 ('body', BODY, medium), ('click', CLICK, fast)):
            here = (HZ >= band[0]) & (HZ < band[1])
            r[name] = float(db(new[here].sum()/2))
            r['grows'][name] = float(db(after[here].sum())-db(before[here].sum()))
            if name == 'tom':
                r['lean'] = float(np.subtract(*db(new[here].sum(axis=0))))
        drum = (HZ >= TOM[0]) & (HZ < 300)
        r['hz'] = float(HZ[drum][np.argmax(slow[0][drum].sum(axis=1))])
        r['bottom'] = slow[0][HZ < 300]

        k = i//MS
        until = at[n+1]//MS if n+1 < len(at) else len(both)
        quiet = np.median(both[max(0, k-40):max(1, k-6)]) if k else 0
        # How fast the top end falls, while it is heard over what was there before.
        fall = db(both[k+30:min(k+430, until-8)])
        heard = np.flatnonzero(fall < db(quiet)+5)
        fall = fall[:heard[0]] if len(heard) else fall
        r['slope'] = float(-np.polyfit(np.arange(len(fall))*STEP, fall, 1)[0]) if len(fall) >= 60 else None
        peak = float(both[k:k+25].max(initial=0))
        after = both[k+50:min(k+120, until-8)]
        # A plate speaks slower than a stick on a skin: its stroke is where it is half its way out of the quiet, in dB.
        early = max(0, k-15)
        half = np.flatnonzero(both[early:k+40] > np.sqrt(max(quiet, 1e-11)*max(peak, 1e-11)))
        r |= dict(quiet=float(quiet), peak=peak, ring=float(after.mean()) if len(after) >= 15 else 0.,
                  air_at=float((early+half[0])*STEP) if len(half) and half[0] else i/SR,
                  air_lean=float(np.subtract(*db(air[k:k+120].sum(axis=0)))))
        rows.append(r)
    return rows


def loudest(values):
    """The level of a drum's loud strokes, which one freak stroke does not move."""
    return float(np.percentile(values, 95)) if len(values) else -100.


def drums(rows):
    """Adds to each stroke which skins it struck, as (key, level in dB). Several may be struck at once."""
    for r in rows:
        r['skins'] = []
    # A kick has the bottom octave, which toms lack: they only ring down there.
    top = loudest([r['low'] for r in rows if r['low'] > r['tom']-7])
    for r in rows:
        if r['low'] > top-12 and r['low'] > r['tom']-7 and r['grows']['low'] > 5:
            r['skins'].append((KICK, r['low']))
    # A snare has both its shell and its wires. Beside another drum only a loud one can be told from that
    # drum's own stick. Alone it may be a ghost.
    def like_snare(r):
        grows = r['grows']
        return r['body'] > r['crack']-18 and r['click'] > r['crack']-18 and grows['crack'] > 7 and grows['body'] > 7 and grows['click'] > 7
    full = [r for r in rows if like_snare(r) and r['crack'] > max(r['low'], r['tom'])-7]
    shell, wires = loudest([r['crack'] for r in full]), loudest([r['body'] for r in full])
    for r in full:
        ghost = not r['skins'] and r['crack'] > max(shell-26, r['tom']+3)
        if r['crack'] > shell-8 and r['body'] > wires-8 or ghost:
            r['skins'].append((SNARE, r['crack']))
    # Toms have a pitch of their own, and a stick.
    def like_tom(r):
        if SNARE in [k for k, _ in r['skins']] and r['hz'] > CRACK[0]:
            return False                              # that is the snare's shell
        fresh = r['grows']['tom'] > 2.5 and r['grows']['click'] > 4
        # Over the ring of the stroke before it, a tom may add only its stick and its body.
        again = r['grows']['tom'] > -.5 and r['grows']['body'] > 2.5 and r['click'] > stick-6
        return (fresh or again) and r['tom'] > r['body']-3 and (
            r['tom'] > r['crack']-12 and r['grows']['tom'] > 6 if r['skins'] else r['tom'] > r['crack']-3)
    stick = np.inf
    toms = [r for r in rows if like_tom(r) and KICK not in [k for k, _ in r['skins']]]
    stick = np.median([r['click'] for r in toms]) if toms else stick
    toms = [r for r in rows if like_tom(r) and KICK not in [k for k, _ in r['skins']]]
    top = loudest([r['tom'] for r in toms])
    alone = defaultdict(list)
    for r in toms:
        if r['tom'] > top-18:
            key = min(TOMS, key=lambda k: abs(np.log2(TOMS[k]/r['hz'])))
            if not r['skins']:
                alone[key].append((r['hz'], r['lean']))
            r['skins'].append((key, r['tom']))
    # Under a kick one is known by its pitch being louder than kicks have it, and from its own side.
    kicks = [r for r in rows if KICK in [k for k, _ in r['skins']]]
    for key, known in alone.items():
        if len(known) < 5 or len(kicks) < 5:
            continue
        hz, lean = np.median(known, axis=0)
        here = (HZ[HZ < 300] > hz*.88) & (HZ[HZ < 300] < hz*1.12)
        both = [db(r['bottom'][here].sum(axis=0)) for r in kicks]
        share = [float(np.logaddexp(*(b*np.log(10)/10))*10/np.log(10)-10*np.log10(2))-r['low'] for b, r in zip(both, kicks)]
        sides = [float(b[0]-b[1]) for b in both]
        plain, middle = np.median(share), np.median(sides)
        for r, more, side in zip(kicks, share, sides):
            if more > plain+4 and abs(lean-middle) > 2 and (side-middle)/(lean-middle) > .5 and r['grows']['click'] > 4:
                r['skins'].append((key, more+r['low']))


def kind(r):
    struck = [k for k, _ in r['skins']]
    return 'snare' if SNARE in struck else 'kick' if struck == [KICK] else 'tom' if struck else None


def own_air(rows):
    """How much top end a drum has by itself against its click, when struck and 50-120 ms later: what its plainest
    strokes have. Only strokes with little sounding before them can tell."""
    out = {}
    for name in ('kick', 'snare', 'tom'):
        found = [(db(r['peak'])-r['click'], db(r['ring'])-r['click']) for r in rows if kind(r) == name and r['peak'] > 30*r['quiet']]
        out[name] = tuple(np.percentile(found, 30, axis=0)) if len(found) >= 6 else (-6., -18.)
    return out


def ring_rate(x):
    """dB per second that this recording's plates fall by, from the undisturbed falls of its top end."""
    top = db(contour(x, AIR).mean(axis=1))
    slow = np.array([np.percentile(top[i:i+200], 25) for i in range(0, len(top)-200, 200)])
    span = 5
    falls = [(slow[i+span]-slow[i])/(span*200*STEP) for i in range(len(slow)-span)
             if slow[i] > np.percentile(slow, 90)-3 and (np.diff(slow[i:i+span+1]) < 1).all()]
    return float(np.clip(-np.median(falls), 12, 60)) if len(falls) >= 3 else 25.


def plates(rows, rate):
    """Hats and cymbals as (time, key, power). One is written where more rings than strokes before it explain."""
    own = own_air(rows)
    out, rung, last = [], 0., 0.
    loud = 10**(loudest([db(r['ring']) for r in rows])/10)
    for r in rows:
        rung *= 10**(-rate*(r['at']-last)/10)
        last = r['at']
        skin = kind(r)
        peak, ring = (10**((share+r['click'])/10) for share in own[skin]) if skin else (0., 0.)
        # A beater or a stick on a skin clicks too. Only what is well above that is a plate.
        if r['peak']-r['quiet'] < (6*peak if skin else 3*r['quiet']) and (not skin or r['ring']-r['quiet'] < 6*ring+.5*r['quiet']):
            continue
        at = r['at'] if skin else r['air_at']
        slope = r['slope']
        if slope is None:
            slope = 200. if r['ring'] < r['peak']/20 else rate
        missing = r['ring']-ring-rung
        if slope > 110:
            if r['peak'] > 6*peak and r['peak'] > 4*r['quiet'] and r['peak'] > loud/300:
                out.append((at, CLOSED, r['peak']-r['quiet']))
        elif missing > max(.5*r['ring'], loud/60):
            if slope > 45:
                out.append((at, OPEN, missing))
            else:
                out.append((at, LEFT_CRASH if r['air_lean'] > 0 else RIGHT_CRASH, missing))
                rung += missing
    return out


def rolls(x, metal, rate, every=.18):
    """Swells, which have no stroke to be found: soft mallets on a cymbal, as loud as what is missing."""
    air = contour(x, AIR)
    both = air.mean(axis=1)
    both = both[:len(both)//10*10].reshape(-1, 10).mean(axis=1)            # 10 ms from here on
    if len(both) < 100:
        return []
    # What sounds between strokes. A tick is gone from it, and a crash makes it jump, which is no swell.
    bed = ndimage.percentile_filter(both, 25, 25)
    level = ndimage.uniform_filter1d(db(bed), 20)
    step = 40
    loud = np.percentile(level, 95)
    rising = np.pad(level[step:]-level[:-step], (step//2, step-step//2)) > 1.5
    rising = ndimage.binary_closing(rising, iterations=15)
    ringing = [(t, p) for t, key, p in metal if key in (LEFT_CRASH, RIGHT_CRASH)]
    out = []
    for (region,) in ndimage.find_objects(ndimage.label(rising)[0]):
        begin, end = region.start, region.stop
        part = level[begin:end]
        if len(part) < 80 or part[-1]-part[0] < 10 or part[-1] < loud-16 or np.ptp(part) > 2.5*(part[-1]-part[0]):
            continue
        if (part[25:]-part[:-25]).max() > .6*(part[-1]-part[0]):
            continue
        mine = []
        for t in np.arange(begin+9, end, every*100)*10*STEP:
            rung = sum(p*10**(-rate*(t-at)/10) for at, p in ringing+mine if at < t)
            k = int(t/STEP/10)
            missing = bed[min(len(bed)-1, k+6)]-rung
            if missing > 10**((loud-40)/10):
                left, right = air[max(0, k-6)*10:(k+6)*10].sum(axis=0)
                mine.append((t, missing))
                out.append((t, LEFT_CRASH if left > right else RIGHT_CRASH, missing))
    return out


def velocity(level, loud, top):
    """The velocity at which a kit plays `level` dB, if `top` plays `loud`: kits play v/127 as v(.35+.65v)."""
    v = top/127
    share = 10**((level-loud)/20)*v*(.35+.65*v)
    return int(np.clip(round(127*(-.35+np.sqrt(.1225+2.6*share))/1.3), 1, 120))


def transcribe(x, swells=True):
    """Notes as (start s, length s, key, velocity), sorted."""
    rows = strokes(x)
    drums(rows)
    rate = ring_rate(x)
    struck = plates(rows, rate)
    metal = struck+(rolls(x, struck, rate) if swells else [])
    loud = loudest([db(p) for _, _, p in struck or metal])
    notes = [(t, key, velocity(db(p), loud, LOUD['plate'])) for t, key, p in metal]
    for name, test in ((KICK, lambda k: k == KICK), (SNARE, lambda k: k == SNARE), ('tom', lambda k: k in TOMS)):
        found = [(r['at'], k, level) for r in rows for k, level in r['skins'] if test(k)]
        top = loudest([level for _, _, level in found])
        notes += [(t, k, velocity(level, top, LOUD[name])) for t, k, level in found]
    return lengthen(notes)


def lengthen(notes):
    """A note ends before its key is struck again."""
    out, following = [], {}
    for t, key, v in sorted(notes, reverse=True):
        room = following.get(key, np.inf)-t
        if room < .02:
            continue
        out.append((t, min(LENGTH, room-.002), key, v))
        following[key] = t
    return out[::-1]


# ---------- putting old notes right

def retime(notes, x, frame=1024, hop=441, rate=22050, snap=.03*60/62):
    """Old notes at the strokes that are heard. Only the starts change, whatever the key.

    Such notes carry the start of an analysis frame, before the one in which the power rose: the stroke is
    somewhere in the two, and half a grid's reach further if the note was snapped. Each takes the stroke that
    is nearest to the middle of the second frame, and no stroke is taken twice. One without takes that middle.
    """
    middle, reach = (hop+frame/2)/rate, frame/2/rate+snap
    heard = attacks(x)/SR
    pairs = []
    for i, note in enumerate(notes):
        lo, hi = np.searchsorted(heard, (note[0]+middle-reach, note[0]+middle+reach))
        pairs += [(abs(heard[j]-note[0]-middle), i, j) for j in range(lo, hi)]
    taken, starts = set(), {}
    for _, i, j in sorted(pairs):
        if i not in starts and j not in taken:
            starts[i] = float(heard[j])
            taken.add(j)
    return [(starts.get(i, note[0]+middle), *note[1:]) for i, note in enumerate(notes)], len(starts)


# ---------- MIDI

def read_midi(path, bpm=62):
    song = mido.MidiFile(path)
    second = bpm/60*song.ticks_per_beat
    tick, held, notes = 0, defaultdict(deque), []
    for m in mido.merge_tracks(song.tracks):
        tick += m.time
        if m.type == 'note_on' and m.velocity:
            held[m.note].append((tick, m.velocity))
        elif m.type in ('note_on', 'note_off') and held[m.note]:
            start, v = held[m.note].popleft()
            notes.append((start/second, (tick-start)/second, m.note, v))
    return sorted(notes)


def write_midi(path, notes, bpm=62):
    if not notes:
        raise ValueError('live drums: no strokes')
    second = bpm/60*TICKS
    events = []
    for start, length, key, v in notes:
        a = max(0, round(start*second))
        events += [(a, int(v), int(key)), (a+max(1, round(length*second)), 0, int(key))]
    song = mido.MidiFile(type=0, ticks_per_beat=TICKS)
    track = song.add_track()
    track.append(mido.MetaMessage('set_tempo', tempo=mido.bpm2tempo(bpm)))
    last = 0
    for tick, v, key in sorted(events):
        track.append(mido.Message('note_on' if v else 'note_off', note=key, channel=9, velocity=v, time=tick-last))
        last = tick
    song.save(path)


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('stem')
    parser.add_argument('midi')
    parser.add_argument('--retime', metavar='OLD.mid')
    parser.add_argument('--no-swells', action='store_true', help='leave out the rolls that stand for cymbal swells')
    parser.add_argument('--bpm', type=float, default=62)
    args = parser.parse_args()
    x = read(args.stem)
    if args.retime:
        old = read_midi(args.retime, args.bpm)
        notes, heard = retime(old, x)
        print(f'{len(notes)} notes, {heard} of them at a stroke that is heard')
    else:
        notes = transcribe(x, not args.no_swells)
        print(f'{len(notes)} notes')
    write_midi(args.midi, notes, args.bpm)


if __name__ == '__main__':
    main()
