# Blood DAW

A native macOS multitrack recorder written in Blood 0.0.22, with a small CoreAudio shim in C and Objective-C.

```sh
export PATH="$HOME/.blood/bin:$PATH"
blood check
blood build -o build/blood-daw
./build/blood-daw
```

Run it from the repository root: projects are read from and written to `projects/default/` in the current directory (`project.json`, and WAV takes in `audio/`).

| Key | Does |
|---|---|
| Space | Play or stop |
| Cmd+Z, Shift+Cmd+Z | Undo, redo |
| R | Start or finish a take on every armed track (or the selected one) |
| Enter | Go to the start |
| C, K | Loop, metronome |
| E | Open or close the rack |
| N | Switch between piano roll and mixer |
| Q | Musical typing on or off |
| Cmd+T, Cmd+D | Split the selected clip at the playhead, duplicate it |
| Cmd+L | Loop the selected MIDI clip |
| Cmd+A | Select all notes of the clip in the piano roll |
| Backspace | Delete the selected breakpoint or notes, or else the selected clip |
| Cmd+S, Cmd+O | Save, load |
| Cmd+. | Panic: silence every note and controller |

Every strip has an effects rack (its **FX** button): EQ, compressor, stereo delay and reverb, in that order. Each track has a send per return, tapped before (**PRE**) or after (**POST**) its fader. Dragging a bar or knob sets it; double-clicking the pan knob centres it.

- **EQ**: low shelf, mid bell, high shelf and a high-pass (**HPF**) of 12 or 24 dB per octave. Drag the nodes on the curve for frequency and gain, with Shift or the wheel for Q. Double-click a node to flatten its band, or to switch the high-pass.
- **Delay**: **Link L+R** off gives each side its own time, and the note button beside a time makes it follow the tempo, from 1/32 to 1/2 with dotted and triplet lengths. **Hi Cut** darkens the repeats.
- **Reverb**: Room, Hall or Plate. **Decay** is the time to fall by 60 dB, **Size** the length of the reflections. In projects from before Decay existed, Size and its automation are turned into the decay they stood for.

Below the rack are four plugin slots per strip, processed after it. **+ Plugin** lists the installed Audio Unit and VST3 effects, **Edit** opens the plugin's own window. VST3 bundles are read from `~/Library/Audio/Plug-Ins/VST3` and `/Library/Audio/Plug-Ins/VST3`. Plugins run inside this process, so one that crashes takes the DAW with it; the last `vst3.load` or `plugin.insert` line on stderr names it. Their latency is compensated.

## Clips, fades and takes

Drag a clip to move it, or either edge to trim it; nothing in the file is lost. Dragging keeps to the grid unless Shift is held. The two handles at the top of a selected audio clip set its fades, and the bar under the transport has its gain, fades and their curves (linear or equal power). Two clips that overlap crossfade over the overlap; **Crossfade** gives the selected clip and the one that follows it an overlap of 10, 50 or 200 ms, or none.

Recording over an audio clip adds a take to it, and recording with the loop on adds one per round. **Takes** unfolds them: swipe over a take to hear it there, double-click it to use all of it. Where the comp changes takes it crossfades over 10 ms.

A clip of more than 10 seconds is played from its file, read ahead of the playhead, so its length costs no memory; shorter ones are held in memory. Keep the files where they are while the project is open.

Undo covers clips, notes, the mixer, racks, plugins in their slots, tempo and automation, and a whole drag is one step. It does not cover the transport, the loop, or what is set in a plugin's own window, except parameters that have a lane. It never deletes a WAV file, and loading a project clears it.

## Recording, meters and the output

A session has up to 64 tracks. With **Count-in** on (the timer button beside the metronome), recording starts after one bar of clicks: the playhead waits, the take begins exactly where it stands, and **Stop** during the count records nothing. Recording while already playing punches in at once. Notes played up to 0.1 s before the count ends land on the first beat; anything earlier is left out.

Arm as many audio tracks as you like, and one MIDI track with them: each gets a file and a clip of its own, and one undo takes the whole recording back. In the inspector of an audio track:

- **Input** is the device, one for the whole project. A click takes the next; "System default" follows the system. If the chosen device is not connected, CrimSound says so and waits for it rather than recording from another one.
- **Channel** is the input or, with **Stereo**, the pair this track records. Its meter shows that input while the track is armed.
- **Monitor** plays the input through the track's rack, plugins and fader. **Auto** does so while the track is armed, except during playback without recording. Use headphones: through speakers it can howl. It is off at first. What you hear is late by the blocks and latencies of both devices plus about 2 ms, roughly 30 ms with an output block of 512 samples, so use the direct monitoring of your interface if that is in the way.

A take has no length limit but the disk. It is written as 32-bit float WAV while you play, and the file can be opened at any time: after a crash all but about the last second is in `audio/`, without a clip. When the disk is full, the device is unplugged or the Mac goes to sleep, the take ends there and what was recorded becomes a clip. Quitting during a take saves it with the project, or to `recovered-1.json` beside `project.json` when that holds a project you have not opened.

Takes are placed by the devices' time stamps and reported latencies, so they line up with what you heard; **Record offset** makes up for gear that reports them wrongly. The input can be another device than the output, at any sample rate: it is converted to 48 kHz and follows the drift between the two clocks (within 0.3 ms in a test with clocks 350 ppm apart).

The light at the top of a meter comes on above 0 dBFS and stays on until it is clicked or playback starts. Peaks hold for two seconds.

When the output device goes away, changes its settings or another one becomes the default, CrimSound opens the right one again by itself. Until that works the transport goes on silently. The Mac does not go to sleep on its own during playback, recording or export; if it is put to sleep, playback stops and a take up to that point is kept.

Click the CPU reading to open **Diagnostics**: the longest audio callback, overloads the device reported, places a long file was not read in time, allocations on the audio thread, input blocks that were lost (silence takes their place in the take, so the rest stays in time), lost MIDI events, and the longest gap between two frames of the interface. Overloads, late files, allocations, lost input and lost events should all stay at 0.

## Automation

**Auto** unfolds a track's lanes, and **+ Lane** adds one for the volume, pan, a send, or any setting of the rack, the synth or a hosted plugin. Click in a lane to add a breakpoint, drag it to move it, double-click it to delete it, and drag with Option between two to bend the line. The button beside **Auto** sets what moving a control during playback does:

- **Read**: nothing is written; the control returns to its lane when let go.
- **Touch**: writes while the control is held, then returns to the lane over 120 ms.
- **Latch**: writes from the first touch until playback stops.
- **Write**: overwrites every lane of the track while playing.

Points are in musical time, so they follow the tempo. Aux returns and the master have no lanes.

## Loudness and export

The loudness panel shows momentary, short-term and integrated loudness (ITU-R BS.1770-4) and the highest true peak, which lights above -1 dBTP. **Auto** resets it whenever playback starts.

**Export** writes the mix, stems or both as WAV, FLAC or MP3. **Project** runs from the start to the last clip or breakpoint, whichever is later. The tail **Until silent** ends once every file has stayed below -90 dBFS for 1 s, and for longer than the longest gap between two echoes of the racks' delays or the tail a plugin asks for (10 s of it at most); 30 s is the limit.

Stems are taken before the master, as far as mute and solo let them be heard, so they sum to what goes into it. With a return soloed, its tracks feed it but get no files unless they are soloed too. A track without clips gets none either.

MP3 needs `libmp3lame`, looked for in the app's `Contents/Frameworks`, beside the program, and where Homebrew puts it (`brew install lame`).

## MIDI

**+ MIDI Track** adds a track, and **+ Clip** or a double click in its lane adds a clip. A clip also moves to another track of its kind. A looped clip repeats as far as its right edge is dragged. Notes follow the tempo, audio does not.

In the piano roll, **Draw** adds a note where you click and stretches it as you drag, **Select** draws a box. Drag a note to move it, its right end to resize it, double-click to delete it, Shift-click to add it to the selection. Drag in the lane below to set velocities, and in the ruler to move the playhead.

Arm a MIDI track to play it live. Every CoreMIDI source is connected, also ones plugged in later. With musical typing on, `A` to `'` are piano keys and `Z` and `X` change the octave; C, K and E then lose their shortcuts. Recording adds what you play to the clip under the playhead, or makes one.

**Input** in the inspector chooses what a MIDI track listens to: all sources or one, all channels or one. A click takes the next. It counts for playing live and for recording. Unplugging a keyboard lets go of the keys and pedal it held.

The pedal, wheels, pitch bend and channel pressure are recorded with the notes and drawn as a dotted line in the clip. Starting in the middle of a clip first sets them to what they were there. Stopping lets go of the pedal and centres the bend.

**Record offset** in the inspector shifts new recordings, MIDI and audio, by up to 100 ms, for gear that arrives late. It is one setting for the whole project.

The rack of a MIDI track has an **Instrument** page: the built-in synth, CrimSound Poly16, or any installed Audio Unit instrument. Its sound goes on through the same effects, plugins and sends as an audio track.

CrimSound Poly16 has up to 32 voices (16 unless you change it), two oscillators with unison, a sub-oscillator and noise, a low, band or high-pass filter, two envelopes and an LFO. **Presets** has twelve sounds to start from; **Osc + Filter** and **Env + LFO** have the settings. The LFO runs freely or in time with the song (**Sync**), and **Wheel** is how much of its depth the mod wheel controls: at 100 % it is silent until the wheel is up.

Drag the strip above the ruler to set the loop, and the ruler itself to move the playhead. Recording follows the loop. Each round of a MIDI recording is a take of the whole clip, and the last one plays; **Take 2/3** above the timeline chooses the next. **Loop rec: Merge** adds every round to the clip instead.

- `src/`: `state` (session model), `update` (messages to state and engine calls), `project` (save and load), `audio` (C ABI), `fx` (effect settings and ranges), `params` (every setting by number, for controls and automation), `clip` (audio clips, takes, and the regions the engine plays), `automation` (lanes and recording them), `history` (undo), `dsp` and `dsp_space` (the effects themselves), `plugins` (catalog and inserts), `diag_view` (the diagnostics panel), `synth` and `synth_presets` (the built-in instrument), `record` (inputs, arming and takes), `midi` (clips, notes, controllers and takes), `clip_edit` (editing on the timeline), `midi_edit` (editing notes, MIDI takes, musical typing), `*_view` and `theme` (drawing).
- `ffi/`: `engine.c` (transport), `buses.c` (strips, sends, solo logic, meters), `clips.c` (sources, regions, crossfades, WAV files), `stream.c` (long files, read ahead on a thread of its own), `diag.c` (counters, and the hook that notices allocations on the audio thread), `automation.c` (lanes on the audio thread), `output.c` (device or software clock, and getting the device back), `input.m` (the input device), `record.c` (takes, written on a thread of their own), `monitor.c` (hearing the input), `resample.c` (other sample rates and drifting clocks), `midi.c` (note playback and live MIDI on the audio thread), `midi_input.m` (CoreMIDI and typed keys), `plugins.m` (insert and instrument slots), `plugin_au.m` and `plugin_vst3.m` (the two formats), `vst3_abi.h` and `vst3_host.m` (the VST3 interface and the host's side of it), `plugin_window.m` (editors).

A plugin leaves its slot through one atomic pointer and is destroyed only after the audio thread has finished a block begun without it. A plugin that is missing or refuses its saved state keeps its slot and that state, so saving again loses nothing.

CoreAudio calls C, which mixes and calls Blood functions: `daw_synth_render` per MIDI track and `daw_dsp_strip` per strip, and for automation `daw_auto_at` and `daw_auto_value`. They run on the audio thread, so code they reach must not allocate, lock, use a service or trap. C code there reports problems with `daw_note`, never `daw_log`: the UI thread prints them on its next poll. Clips, notes and automation reach the audio thread as immutable lists behind one atomic pointer each, freed once two blocks have begun without them. To add a return, add a track to `default_auxes` in `src/state.blood` (up to four).
