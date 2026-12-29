# Splitting songs into stems (Mac)

Select a song on the timeline, or nothing to choose a file, and choose **File > Split into Stems…**. A right click on an audio clip offers it too. The [README](../README.md#clips-fades-and-takes) says what comes of it.

## Setup

The first time, CrimSound asks before it installs what it needs. **Settings > General > Stems** does the same ahead of time. It downloads about 700 MB: [Demucs](https://github.com/adefossez/demucs) 4.1.0 with PyTorch, its models [HTDemucs](https://huggingface.co/adefossez/HTDemucs) and [HTDemucs-6s](https://huggingface.co/adefossez/HTDemucs-6s), the [Audio Spectrogram Transformer](https://huggingface.co/MIT/ast-finetuned-audioset-10-10-0.4593), which recognizes instruments, and a Python of its own. All of it goes into `~/Library/Application Support/CrimSound/Stems`, about 1.3 GB. Delete that folder to remove it. It needs neither Homebrew nor Xcode, and `setup.log` in there says what went wrong if it fails. Demucs and its models are under the MIT license, the recognizer under the BSD 3-Clause license.

## How it works

- `apps/mac/stems/split.py` runs in a process of its own, on the graphics processor if it can and else on the processor. No audio leaves the Mac.
- It gets the whole recording, up to 15 minutes, however the clip is cut. Every clip that plays that recording on the same track gets its stems. A clip with takes of several recordings has to be flattened or consolidated first, and a frozen track has to be unfrozen.
- The two Demucs models take the song apart into vocals, drums, bass, guitar, piano and what is left. For the first three it uses the mean of both, which is mostly a little better than either.
- The recognizer hears the last three parts in windows of 10 seconds, every 5 seconds, and knows the 527 classes of AudioSet. `who_plays` in `split.py` makes an instrument of each window. That tells an acoustic guitar from an electric one, and finds a flute in what was taken for a guitar. Where the instrument of a part changes, the part goes on in another stem, at the quietest moment nearby.
- An instrument that Demucs has no part for has to be heard clearly once. A part more than 12 dB below the loudest is taken for a trace of that one, and a stem more than 30 dB below the song is left out.
- The stems are as long as the recording to the frame and at the project's rate. What the models miss goes into **Other**, or without one into the loudest stem, so that they always add up to the song.
- The effects, automation and sends of the song's track are not copied. Without them, the stems sound like the song before its rack.
- The project keeps the stems in its `audio` folder, as 32-bit WAV: for each a file as large as the song's.
- While you record, export or drag, finished stems wait. If you open another project before they are done, or take the song off its track, they are left out.

A song of 3 minutes takes about 45 seconds on an M4. One of 5 minutes needs about 7 GB of memory while it is split, and one of 15 minutes about 10 GB.

## What to expect

Measured on mixes of CrimSound's own tracks, where the true stems are known, as the ratio of signal to distortion:

| | Clear in the mix | Buried in a full band with choir |
|---|---|---|
| Vocals | | 10 dB |
| Drums | 15 dB | 12 dB |
| Bass | 11 dB | 12 dB |
| Electric guitar | 12 dB | not found |
| Acoustic guitar | 4 dB | 0 dB |
| Strings | 6 dB | not found |
| Flute | 6 dB | |
| Piano | | 2 dB |
| Keys | 14 dB | -1 dB |

- Vocals, drums and bass come out well. A guitar or keys do if they are clear in the mix.
- Each part is one instrument at a time. An acoustic and an electric guitar that play together end up on one track, named after the one that is heard more, and so do strings over a synth.
- A soft instrument in a dense mix has a lot of the others in it, or is missed.
- An instrument that comes in may be a few seconds late on its own track. Until then it is on that of the one before.
