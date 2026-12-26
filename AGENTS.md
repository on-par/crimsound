# Working on CrimSound

A macOS multitrack recorder and MIDI sequencer: a Blood UI over a CoreAudio engine in C. [README.md](README.md) says what the app does. This file says where things are and how several agents can change them at once.

## Before you call it done

```sh
make verify    # check, tests, module uses, build
```

It must pass. It needs no window and no audio device. `make test` alone takes seconds. What is drawn or heard has no tests: say so in the pull request, and say what you tried in the app (`make run`).

## Modules

A module is a folder. One stream of work should stay inside one or two of them.

| Folder | What is in it | C code that goes with it |
|---|---|---|
| `packages/dsp` | Effects, synth, limiter, loudness, automation curves, and every setting by number. Pure: no app, no C, no system | |
| `src/engine` | The C interface (`audio`), and what C calls (`roots`) | `daw_audio.h`, `internal.h`, `engine.c`, `buses.c`, `output.c`, `delays.c`, `master.c`, `resample.c` |
| `src/app` | `state` (the session), `msg`, `update`, `sync` (session to engine), `tick` (engine to session), `history` (undo), `commands` (menus and keys), `panes`, `main`, diagnostics | `app.m`, `shell.m`, `window.m`, `diag.c` |
| `src/ui` | Colours, widgets (`theme`), lists that open from a button (`dropdown`) | |
| `src/transport` | The top bar, playing, loop, tempo | |
| `src/arrange` | Timeline, clips, takes, tracks, importing | `clips.c`, `stream.c` |
| `src/automation` | Lanes, recording them, what settings are called | `automation.c` |
| `src/roll` | The piano roll | |
| `src/midi` | Notes, controllers, takes, musical typing | `midi.c`, `midi_input.m` |
| `src/record` | Inputs, arming, monitoring, takes | `input.m`, `record.c`, `monitor.c` |
| `src/synth` | The instrument's page in the rack | |
| `src/rack` | The effects' controls and pictures | |
| `src/mixer` | Mixer, inspector, mastering | |
| `src/plugins` | Audio Units and VST3 in their slots | `plugins.m`, `plugin_*.m`, `vst3_*` |
| `src/export` | Export and its presets | `bounce.m`, `sink.c` |
| `src/project` | A project as text, opening, saving, recovery | |
| `src/settings` | What belongs to the user, not to a project | |

`*_view.blood` draws. `messages.blood` has a feature's messages. Code on the audio thread has rules of its own: read [docs/realtime.md](docs/realtime.md) before you touch `packages/dsp` or `ffi/`.

## Adding to a feature

A message goes into the feature's `messages.blood` and nowhere else:

1. Add it to the enum, such as `RollMsg`.
2. Handle it in `update_roll`. The compiler insists on this one, but not on the next two.
3. If undo should not see it, add it to `RollMsg.aside`. Otherwise name the step in `RollMsg.step_name`.
4. If it comes in streams, as a drag does, say in `RollMsg.gesture` which gesture it is, or every event becomes an undo step.

Views send it as `.Roll(.Zoom { ... })`.

State goes into the feature's own struct, as `Roll` and `Export` do, not as another loose field of `State`.

A new feature is a new folder with a `messages.blood`, one line per `match` in `src/app/msg.blood` and `src/app/update.blood`, and a row in the table above.

Tests go beside the code as `*_tests.blood`.

## Working at the same time

- Give each stream its own git worktree. The store (`.blood/`), `build/` and `projects/` are inside it, so builds do not disturb each other. Settings and recovery files in `~/Library/Application Support/CrimSound` are shared, so run one app at a time.
- These files are shared by every feature. Make small additions, do not reorder or reformat, and merge changes to them early:
  - `src/app/state.blood`, `msg.blood`, `update.blood`, `commands.blood`
  - `src/project/project.blood`, the saved format
  - `src/engine/audio.blood` with `ffi/daw_audio.h` and `ffi/internal.h`. A struct or function in both must change in both
  - `package.blood`: C files are one to a line, sorted
- A change to one of those that is more than an addition is a stream of its own. Land it first.
- `scripts/module-deps.txt` lists which module uses which, and `make verify` fails on a use that is new. Look for a way without it. If it belongs there, run `scripts/check-modules.sh --write` and commit the file. A package may never use `src/`.

## What Blood does that may surprise you

- Everything is in the one namespace `daw`, across all folders and the package. There are no imports. A name can be declared once per package, `priv` or not, tests included.
- `blood check` accepts a package that uses names its `package.blood` does not depend on. `scripts/check-modules.sh` is what refuses it.
- Only the root package's `@export`s are linked. That is why `src/engine/roots.blood` exists.
- A `pub` method on another package's type cannot be called with a dot. Write a plain function.
- `blood guide list` has the language's documentation, offline. `blood map PATH --sig` prints what a file offers.
