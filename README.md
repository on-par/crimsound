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
| R | Start or finish a take on the armed track (or the selected one) |
| Enter | Go to the start |
| C, K | Loop, metronome |
| E | Open or close the rack |
| N | Switch between piano roll and mixer |
| Q | Musical typing on or off |
| 1, 2, 3, 4 | Pointer, scissors, fade and pencil tool |
| F | Fit all clips into the view |
| Cmd+T, Cmd+D | Split the selected clips at the playhead, duplicate them |
| Cmd+C, Cmd+V | Copy the selected clips, paste them at the playhead |
| Cmd+L | Loop the selected MIDI clip |
| Cmd+A | Select all notes of the clip in the piano roll |
| Backspace | Delete the selected breakpoint or notes, or else the selected clips |
| Cmd+S, Cmd+O | Save, load |

Every strip has an effects rack (its **FX** button): 3-band EQ, compressor, stereo delay and reverb, in that order. Each track has a send per return, tapped before (**PRE**) or after (**POST**) its fader. Dragging a bar sets it.

Below the rack are four plugin slots per strip, processed after it. **+ Plugin** lists the installed Audio Unit and VST3 effects, **Edit** opens the plugin's own window. VST3 bundles are read from `~/Library/Audio/Plug-Ins/VST3` and `/Library/Audio/Plug-Ins/VST3`. Plugins run inside this process, so one that crashes takes the DAW with it; the last `vst3.load` or `plugin.insert` line on stderr names it. Their latency is compensated.

## Clips, fades and takes

With the pointer, drag a clip to move it, or either edge to trim it; nothing in the file is lost. Hold Option to drag a copy. Edges and cuts land on the grid that **Snap** sets, unless Shift is held. Shift-click or a box drawn over empty lane space selects several clips, which then move, copy, duplicate and delete together. The scissors split where you click, the fade tool drags the fade of the nearer edge, and the pencil draws MIDI clips. A split never changes the sound: fades and crossfades run on across the cut.

The two handles at the top of a selected audio clip set its fades, and the bar under the transport has its gain (from silence to +24 dB), fades and their curves (linear or equal power). Two clips that overlap crossfade over the overlap; **Crossfade** gives the selected clip and the one that follows it an overlap of 10, 50 or 200 ms, or none.

Recording over an audio clip adds a take to it, and recording with the loop on adds one per round. **Takes** unfolds them under the **COMP** row, which shows what is heard: swipe over a take to hear it there, click it to switch the stretch between two changes to it, drag a change to move it, and click a take's name to use all of it. Where the comp changes takes it crossfades over 10 ms. **Flatten** replaces the clip by plain clips that sound the same, **Pack** turns the selected overlapping clips of a track into takes of one clip.

**Import...** puts audio files (WAV, AIFF, MP3, M4A, FLAC) on the selected track at the playhead, and files dropped on a lane land where you drop them. They are copied into the project as 48 kHz WAV.

Scroll the timeline with the trackpad or wheel (Shift turns a wheel sideways). Pinch or Cmd+wheel zooms around the pointer.

## Tracks

Double-click a track's name to rename it, and drag its header to another place. The buttons in the header of the selected track move, duplicate and delete it, together with its clips, sends, automation and plugins; each is one undo step. The last track cannot be deleted.

Undo covers clips, notes, the mixer, racks, plugins in their slots, tempo and automation, and a whole drag is one step. It does not cover the transport, the loop, or what is set in a plugin's own window, except parameters that have a lane. It never deletes a WAV file, and loading a project clears it.

## Automation

**Auto** unfolds a track's lanes, and **+ Lane** adds one for the volume, pan, a send, or any setting of the rack, the synth or a hosted plugin. Click in a lane to add a breakpoint, drag it to move it, double-click it to delete it, and drag with Option between two to bend the line. The button beside **Auto** sets what moving a control during playback does:

- **Read**: nothing is written; the control returns to its lane when let go.
- **Touch**: writes while the control is held, then returns to the lane over 120 ms.
- **Latch**: writes from the first touch until playback stops.
- **Write**: overwrites every lane of the track while playing.

Points are in musical time, so they follow the tempo. Aux returns and the master have no lanes.

## MIDI

**+ MIDI Track** adds a track, and **+ Clip** or a double click in its lane adds a clip. A clip also moves to another track of its kind. A looped clip repeats as far as its right edge is dragged. Notes follow the tempo, audio does not.

In the piano roll, **Draw** adds a note where you click and stretches it as you drag, **Select** draws a box. Drag a note to move it, its right end to resize it, double-click to delete it, Shift-click to add it to the selection. Drag in the lane below to set velocities, and in the ruler to move the playhead.

Arm a MIDI track to play it live. Every CoreMIDI source is connected, also ones plugged in later. With musical typing on, `A` to `'` are piano keys and `Z` and `X` change the octave; C, K and E then lose their shortcuts. Recording adds the notes to the clip under the playhead, or makes one.

The rack of a MIDI track has an **Instrument** page: the built-in synth (16 voices, unison, sub-oscillator, resonant low-pass, two envelopes) or any installed Audio Unit instrument. Its sound goes on through the same effects, plugins and sends as an audio track.

Drag the strip above the ruler to set the loop, and the ruler itself to move the playhead. Audio recording follows the loop, MIDI recording ignores it.

- `src/`: `state` (session model), `update` (messages to state and engine calls), `project` (save and load), `audio` (C ABI), `fx` (effect settings and ranges), `params` (every setting by number, for controls and automation), `clip` (audio clips, takes, and the regions the engine plays), `automation` (lanes and recording them), `history` (undo), `dsp` and `dsp_space` (the effects themselves), `plugins` (catalog and inserts), `synth` (the built-in instrument), `midi` (clips and notes), `clip_edit` (editing on the timeline), `midi_edit` (editing notes, MIDI takes, musical typing), `*_view` and `theme` (drawing).
- `ffi/`: `engine.c` (transport), `buses.c` (strips, sends, solo logic, meters), `clips.c` (sources, regions, crossfades, WAV files), `automation.c` (lanes on the audio thread), `output.c` (device or software clock), `input.m` (microphone and takes), `midi.c` (note playback and live MIDI on the audio thread), `midi_input.m` (CoreMIDI and typed keys), `plugins.m` (insert and instrument slots), `plugin_au.m` and `plugin_vst3.m` (the two formats), `vst3_abi.h` and `vst3_host.m` (the VST3 interface and the host's side of it), `plugin_window.m` (editors).

A plugin leaves its slot through one atomic pointer and is destroyed only after the audio thread has finished a block begun without it. A plugin that is missing or refuses its saved state keeps its slot and that state, so saving again loses nothing.

CoreAudio calls C, which mixes and calls Blood functions: `daw_synth_render` per MIDI track and `daw_dsp_strip` per strip, and for automation `daw_auto_at` and `daw_auto_value`. They run on the audio thread, so code they reach must not allocate, lock, use a service or trap. C code there reports problems with `daw_note`, never `daw_log`: the UI thread prints them on its next poll. Clips, notes and automation reach the audio thread as immutable lists behind one atomic pointer each, freed once two blocks have begun without them. To add a return, add a track to `default_auxes` in `src/state.blood` (up to four).
