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
| R | Start or finish a take on the armed track (or the selected one) |
| Enter | Go to the start |
| C, K | Loop, metronome |
| E | Open or close the effects rack |
| Backspace | Remove the selected clip |
| Cmd+S, Cmd+O | Save, load |

Every strip has an effects rack (its **FX** button): 3-band EQ, compressor, stereo delay and reverb, in that order. Each track has a send per return, tapped before (**PRE**) or after (**POST**) its fader. Dragging a bar sets it.

Below the rack are four plugin slots per strip, processed after it. **+ Plugin** lists the installed Audio Unit and VST3 effects, **Edit** opens the plugin's own window. VST3 bundles are read from `~/Library/Audio/Plug-Ins/VST3` and `/Library/Audio/Plug-Ins/VST3`. Plugins run inside this process, so one that crashes takes the DAW with it; the last `vst3.load` or `plugin.insert` line on stderr names it. Their latency is not compensated.

Drag the strip above the ruler to set the loop, and the ruler itself to move the playhead. Recording ignores the loop.

- `src/`: `state` (session model), `update` (messages to state and engine calls), `project` (save and load), `audio` (C ABI), `fx` (effect settings and ranges), `dsp` and `dsp_space` (the effects themselves), `plugins` (catalog and inserts), `*_view` and `theme` (drawing).
- `ffi/`: `engine.c` (transport), `buses.c` (strips, sends, solo logic, meters), `clips.c` (clip store, WAV files), `output.c` (device or software clock), `input.m` (microphone and takes), `plugins.m` (insert slots), `plugin_au.m` and `plugin_vst3.m` (the two formats), `vst3_abi.h` and `vst3_host.m` (the VST3 interface and the host's side of it), `plugin_window.m` (editors).

A plugin leaves its slot through one atomic pointer and is destroyed only after the audio thread has finished a block begun without it. A plugin that is missing or refuses its saved state keeps its slot and that state, so saving again loses nothing.

CoreAudio calls C, which mixes and calls one Blood function per strip, `daw_dsp_strip`. That function runs on the audio thread, so code it reaches must not allocate, lock, use a service or trap. To add a return, add a track to `default_auxes` in `src/state.blood` (up to four).
