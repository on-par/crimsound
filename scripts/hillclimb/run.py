"""Offline instrument comparison. All time coordinates include the stem's lead-in."""
import argparse
from collections import defaultdict, deque
import json
from pathlib import Path
import struct
import subprocess

import mido
import numpy as np
import pyloudnorm as pyln
from scipy import signal, fft

ROOT = Path('/Volumes/UnrealT7/crimsound-hillclimb')
REF = ROOT.parent / 'crimsound-refs/never-lost-62bpm/MultiTracks'
NAMES = 'Bass|Piano|Drums (Live)|AG|EG 1|Keys 1|Synth Bass|Electric Piano|Organ|Keys 2|EG 2|EG 3|Perc|Loop|Brass|Synth FX|Choir|BGVS|Alto|Tenor|Vox Chop|Vox FX'.split('|')
PRESETS = [19,20,15,16,18,4,1,21,9,26,30,18,12,13,7,10,37,37,11,11,5,24]
TARGETS = {n.lower().replace(' ', '-').replace('(', '').replace(')', ''): (n,p)
           for n,p in zip(NAMES, PRESETS, strict=True)}
SR = 22050
BEAT = 60 / 62
HOP = 441


def read(path, seconds=None):
    limit = ['-t', str(seconds)] if seconds else []
    raw = subprocess.check_output(['ffmpeg','-v','error','-i',str(path),*limit,
                                   '-ac','1','-ar',str(SR),'-f','f32le','-'])
    return np.frombuffer(raw, '<f4')


def spectrum(x, size, hop):
    frames = np.lib.stride_tricks.sliding_window_view(x, size)[::hop]
    window = signal.windows.hann(size).astype('f')
    return np.abs(fft.rfft(frames * window, axis=1)) / size


def phase(click):
    peaks = np.max(abs(click[:len(click)//110*110]).reshape(-1,110), axis=1)
    ticks = signal.find_peaks(peaks, height=peaks.max()*.25, distance=100)[0]
    if len(ticks) < 3:
        raise ValueError('click: insufficient beats')
    return np.angle(np.mean(np.exp(2j*np.pi*ticks*110/SR/BEAT))) / (2*np.pi)


def transcribe(x, drums, bass):
    size = 1024 if drums else 4096
    mag = spectrum(x, size, HOP)
    freq = fft.rfftfreq(size, 1/SR)
    if drums:
        flux = np.maximum(0, np.diff(mag, axis=0)).sum(axis=1)
        for i in signal.find_peaks(flux, distance=4, prominence=flux.max()*.035)[0]:
            row = mag[i+1]
            bands = [np.linalg.norm(row[(freq>=a)&(freq<b)])
                     for a,b in [(30,130),(130,2400),(2400,10000)]]
            yield (i*HOP/SR, .11, [36,38,42][np.argmax(bands)], flux[i]/flux.max())
        return
    active = {}
    floor = mag.max()*.013
    for i in range(len(mag)+1):
        now = (i*HOP + size/2)/SR
        found = {}
        if i < len(mag):
            row = mag[i]
            peaks = signal.find_peaks(row, height=max(floor,row.max()*.22))[0]
            for k in sorted(peaks, key=row.__getitem__, reverse=True):
                if not 30 <= freq[k] <= (250 if bass else 1800):
                    continue
                a,b,c = row[k-1:k+2]
                hz = (k + .5*(a-c)/(a-2*b+c))*SR/size
                pitch = round(69 + 12*np.log2(hz/440))
                if any(pitch-p in (12,19,24,28) for p in found):
                    continue
                found[pitch] = b
                if len(found) == (1 if bass else 5):
                    break
        for p in list(active):
            if p not in found:
                start, peak = active.pop(p)
                if now-start >= .075:
                    yield start, now-start, p, peak
        for p,v in found.items():
            start, peak = active.get(p, (now,0))
            active[p] = start, max(v,peak)


def write_midi(path, notes, offset, drums):
    if not notes:
        raise ValueError('transcribe: no notes')
    scale = np.percentile([n[3] for n in notes], 95)
    song = mido.MidiFile(type=0, ticks_per_beat=960)
    track = song.add_track()
    track.append(mido.MetaMessage('set_tempo',tempo=mido.bpm2tempo(62)))
    events = []
    for start,duration,pitch,peak in notes:
        beat = start/BEAT-offset
        grid = round(beat*4)/4
        tick = max(0,round(960*(offset+(grid if abs(grid-beat)<.03 else beat))))
        velocity = min(120,round(28+74*np.sqrt(peak/scale)))
        events.extend([(tick,velocity,pitch),(tick+round(duration*960/BEAT),0,pitch)])
    last = 0
    for tick,v,p in sorted(events):
        track.append(mido.Message('note_on' if v else 'note_off', note=p,
                                  channel=9 if drums else 0, velocity=v,time=tick-last))
        last = tick
    song.save(path)


def pack_events(folder):
    song = mido.MidiFile(folder/'part.mid')
    tick = 0
    active = defaultdict(deque)
    with (folder/'events.bin').open('wb') as out:
        for msg in song.tracks[0]:
            tick += msg.time
            if msg.type == 'note_on' and msg.velocity:
                active[msg.note].append((tick, msg.velocity))
            elif msg.type in ('note_off','note_on'):
                start,v = active[msg.note].popleft()
                out.write(start.to_bytes(3,'little') + struct.pack('<HBB',tick-start,msg.note,v))


def render(folder, preset, length):
    pack_events(folder)
    code = Path(__file__).with_name('bounce.blood.in').read_text()
    code = code.replace('OUTPUT_DIR',str(folder)).replace('PRESET_INDEX',str(preset))
    code = code.replace('FRAME_COUNT',str(round(length*48000)))
    code = code.replace('CLIP_LENGTH',str(round(length*960/BEAT)+1))
    # EG 3 shares the factory electric guitar. Keep EG 1's mix and tail local.
    overrides = ''
    if folder.name == 'eg-1':
        overrides = ('        s.tracks[0].synth.level_db = -5.5\n'
                     '        s.tracks[0].synth.amp.release_ms = 260.0\n')
    code = code.replace('SYNTH_OVERRIDES', overrides)
    test = Path('apps/ios/src/player/hillclimb_tests.blood')
    with test.open('x') as f:
        f.write(code)
    try:
        (folder/'bounce.wav').unlink(missing_ok=True)
        subprocess.run(['blood','test','--release',str(test),'-k','hillclimb','--timeout','600'],check=True)
        (folder/'bounce.wav').replace(folder/'render.wav')
    finally:
        test.unlink()


def features(x):
    result = {}
    for size in (512,2048,4096):
        mag = spectrum(x,size,2*HOP)
        hz = fft.rfftfreq(size,1/SR)
        edges = 700*(np.geomspace(1,1+SR/1400,66)-1)
        filters = np.array([np.maximum(0,np.minimum((hz-a)/(b-a),(c-hz)/(c-b)))
                            for a,b,c in zip(edges,edges[1:],edges[2:])],dtype='f')
        mel = 10*np.log10(1e-10 + (mag**2) @ filters.T)
        result[f'mel{size}'] = mel
    result['mfcc'] = fft.dct(mel,norm='ortho')[:,1:14]
    result['brightness'] = mag @ hz / (mag.sum(axis=1)+1e-9)
    result['attack'] = np.maximum(0,np.diff(result['mel512'],axis=0)).mean(axis=1)
    result['pitch'] = hz[np.argmax(mag[:,5:350],axis=1)+5]
    meter = pyln.Meter(SR)
    weighted = x.copy()
    for filt in meter._filters.values():
        weighted = filt.apply_filter(weighted)
    blocks = np.lib.stride_tricks.sliding_window_view(weighted,int(.4*SR))[::SR//10]
    result['lufs'] = -.691+10*np.log10(1e-9+np.mean(blocks**2,axis=1))
    return result


def score(x,y):
    a,b = features(x),features(y)
    mask = np.maximum(a['mel4096'].max(axis=1),b['mel4096'].max(axis=1)) > -75
    if not mask.any():
        raise ValueError('score: no active frames')
    def error(key):
        return np.mean(abs(a[key]-b[key]))
    metrics = dict(logmel_db=np.mean([error(f'mel{s}') for s in (512,2048,4096)]),
                   mfcc=error('mfcc'), lufs=error('lufs'), brightness_hz=error('brightness'),
                   attack=error('attack'), pitch_semitones=np.mean(abs(12*np.log2(
                       a['pitch'][mask]/b['pitch'][mask]))))
    metrics['score'] = np.mean([v/s for v,s in zip(metrics.values(),(10,20,10,1000,3,12),strict=True)])
    return {k:round(float(v),6) for k,v in metrics.items()}


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('instrument',choices=TARGETS)
    parser.add_argument('--render',action='store_true')
    parser.add_argument('--score',action='store_true')
    parser.add_argument('--reuse-midi',action='store_true')
    args = parser.parse_args()
    name,preset = TARGETS[args.instrument]
    folder = ROOT/'renders'/args.instrument
    folder.mkdir(parents=True, exist_ok=True)
    x = read(REF/f'{name}.m4a')
    if args.render:
        if not args.reuse_midi:
            drums = name in ('Drums (Live)','Loop','Perc')
            notes = list(transcribe(x, drums, 'Bass' in name))
            write_midi(folder/'part.mid',notes,phase(read(REF/'Click Track.m4a',30)),drums)
        render(folder,preset,len(x)/SR)
    if args.score:
        y = read(folder/'render.wav')
        if abs(len(x)-len(y)) > SR//10:
            raise ValueError('score: duration mismatch')
        scores = score(x,np.pad(y[:len(x)],(0,max(0,len(x)-len(y)))))
        scores['peak'] = float(abs(y).max())
        report = json.dumps(scores,indent=2,allow_nan=False)
        (folder/'score.json').write_text(report+'\n')
        print(report)


if __name__ == '__main__':
    main()
