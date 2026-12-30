# Working on CrimSound

A macOS multitrack recorder and MIDI sequencer: a Blood UI over a CoreAudio engine in C, and an iPhone app that goes with it. [README.md](README.md) says what the app does. This file says where things are and how several agents can change them at once.

## Before you call it done

```sh
make verify    # check, tests, module uses, saving on the iPhone, build
```

It must pass on your Mac before you open a pull request, and again before you push to one: nothing else runs all of it. Say in the pull request that it did. It needs no window and no audio device. `make test` alone takes seconds once all is built. After a change to C code, `make check-c` finds mistakes in it in seconds: `blood check` does not look at C, and `blood test` compiles a broken file again for every test. GitHub runs only `make verify-portable`, on Linux (`.github/workflows/verify.yml`): the types of all Blood code, the packages' tests, the recorded answers of `make eval-compose` and the module uses. It compiles no C or Objective-C, builds no app and runs no app's tests, so a green check does not replace `make verify`. If a change should change nothing, as when files move, commit it and run this too:

```sh
make compare              # BASE=origin/main unless you name another commit
```

It builds, tests, bundles and starts the app as it was at `BASE` and as it is at `HEAD`, and fails if the files, tests, module uses, machine code, bundle or launch differ. It opens CrimSound's window a few times, with settings of its own. `NO_LAUNCH=1` leaves that out: then nothing checks how the app finds its icon and its project from the folder it starts in.

If a change to the sound code should leave the sound as it was, commit it and run `scripts/same-sound.sh`. It renders every instrument, every effect and a song at `origin/main` and at `HEAD`, in under a minute, and fails if one bit differs. It starts no app.

`make verify` checks and tests the Blood code of the iPhone app, but does not build that app, which needs Xcode with the iOS SDK. After a change to `apps/ios` or to a package, run `make ios` and `make ios-device` too.

[docs/release.md](docs/release.md) has how both apps are signed and released. `make release` uploads to TestFlight unless told not to: run it only when asked for a release.

What is drawn or heard has no tests: say so in the pull request, and say what you tried in the app (`make run`).

## Modules

`apps/` holds the programs, each a Blood package: the Mac app in `apps/mac`, the iPhone app in `apps/ios`, the helper through which AI programs reach the Mac app in `apps/mcp`, a test client for the Mac's remote control in `apps/remote-client`, and what measures composing by words in `apps/compose-eval`. `packages/` holds what they share. An app may use packages, never another app, and a package never uses an app.

A module is a folder. One stream of work should stay inside one or two of them.

| Folder | What is in it | C code that goes with it, in `apps/mac/ffi` |
|---|---|---|
| `packages/dsp` | Effects, which of them a strip has as numbered devices and in which order they run (`chain`), tuning, finding a key, and finding a beat and where sounds begin (`beat`), synth, drum kits, the sounds of the downloaded pack Plus and what stands in for them (`pack`), MIDI effects (`note_fx`), playing a sound of your own or 16 of them on pads (`sampler`) and hearing its key (`sample_root`), the key of a recording (`sound_key`), limiter, loudness, automation curves, the EQ's presets and the kinds of reverb (`fx_presets`), the spectrum for a picture, what a mix sounds like in numbers and words (`analysis`), and every setting by number. Pure: no app, no C, no system | |
| `packages/session` | A project without an app: `Session` with its tracks, clips, notes and automation lanes, how each of them changes, what compressors and gates listen to (`sidechain`), in which order a strip's effects and plugins come (`chain`: ask `Track.devices`, not `Track.chain`), and reading, checking and writing `project.json`. `chord_track` has the key and the chords, `outline` how far a whole song is written, `lyrics` the words of sung clips and their syllables, `sections` the markers and sections, and `bars` the edits of whole bars, which take all of it along. `setlist` has sets: several songs behind each other in one project, how one is added and moved, and what happens between two of them. `notation` has articulations, slurs and dynamics, and `playing` how a track's instrument plays them, with keyswitches and controllers: `Session.played` is what is heard, `notes` what was written. `note_feel` has humanizing, strumming and grooves, `note_fx_write` puts what MIDI effects play into the clips. `markers` has warp markers and clips that follow a tempo changing under them, `frozen` says what a frozen track's file is made from, and `template` has a track, a rack or a whole project without its song, and how it gets into another. `shape` has clips that are warped, transposed, reversed or normalized, which play copies named after what they are made from. `midi_routes` has the tracks that play the notes of others, and what a circle is, `outputs` the strips that go to outputs of the device. `saving` has the rules that keep a save from losing anything, and `brief` has what the person says of the song, and locks on tracks and sections. `guide` has what a guide track says and where, and puts it into the song; `guide_bank` the phrases that are recorded, in `voice/`, and which of them says a section's name. `mixing` changes a strip in the text of a `project.json` and leaves the rest as it is, as `recording` does when it adds a take or a track. No service, no C, no UI | |
| `packages/engine` | The engine without a device: transport, mixing, clips, streaming, recording, MIDI and bouncing. In Blood, what a `Session` is to it: lists of regions, notes and automation, and how it stands with the pack Plus (`plus`). `ffi/internal.h` says at its end what a program has to bring | in `packages/engine/ffi`: `daw_audio.h`, `internal.h`, `engine.c`, `buses.c`, `clips.c`, `stream.c`, `midi.c`, `pool.m`, `automation.c`, `delays.c`, `master.c`, `bounce.m`, `sink.c`, `pack.m`, which downloads the pack Plus, `convert.c`, `tempo.c`, `preview.c`, `diag.c`; takes: `record.c`, with `input.c`, `input.h` and `resample.c` |
| `packages/midi-file` | Standard MIDI files: reading and writing them, which General MIDI sound is which preset, and how a file goes into a `Session` and out of it. Bytes in, values out. No service, no C, no UI | |
| `packages/ableton` | Ableton Live Sets: `xml` walks through one without a tree in memory, `live_set` has what is read of it, whatever version wrote it, and `live_session` makes a `Session` of that. Bytes in, values out. No service, no C, no UI | |
| `packages/notation` | How the notes of a clip are written on staves, a bar at a time: `engrave` has values, rests, voices, ties and beams, `spelling` the accidentals of a key. `ink` turns them into lines, curves, boxes and words, which the score on the screen and `pages` for paper both draw. `sheet` makes sheet music of a `Session`, and `musicxml` writes it for other programs. What the marks at notes sound like is in `packages/session`. No service, no C, no UI | |
| `packages/remote` | What a remote control and the Mac say to each other: commands, state, pairing codes. Text in, values out. No service, no keys, no C, no UI | |
| `packages/remote-link` | The connection of a remote control, for the iPhone app and the test client: finding Macs, the keys, the encrypted link. It knows nothing of what the messages say | its own: `ffi/link.m` |
| `packages/compose` | From words to music: what a model is told, how each provider is asked and answers, the plan that comes back, and putting it into a `Session`. `touch` has how a part is played, `genre` the beats and styles of genres. `follow` writes the parts that follow the chord track, and again when it changes. `outline` and `writing` have whole songs, a step at a time, `song` what is sung and in which sections, `places` what a plan says of sections, and `demo` the demo song. `mix` has mixing without a model: the roles of tracks and what follows from them. No service, no keys, no C, no UI | |
| `packages/mcp` | What an AI program and the Mac app say to each other over the Model Context Protocol: the messages, the list of tools, and what a call asks for. Text in, values out. No service, no C, no UI | |
| `packages/listen` | What a speech recognizer has understood, kept over pauses and restarts. No Blood code: a header for the `speech.m` of both apps, tested by `make test-heard` | its own: `ffi/heard.h` |
| `apps/mac/src/engine` | The C interface (`audio`), and what C calls (`roots`) | `daw_mac.h`, `mac.h`, `output.c` |
| `apps/mac/src/app` | `state` (the session, how it is shown, and what the engine reports), `msg`, `update`, `sync` (session to engine), `tick` (engine to session), `history` (undo, and the list of steps), `before` (the engine plays the mix from before a rough mix), `commands` (menus and keys), `strip_menu` (what a right click on a track or a group offers), `panes`, `main`, diagnostics, `bench` (what `make bench` measures) | `app.m`, `shell.m`, `window.m` |
| `apps/mac/src/ui` | Colours, widgets (`theme`), lists that open from a button (`dropdown`). A new button gets a `tip`, which shows when the pointer rests on it | `tips.m` |
| `apps/mac/src/transport` | The top bar, playing, loop, tempo | |
| `apps/mac/src/arrange` | Timeline, clips, takes, tracks, importing. `group_edit` has groups of tracks: choosing several, dragging, grouping. `chord_lane` has the key and the chord track under the ruler, `main_track` the Main track with the time signatures and what is written while the song plays, and `tempo_lane` the tempo as a line. `edge_scroll` scrolls the timeline and the piano roll while something is held at their edge. `midi_import` has MIDI files and dragging clips out. `warp` finds a clip's tempo and has the copies made that shaped clips play. `marker_edit` has warp markers and quantizing audio. `clip_tools` has the Clip menu, and `silence` Strip Silence. `vocals` has local vocals, what is sung of a clip and where it goes; the app installs what they need with `apps/mac/vocals/setup.sh` | `shape.c`, `bend.c`, `vocals.m`, `vocals_setup.m`, and `local_setup.m`, which installs what vocals and stems need |
| `apps/mac/src/places` | The lane above the ruler: markers, sections, selecting bars, and moving, copying, inserting and deleting them on all tracks. What that does to a session is in `packages/session` | |
| `apps/mac/src/automation` | Lanes, recording them, what settings are called. `lane_send` has lanes that go out as a MIDI controller: choosing where to, and sending what a hand moves. The engine sends those with points | |
| `apps/mac/src/roll` | The piano roll, and the lane under it for velocities and any controller | |
| `apps/mac/src/score` | The score in the piano roll's place, an experiment behind `Settings.notation`: ask `shows_score`. It uses the piano roll's clip, view, selection and drags. `score_keys` has the keys that write notes, `setup_view` how the track plays its marks, and `print` the export as PDF and MusicXML. A canvas holds 256 strokes, and nothing is painted on a view after its first canvas | `score_pdf.m` |
| `apps/mac/src/midi` | Notes, controllers, takes, musical typing. `hardware` has tracks that play MIDI hardware, and `routes` choosing which track hears which. `ports` has the switches of the ports, in the settings, and `midi_ports.m` CrimSound's own ports: In, Out and Bus | `midi_input.m`, `midi_output.m`, `midi_ports.m`, `midi_ports.h` |
| `apps/mac/src/clock` | Following an external MIDI clock, the button `Ext`. `follow.c` hears the clock: its tempo, its start and stop and its place, tested without CoreMIDI. `clock_map` bends the song's time after it, and `clock` has the project's frames counted by it. What goes to the engine as a frame, or comes from it, passes `State.to_engine` or `from_engine` | `follow.c` |
| `apps/mac/src/surface` | Hardware that works the controls: learning, picking up, the mappings in the settings and their page, MMC. `mapping` has what one mapping makes of the numbers: from the hardware to the control (`height`), back (`place`), the ways hardware counts steps, and guessing which it is. `choices` has the settings that are a switch, a kind or a whole number, as a knob or a key goes through them. `draw_mapping` is one mapping's row. `feedback` tells the hardware where the controls stand, and knows what comes back from it. A control on the screen is drawn through `maps` in `surface_view`: a right click on it learns, and the map mode tints it and has a click choose it. Whatever is new and can be mapped is drawn through it too | `surface.c` |
| `apps/mac/src/record` | Inputs, arming, monitoring, takes. `punch` says where a take begins and ends and what is kept of it | `input.m`, `monitor.c`, `mac_input.h`; the recorder is the engine's |
| `apps/mac/src/synth` | The instrument's page in the rack | |
| `apps/mac/src/sampler` | The sampler, a sound of your own on a MIDI track's keys: taking a file or a clip, its points, slices, and its page in the rack. `pads` and `pads_view` have the drum pads, which `Pads` in `packages/session` saves. `SampleSpan` in `packages/dsp` plays it, `Sampler` in `packages/session` is saved, and `State.sampler_under` in `arrange` says what a dropped file is for | |
| `apps/mac/src/chain` | The chain of a strip's effects, CrimSound's own and plugins alike: adding, removing, moving and switching them, their cards in the rack (`chain_view`) and their rows in the mixer and the inspector (`chain_list`). A plugin's slot only says where it lives and what its automation is about; the order is the chain's alone | |
| `apps/mac/src/rack` | The effects' controls and pictures, each a card of the chain. `scope` reads the sound before and after the EQ for the spectrum behind its curve, and `master_units_view` has the bands and the width | |
| `apps/mac/src/mixer` | Mixer, inspector, mastering, the song that the mix is compared with (`reference`), the output device the master plays to (`output`), and the outputs of it that a strip goes to instead of the master (`strip_output`) | |
| `apps/mac/src/plugins` | Audio Units and VST3 in their slots, and the list that every effect is added from. `catalog` has which plugins there are and which may be used, and `plugins_page` lists them in the settings. `presets` has a plugin's presets, its own and the person's. No plugin is loaded into the app before `crimsound-plugin-check` has tried it, a small program of its own in `apps/mac/checker` that `plugin_check.m` starts. **Never have the app start itself**: it did once, without an end. `make test-plugins` has bundles that crash and hang | `plugins.m`, `plugin_*.m`, `vst3_*`. `plugin_note.m` says after a crash which plugin was at work |
| `apps/mac/src/export` | Export and its presets, and listening to the mix (`mix_check`), which renders as an export does, into numbers and no file, and MIDI files (`midi_export`) | |
| `apps/mac/src/freeze` | Freezing tracks and Bounce in Place: rendering a track before its fader, letting go of plugins while its file plays, and asking before a frozen track is changed. `packages/session/frozen.blood` names the files | |
| `apps/mac/src/stems` | Splitting a song into its instruments: asking for it, and putting the stems on tracks. The app installs what it needs with `apps/mac/stems/setup.sh`, and `apps/mac/stems/split.py` does the work and names what it finds: a new name goes into `STEMS` in `stems.blood` too | `stems.m` |
| `apps/mac/src/guide` | The guide track, a voice that counts in and says what section comes: taking its recordings into the project, making the track from the menu, and the list of phrases to put at the playhead. `packages/session/guide.blood` says which phrases and where | `guide.m` |
| `apps/mac/src/browser` | The browser of sounds: `sound_index` has the folders and what is known of their files, `sound_names` the tempo and key in a name, `browser` finds and tries files and puts them to use, and answers `find_sound`. The index is the person's, in `sounds.json` | `sounds.c`, and the engine's `preview.c` |
| `apps/mac/src/templates` | Templates as the person's own files: saving a track, a rack or the project as one, and using them. `packages/session/template.blood` knows what is in them and has the built-in ones | |
| `apps/mac/src/project` | The session to and from a project file, opening, saving, recovery, its sample rate (`rate`), and the start page (`start_view`) | |
| `apps/mac/src/ableton` | Opening an Ableton Live Set as a new project, an experiment behind `Settings.ableton`: finding its audio, copying it, and telling what was left out | |
| `apps/mac/src/perform` | Playing a set of songs, an experiment behind `Settings.multitrack`: the performance view, going to a song or a section, what repeats until somebody lets go, and adding Live Sets one after another (`set_import`). `drive_set` tells the engine its loop and its leaps while the view is open: ask `loop_to_play`, not `Session.loop_on`. Only the commands in `Act.on_stage` work there. What a set is, is in `packages/session/setlist.blood` | |
| `apps/mac/src/packs` | The pack Plus: its part of the settings, and **Get Plus...** at a track that wants a sound of it. `packages/dsp/pack.blood` has what is in it, `scripts/plus.py` builds it. A pack that changes gets a new name, a GitHub release of its own, and its size and hash in `pack.m` | the engine's `pack.m` |
| `apps/mac/src/settings` | What belongs to the user, not to a project, and the settings panel: its pages (`tabs`), what they are made of (`settings_kit`), and those of no other feature | |
| `apps/mac/src/compose` | Compose by words: its bar and page in the settings, the conversation, asking, working with tools (`tools`), whole songs (`whole_song`), the vocal with its editor and the singer (`song`), speech, applying a plan. `mixing` has the rough mix, which listens to itself, and drives the limiter for a master. `keeping` has the conversation beside the project and offers for the brief. `door` is the one way into a session for all that is not the person's own hand | `ask.m`, `speech.m` |
| `apps/mac/src/mcp` | The MCP server: its page in the settings, its connections, and what each tool does. Only `mcp_session` and `mcp_edit` know the session | `gate.m` |
| `apps/mac/src/remote` | Remote control over the network: its page in the settings, pairing, commands and state. Only `remote_session` knows the session | `remote.m` |
| `apps/ios/src/app` | The iPhone app's state, the bar with its pages, and the functions UIKit calls | in `apps/ios/host`: `main.m`, `metal.m`, and the splash, `splash.m` |
| `apps/ios/src/home` | The page it begins with: what there is to do. `plus` has the download of the pack Plus | |
| `apps/ios/src/mixer` | Mixing without a Mac: the strips, one strip with its rack, dragging, undo. `Player.set_mix` makes a change heard, `with_strip` in `packages/session` writes it into the project's text | |
| `apps/ios/src/files` | Its project folder: opening, saving, what to ask first, and which audio is there. It decides, and the C code beside it picks, reads and writes. `make test-ios-files` cuts saving off at every step | in `apps/ios/host`: `files.m`, `project_folder.m` |
| `apps/ios/src/record` | Recording the microphone: the chosen track, the take, and putting it into the project. The recorder is the engine's. A take is a file on the iPhone until `files.m` has brought it into the project's folder. Its tests have a microphone in `no_host.c` | in `apps/ios/host`: `microphone.m` |
| `apps/ios/src/guide` | Its guide track, from the project menu. The recordings come with the app, and go into the project as takes do | in `apps/ios/host`: `files.m` |
| `apps/ios/src/timeline` | Its timeline: tracks, clips, notes, scrolling and zoom | |
| `apps/ios/src/remote` | Its remote control: Macs and pairing, the transport and the mixer. `remote` has the state and no connection, `remote_wire` ties it to `packages/remote-link` | in `apps/ios/host`: `remote.m` |
| `apps/ios/src/compose` | Its page for composing on the Mac by talking or typing: what is missing, the request on its way, and the conversation as the Mac tells it. `compose` has the state and no service, `compose_wire` the speech | in `apps/ios/host`: `speech.m` |
| `apps/ios/src/player` | Playing the project without a Mac: loading its audio, telling the engine what it is, the transport bar, the playhead, and which plugins are missed. `App.show` gives it the project that was opened, and `Player.hear` its audio, file by file as it arrives. Its tests render from the real engine, through `no_host.c` | in `apps/ios/host`: `player.m`, the output on `AVAudioSession` and RemoteIO, and `absent.c`, what the engine asks for and an iPhone lacks. Xcode compiles these and `packages/engine/ffi` |
| `apps/compose-eval` | Measuring composing by words: `cases`, the `checks` that a program can make of an answer, and the table of the `runs`. It starts nothing: `scripts/eval-compose.py` does what it says. The cases are in `evals/compose` | |
| `apps/mcp` | The helper that an AI program starts: MCP on its input and output, and the Mac app's socket behind it. It answers by itself what needs no project | its own: `ffi/pipe.c` |

`*_view.blood` draws. `messages.blood` has a feature's messages. Code on the audio thread has rules of its own: read [docs/realtime.md](docs/realtime.md) before you touch `packages/dsp`, `packages/engine` or `apps/mac/ffi/`. [docs/remote.md](docs/remote.md) has the remote control's messages and what keeps strangers out, [docs/compose.md](docs/compose.md) what composing by words sends, and how to add a provider, and [docs/mcp.md](docs/mcp.md) the tools for AI programs and who gets in.

## Adding to a feature

A message goes into the feature's `messages.blood` and nowhere else:

1. Add it to the enum, such as `RollMsg`.
2. Handle it in `update_roll`. The compiler insists on this one, but not on the next two.
3. If undo should not see it, add it to `RollMsg.aside`. Otherwise name the step in `RollMsg.step_name`.
4. If it comes in streams, as a drag does, say in `RollMsg.gesture` which gesture it is, or every event becomes an undo step.

Views send it as `.Roll(.Zoom { ... })`.

State goes into the feature's own struct, as `Roll` and `Export` do, not as another loose field of `State`. What a project saves of the music goes into `Session` in `packages/session`, which is `State.session`. What the engine knows of a source is in `State.loaded`, by its place in `Session.sources`, and a strip's meter in `State.meters`, by its bus number: whatever adds a source or moves tracks sees to both. A group is a strip in `Session.groups` with a bus of its own, and keeps its place there as long as it lives: ask `has_group`. Its tracks say so themselves, in `Track.group`, and stand side by side: whatever moves or removes tracks calls `tidy_groups`.

A new feature is a new folder with a `messages.blood`, one line per `match` in `apps/mac/src/app/msg.blood` and `apps/mac/src/app/update.blood`, and a row in the table above.

What a user can set about a feature goes on a page of the settings: a tab in `apps/mac/src/settings/tabs.blood`, drawn in the feature's own folder with the parts in `settings_kit.blood`. Write what is said there with `page_text`, which is as high as its lines need. A fixed height cuts text off.

Tests go beside the code as `*_tests.blood`.

## Working at the same time

- Give each stream its own git worktree. `build/` and `projects/` are inside it, and Blood keeps a store for each worktree in `~/.cache/blood`, so builds do not disturb each other. Settings and recovery files in `~/Library/Application Support/CrimSound` are shared, so run one app at a time.
- These files are shared by every feature. Make small additions, do not reorder or reformat, and merge changes to them early:
  - `apps/mac/src/app/state.blood`, `msg.blood`, `update.blood`, `commands.blood`
  - `packages/session/project_file.blood`, the saved format, `session.blood`, what the app holds of it, and `session_file.blood`, which turns one into the other. `apps/mac/src/project/project.blood` adds what only the app has
  - `packages/engine/engine.blood` and `apps/mac/src/engine/audio.blood` with the engine's `daw_audio.h` and `internal.h` and the Mac's `daw_mac.h`. A struct or function in both must change in both
  - `apps/mac/package.blood` and `packages/engine/package.blood`: C files are one to a line, sorted
- A change to one of those that is more than an addition is a stream of its own. Land it first.
- `scripts/module-deps.txt` lists which module uses which, and `make verify` fails on a use that is new. Look for a way without it. If it belongs there, run `scripts/check-modules.sh --write` and commit the file. A package may never use an app, nor an app another app.

## What Blood does that may surprise you

- The Mac app and `packages/` are in the one namespace `daw`, across all folders. There are no imports. A name can be declared once per package, `priv` or not, tests included. The iPhone app has a namespace of its own, `companion`, and writes `daw.read_project`.
- `blood check` refuses a package that uses names its `package.blood` does not depend on, in tests too. `scripts/check-modules.sh` does the same for the modules inside an app.
- Only the `@export`s of the program's own package are linked. That is why `apps/mac/src/engine/roots.blood` exists.
- A `pub` method on another package's type cannot be called with a dot. Write a plain function.
- Blood's UIKit host, `ui.ios.Surface` with `BloodViewController`, follows one finger. `View.on_drag` gets its moves in both directions, `v.scroll` only the vertical ones. `apps/ios/host/main.m` adds the pinch, as an event of its own.
- The repository's root has no package, so there `blood build` needs the entry: `blood build daw.main`. `blood check` and `blood test` cover every app and package.
- Blood's Mac window takes a click with Control for a left one. `daw_app_take_control_clicks` in `apps/mac/ffi/window.m` makes it a right one; in a view, `right_click` opens a list where the pointer is.
- `blood guide list` has the language's documentation, offline. `blood map PATH --sig` prints what a file offers.
