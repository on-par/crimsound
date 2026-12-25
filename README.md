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
| Backspace | Remove the selected clip |
| Cmd+S, Cmd+O | Save, load |

Drag the strip above the ruler to set the loop, and the ruler itself to move the playhead. Recording ignores the loop.

- `src/`: `state` (session model), `update` (messages to state and engine calls), `project` (save and load), `audio` (C ABI), `*_view` and `theme` (drawing).
- `ffi/`: `engine.c` (transport, mixer, meters), `clips.c` (clip store, WAV files), `output.c` (device or software clock), `input.m` (microphone and takes).
