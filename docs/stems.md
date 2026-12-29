# Splitting songs into stems (Mac)

Select a song on the timeline, or nothing to choose a file, and choose **File > Split into Stems…**. A right click on an audio clip offers it too. The [README](../README.md#clips-fades-and-takes) says what comes of it.

## Setup

The first time, CrimSound asks before it installs what it needs. **Settings > General > Stems** does the same ahead of time. It downloads about 250 MB: [Demucs](https://github.com/adefossez/demucs) 4.1.0 with PyTorch, its [HTDemucs model](https://huggingface.co/adefossez/HTDemucs), and a Python of its own. All of it goes into `~/Library/Application Support/CrimSound/Stems`, about 800 MB. Delete that folder to remove it. It needs neither Homebrew nor Xcode, and `setup.log` in there says what went wrong if it fails. Demucs is under the MIT license.

## How it works

- `apps/mac/stems/split.py` runs in a process of its own, on the graphics processor if it can and else on the processor. No audio leaves the Mac.
- It gets the whole recording, up to 15 minutes, however the clip is cut. Every clip that plays that recording on the same track gets its stems. A clip with takes of several recordings has to be flattened or consolidated first, and a frozen track has to be unfrozen.
- The stems are as long as the recording to the frame and at the project's rate. **Other** is what is left of the song without the other three, not what the model takes for it, so that the four add up to the song. Whatever the model misses is in there too.
- The effects, automation and sends of the song's track are not copied. Without them, the stems sound like the song before its rack.
- The project keeps the stems in its `audio` folder, as 32-bit WAV: four files as large as the song's.
- While you record, export or drag, finished stems wait. If you open another project before they are done, or take the song off its track, they are left out.

Separation is never perfect: expect some reverb of the voice in **Other**, and now and then a cymbal in the vocals.
