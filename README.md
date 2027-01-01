# CrimSound

A native macOS multitrack recorder and MIDI sequencer, written in Blood 0.0.27 with a small CoreAudio shim in C and Objective-C.

```sh
make setup                           # first time on a Mac: checks the build tools, installs Blood if missing, fetches the packages
make check                           # the Blood code only
make test                            # its tests
make verify                          # everything a change has to pass: check, tests, module uses, saving on the iPhone and a build
make verify-portable                 # the part of it that needs no Mac, which GitHub runs on Linux for every pull request
make compare                         # for a change that should change nothing: compares HEAD with origin/main
make build                           # and the C code, into build/crimsound
make run                             # builds and starts it; or make run PROJECT=path/to/project
make bundle                          # builds build/CrimSound.app
make app                             # builds and opens the app
make ios                             # builds the iPhone app for the simulator; needs Xcode
make ios-device                      # checks that it builds for an iPhone, unsigned
make mac-release                     # signs and notarizes the Mac app for others: a .dmg and a .zip
make ios-archive                     # the iPhone app's signed .ipa; make ios-testflight uploads it too
make release                         # both, and uploads to TestFlight: see docs/release.md first
make clean                           # removes build/
```

On a new Mac, run `make setup` first, then `make run` or `make app`. It installs Blood 0.0.27 only if there is no Blood yet, tells you what else is missing and how to get it, and can be run again at any time.

`make` looks for Blood in `~/.blood/bin` first, then on your `PATH`. To do without `make`: `blood build daw.main -o build/crimsound`, then `./build/crimsound path/to/project`.

`apps/mac/scripts/bundle.sh` compiles the program and puts it into an app with its icon, signed ad hoc for this Mac (macOS 15 or later). If Homebrew has LAME (`brew install lame`), it goes into the app with its licences, so that MP3 export no longer needs Homebrew. Homebrew's build of LAME may ask for a newer macOS than the app does.

[docs/release.md](docs/release.md) has how to release both apps with one command, and which certificates that needs.

## The iPhone app

`apps/ios` mixes a project on an iPhone, and controls CrimSound on a Mac, for iOS 17.4 or later. It has five pages:

- **Home** is where it begins: mix on this iPhone, control a Mac, or compose. It also has the download of the [Plus sounds](#plus-sounds). The app starts with a new project, or with the one it had open last. **New Project** begins one at once, with the same tracks as on the Mac, and shows it on **Timeline**. **Open the Demo** opens the example in `apps/ios/example`, which plays the app's own instruments, and **Back to** the project from before. The button with the three dots, also on **Mixer** and **Timeline**, is the project menu: a new project, opening one, the demo, and saving.
- **Mixer** mixes the open project without a Mac: see [Mixing on the iPhone](#mixing-on-the-iphone).
- **Timeline** shows the tracks, clips and notes of the project, and opens, plays and saves it: drag to scroll, pinch to zoom. Changes of tempo and time signature, markers and sections are on its ruler.
- **Remote** controls CrimSound on a Mac in the same network. On the Mac, turn on remote control and choose **Pair a Device**, as under [Remote control](#remote-control). The Mac appears on the iPhone, which may first ask whether it may use the local network. **Enter Code**, once for each Mac. From then on it connects by itself, also after the connection was lost, until **Leave**. **Transport** has play, stop, record, position, loop, tempo, undo and a button to arm each track. **Mixer** has faders, pans, mute, solo and meters.
- **Compose** sends the Mac what you say or type, such as "four bars of mellow chords in D minor", and shows the conversation: see [Compose](#compose). The Mac composes. **Hold to Talk** listens while you hold it. The iPhone turns speech into text itself and sends only that, once you press **Send**. If the connection is lost, the request goes on, and runs once.

**Play** plays the project without a Mac, with the same engine as the Mac app, and goes on in the background and while **Remote** is shown. Tap or drag on the ruler to move the playhead. Audio that is still being downloaded joins in once it is there. Audio Units and VST3 plugins do not run on an iPhone. The app says which ones a project misses, as its mix sounds different then. They keep their place and settings in the project.

**Open** chooses a project's folder in the Files picker: from iCloud Drive, from **On My iPhone**, or from another provider that lets apps open folders. Google Drive is reported not to. The app opens that folder again next time. It downloads the audio that is heard and marks clips whose audio is missing.

What you mix is heard at once, and **Save** writes it. A new project has no folder yet: **Save to iCloud or Files** asks for its name, and then where its folder goes. Choose iCloud Drive there and the Mac has it too. Until then it is only on screen, and is gone when the app is ended. [Recording](#recording-on-the-iphone) asks to save it first. The demo has no folder either, so saving it makes a project of your own of it, where you choose. Everything else in `project.json` stays as it was, byte for byte, and the file before it is kept as `project.json.bak`. If the file was changed elsewhere since, the app asks: **Keep Both** makes a project of its own of your version, **Replace** keeps the other one as `project.json.replaced`. What is not saved yet is kept on the iPhone.

### Mixing on the iPhone

Every track, group and return has a fader, pan, mute, solo and meter, and the master stays below them. Controls move with the finger from where they are, so touching one never makes it jump, and a finger that goes up or down scrolls. A tap on a strip's name, or on **FX**, opens all of it: the instrument's sound, sends, tuning, amp, EQ with its curve and presets, compressor with its gain reduction, echo and reverb, and the limiter on the master. The arrows at the top go to the next strip. A control that automation moves cannot be dragged.

Undo and redo take back up to 100 steps, until another project is opened. The button beside them writes the mix to a WAV file, as the project's export settings say, and offers to share it. Keep a project in iCloud Drive to open it on both. Editing clips and notes, automation and plugins need the Mac.

### Recording on the iPhone

**Record**, the red button beside **Play**, records the microphone onto an audio track, or whatever is plugged into the iPhone: its first input, in mono. **R** beside a track on the **Timeline** page chooses which one; without a choice it is the first audio track that is empty. The **+** in the corner above the tracks adds one. While the metronome beside it is on, a take has a click and begins after a bar of it. **Record** or **Stop** ends the take, and so does a call, or headphones that are unplugged. The rest of the project plays along: wear headphones, or the microphone hears it too. You do not hear yourself through the app. The loop is ignored.

As on the Mac, recording over a clip adds a take to it, and a take is placed where you heard the music when you played, by the latencies that iOS reports. **Undo**, which appears after a take, takes it out again until something else is changed. Its file stays in the project's `audio` folder.

A take is written on the iPhone and then moved into the project's folder. If that cannot be reached, the take stays on the iPhone, the title bar says so, and it is tried again whenever you save or come back to the app. **Save** saves the project as after any other change. If CrimSound is ended during a take, it offers what it had recorded at the next start. The demo has no folder: save it as a project first, or begin one.

`make ios` builds it into `build/ios/Build/Products/Release-iphonesimulator/CrimSound.app`. With a simulator running:

```sh
xcrun simctl install booted build/ios/Build/Products/Release-iphonesimulator/CrimSound.app
xcrun simctl launch booted com.onpar.crimsound.companion
```

In the simulator only, two variables help to compare it with the Mac app: `CRIMSOUND_PROJECT` is a project folder to open instead, and `CRIMSOUND_EXPORT` a WAV file to write its mix to, with the bit depth, tail and level of the project's export settings.

```sh
SIMCTL_CHILD_CRIMSOUND_PROJECT=/path/to/project SIMCTL_CHILD_CRIMSOUND_EXPORT=/path/to/mix.wav \
    xcrun simctl launch booted com.onpar.crimsound.companion
```

On an iPhone:

1. Turn on **Settings > Privacy & Security > Developer Mode** on the iPhone, and connect it to the Mac.
2. Run `make setup` once, then `open apps/ios/CrimSound.xcodeproj`.
3. Under **Signing & Capabilities** of the target **CrimSound**, choose your team, unless you are in ours. If the bundle identifier is taken, change it. Do not commit either change.
4. Choose the iPhone as the destination and press **Run**.
5. With a free Apple account, the iPhone asks you to trust the developer first, under **Settings > General > VPN & Device Management**.

## Projects

A project is a folder with `project.json` and the WAV files it uses in `audio/`. Which one opens at launch:

1. The one given on the command line, or opened with CrimSound in the Finder.
2. Started from the repository, or any other folder with `projects/` in it: `projects/default` there. If it does not exist yet, the first save makes it.
3. Otherwise the last project, if it still exists and **Open the last project** is on in the settings (Cmd+,), or else an empty one.

When nothing was opened, a **start page** offers a new project, a project to open, those that were open lately, and the demo song. It goes away with Escape or with the first thing you do. The transport and the Compose bar work beside it.

**Open the Demo Song**, also in the **File** menu, opens a short piece with drums, bass, keys, a pad and a lead, on the built-in instruments alone. It has sections, a chord track, a group, automation and a tempo that slows down at the end. It opens as a project that has not been saved, so change what you like: opened again, it is as it was.

**A project runs at 44.1, 48, 88.2 or 96 kHz.** It says its rate in the top bar, under the time signature. A click there chooses another one as long as the project has no audio; from the first file or take on it stays. What new projects get is chosen in the settings under **Audio**: 48 kHz unless you change it, which is also what every project from before there was a choice has. Recording, the instruments and effects, plugins, freezing and bouncing run at the project's rate, files that are imported are converted to it, and an export has it unless you choose another. The same settings sound as high and last as long at every rate. They do not sound the same to the last bit, and higher rates take more work and more disk. A singer of [local vocals](docs/vocal-generation.md) is rendered at 48 kHz and converted. The iPhone app plays, records and exports a project at its rate, and makes new ones at 48 kHz.

**File** has New, New from [Template](#templates), Open, Open Recent, Open the Demo Song, Save, Save As, Save Project as Template, Revert to Saved and [Import Ableton Live Set](#ableton-live-sets). New projects go to `~/Music/CrimSound/`, or to `projects/` when run from the repository.

- Saving replaces `project.json` in one step and keeps the one before as `project.json.bak`. If the file there is not the one you opened or saved last, CrimSound asks before it replaces it.
- **Save As** makes a complete new project with copies of all its audio, and goes on there. A project it replaces goes to the Trash.
- A project that is damaged or comes from a newer CrimSound is refused with the reason, and the open one stays.
- The title and the bar beside the logo show the name and whether there are unsaved changes. New, Open and Quit ask about them.
- 20 seconds after a change, unsaved work is written to a recovery file in `~/Library/Application Support/CrimSound/Sessions/`, never into the project. After a crash the next launch offers it.

### Ableton Live sets

This is an experiment and off at first: switch on **Settings > General > Experiments > Ableton Live import**. Then **File > Import Ableton Live Set...** makes a new project of an `.als` file, as does dropping one on the window. It reads sets of Live 8 to 12. The set stays as it is, and the project is not saved until you save it.

- **What comes over:** the tempo with its changes and glides, time signatures, locators as markers, and the loop. Tracks with their names, colours, level, pan, mute, solo, groups and sends. MIDI clips with their notes and loops. Audio clips with their warp markers, loops, gain, transposition and fades.
- **If the arrangement is empty,** the scenes of the Session View are laid out one after the other, each as a section. Otherwise the clips of the Session View stay behind.
- **What does not:** effects, instruments, plugins and automation other than the tempo's. MIDI tracks get one of CrimSound's sounds, chosen by the track's name and its drum rack. A return track with a reverb or a delay gets that of the rack, and one with another effect is muted, as it would only add the dry sound.
- **Audio** is copied into the project. It is looked for where the set says, then in the Live project's folder. Clips whose file is not found stay, but are silent: in Live, **File > Collect All and Save** puts all of it into the project's folder.
- CrimSound has 256 tracks, 16 groups, which cannot be in one another, and 4 returns, and a tempo from 40 to 240 BPM. After the import a message says what was left out or changed.

A set with a lot of audio takes a while, and the window waits for it.

### Playing a set of songs

This is an experiment and off at first: switch on **Settings > General > Experiments > Multitrack playback**. **View > Performance** (Cmd+Shift+P) then opens a view for the stage, and **Add...** takes any number of Ableton Live Sets at once. Each becomes a song behind the last, with its tempo and time signature, in one project that you save as any other. Every song has tracks of its own, and the view shows only those of the song that plays, and tracks without clips, which you may play live. Changes of tempo and time signature within a song come along.

- **Sections** come from a set's locators, each up to the next one. Without locators, long clips named after sections count, such as those of a track that shows the form.
- **Go anywhere:** click a song or a section, or use the arrow keys. While the set plays, a jump waits for the end of the bar, the section or the song, as chosen beside **Jumps happen**. A second click goes there at once, and Escape takes the jump back.
- **Loop** under a section repeats it whenever playback comes there. Any number of sections can have one. **Let Go** plays on at the loop's end, for this time.
- **Edit** changes the order of the songs, their names and lengths, and what happens after each: **Go On**, with bars of click or silence between if you like, **Loop Click**, which repeats a click in the song's tempo until you let go, **Crossfade**, or **Stop**. **Split Here** makes two songs of a Live Set that holds several.
- **Crossfade** starts the next song while the last bars of this one fade out, as many as you choose, also between songs of different tempos. Going to another song early fades as long, and only **Now** cuts. A track with click, metronome, guide, cue or count in its name changes over at once, and so do notes on MIDI tracks. Crossfades are heard in the performance view only: the arrangement and an export have the songs behind each other. Two clips on one track crossfade where they overlap, as in any project.
- The buttons for songs, sections, loops and Let Go can be mapped to MIDI hardware, such as a foot pedal, with **MIDI** in the top bar.

The click between songs is on a track of its own, **Set Click**. Effects of a Live Set and automation other than its tempo and time signatures stay behind. A set has at most 256 tracks: songs that find no room play on the tracks of others, those of the same name first. Playback stops while Live Sets are being added.

## Shortcuts

Every command and its key is listed in **CrimSound > Settings > Shortcuts** (Cmd+,). Click a key and press the new one; if another command has it, you are told and can take it over. The menus show the keys as they are set.

| Key | Does |
|---|---|
| Space, Enter | Play or stop; go to the start |
| R | Start or finish a take on every armed track (or the selected one) |
| C, O, K | Loop, punch, metronome |
| B | Hear the reference song instead of the mix, and back |
| M, S, A | Mute or solo the selected tracks or group, show the automation |
| Shift+B | The mix as it was before the last rough mix, and back |
| I, E, X, P | Show or hide the inspector, FX rack, mixer, piano roll |
| L | Show or hide the [browser](#the-browser) of sounds and presets |
| Cmd+Right, Cmd+Left, Z | Zoom in, zoom out, zoom to fit |
| 1, 2, 3, 4 | Pointer, scissors, fade and pencil tool |
| Cmd+N, Cmd+O, Cmd+S, Shift+Cmd+S | New, Open, Save, Save As |
| Shift+Cmd+I, Cmd+B | Import audio or MIDI, export |
| Cmd+Z, Shift+Cmd+Z | Undo, redo |
| Cmd+X, Cmd+C, Cmd+V, Cmd+D | Cut, copy, paste at the playhead, duplicate |
| Cmd+A | Select all clips, or all notes with the piano roll open |
| Backspace, Delete | Delete the selected breakpoints or notes, or else the selected clips |
| Cmd+T, Cmd+L | Split the selected clips at the playhead; loop the selected MIDI clip |
| Option+R, Shift+M, Option+J | Reverse the selected audio clips; mute the selected clips; make one clip of them |
| Left, Right, Shift+Left, Shift+Right | With the piano roll closed: move the selected clips by the grid, or by a bar |
| Shift+Option+M, Option+Right, Option+Left | Add a marker at the playhead; go to the next marker, or the one before |
| Shift+Cmd+D | Duplicate the selected bars on all tracks |
| Option+W, Option+Up, Option+Down | Warp the selected audio clips to the tempo; transpose them by a semitone |
| Option+M | Show or hide the warp markers of the selected audio clip |
| Option+Cmd+A, Option+Cmd+S | New audio track, new MIDI track |
| Cmd+G, Shift+Cmd+G, Option+Cmd+G | Group the selected tracks, ungroup, fold or unfold the group |
| Cmd+K | Musical typing on or off |
| Cmd+J, V | Type a request; talk while V is held |
| Cmd+. | Panic: silence every note and controller |
| Cmd+, | Settings |

With the piano roll open:

| Key | Does |
|---|---|
| Left, Right | Move the selected notes by the grid, with Shift by a bar |
| Up, Down | Transpose them by a semitone or a note of the scale, with Shift by an octave |
| Cmd+U, Ctrl+M | Quantize; mute or unmute the selected notes |
| Cmd+Up, Cmd+Down, Shift+Z | Taller notes, lower notes, fit the clip |

In a text field the keys edit the text. While a plugin's window is in front it gets the plain keys, and shortcuts with Cmd still reach CrimSound.

## The window

Rest the pointer on a button or a control for half a second to read what it does, and the key that does the same.

The empty parts of the top bar are the window's title bar: drag them to move the window, or double-click them to zoom it, or whatever the Mac's own setting says.

Drag the bars between the inspector, the arrange view, the rack and the bottom panel to resize them; a double click, or **View > Automatic Panel Sizes** for all, goes back to the automatic size. Sizes, open panels, the window's place, shortcuts, export presets, the input device and its names, the output device, and recent projects belong to you, not to a project, and are kept in `~/Library/Application Support/CrimSound/settings.json`.

## The browser

**View > Browser** (L), or its button in the top bar, opens a panel at the left with two pages.

**Files** has the audio and MIDI files of the folders you add, and the project's own recordings. CrimSound looks through the folders in the background, listens to each file, and lists its tempo, key and length. A tempo or key in the name, as in `Loop_120bpm_Am.wav`, counts most, then what the file itself says, then what is heard in it. A click plays a file through the master, and another click stops it. A loop plays at the song's tempo, and while the song plays it begins with the next bar. MIDI files are not played.

**Sounds** has the built-in instruments and drum kits, your [track templates](#templates), and your saved plugin presets. **Effects** has CrimSound's effects and your plugins, to drag onto a track, onto any strip in the mixer or into the chain in the rack, and the presets of the EQ and the amp.

Search by name, or list only loops, single sounds, longer recordings or MIDI files, only what is near the song's tempo (or half or twice of it), only what is in its key or the relative one, or only what has a star. Drag a file to the timeline for a clip, or onto a MIDI track for its sampler. A loop is cut to its beats and follows the song's tempo. Drag a preset onto a track. **+** does the same for the selected track, at the playhead. Used files are copied into the project.

**Settings > Sounds** has the folders and how loud files are tried out. The folders, what was found in them and your stars are yours, not a project's: they are in `sounds.json` in `~/Library/Application Support/CrimSound/`. The files stay where they are. While you record or export, nothing is looked through or played.

## Racks and plugins

Every track, group and return and the master have a chain of effects, CrimSound's own and Audio Unit and VST3 plugins side by side. A new track's is empty. The rack below the timeline shows the chain of the selected strip as a row of cards, and the sound goes through them from left to right.

- **Add**: **+ Add Effect** in the rack, a **+** between two cards, **+ Effect** on a strip in the mixer or the inspector, **Track > Add Effect...** (Cmd+Shift+E), or a right click on a track. The list has CrimSound's effects first and then your plugins, narrowed by its search field; Return takes the first one found. The star beside a plugin puts it among the **Favorites**, and those you chose last follow under **Last Used**. Or open the browser, choose **Effects**, and drag one onto a track, or between two cards.
- **Order**: drag a card by its name, or a row in the mixer or the inspector. In the mixer it can go to another strip, with its settings, and with its automation where that strip has room for it. With the keyboard, Option+Left and Option+Right move a card, Option+Up and Option+Down a row.
- **Switch and remove**: **ON** switches an effect off without taking it out of the chain, and **x** takes it out with its settings and automation, which undo brings back. A right click on a card or a row has all of this, too.
- A long chain scrolls sideways, with the wheel, or **<** and **>** at the rack's left.

A strip can have each of CrimSound's effects once, and up to 16 plugins. An effect that Compose, an AI program or the iPhone switches on is added in its usual place: amp, gate, EQ, de-esser, compressor, multiband, saturation, modulation, delay, reverb, width. The iPhone app plays a chain in its order, but does not change the order. In projects from before chains, the effects that are on, or have settings, are in that order, and the plugins follow them.

Each track and each [group](#groups) has a send per return, tapped before (**PRE**) or after (**POST**) its fader. Dragging a bar or knob sets it; double-clicking the pan knob centres it.

- **Amp**: a guitar amp for audio and MIDI tracks alike. A click on a **Start** (Clean, Edge of Breakup, Crunch, Lead, Bass) gives a whole sound to turn from. **Drive** is a pedal in front of the amp, **Gain** drives its first tubes and **Master** its last. As they rise the sound breaks up more but stays about as loud: **Level** is for that. **Bass**, **Mid** and **Treble** lie before the last tubes and depend on each other, as in a real one. **Spring** is the amp's own reverb. A voice brings its usual cabinet unless you chose another; **Off** is for a cabinet of your own in a plugin after it. The voices are modelled, not captured from amps. Set the track's level so that it peaks around -12 dB: a louder guitar breaks up sooner.
- **EQ**: eight bands: a high-pass (**HPF**) and a low-pass (**LPF**) of 12 or 24 dB per octave, a low and a high shelf, and four bells between them. Drag the nodes on the curve for frequency and gain, with Shift or the wheel for Q. Double-click a node to flatten its band, or to switch the high-pass or low-pass. The bars below the curve belong to the band whose chip is lit; a click on a chip or a node chooses another. **Preset** has a starting point for each kind of instrument, from **Lead Vocal** and **Kick** to **Distorted Guitar**, **Piano** and **Strings**. It sets every band, switches the EQ on and leaves the other effects alone; **Flat** undoes them all. Behind the curve is the sound itself: the grey line is what comes into the EQ, the blue area what goes out, so what lies between them is what the EQ does. Both are raised by 3 dB per octave towards the highs, so that music, which falls by about as much, lies level.
- **Sidechain**: the compressor and the gate can listen to another track or group instead of their own strip, to duck a bass under a kick. Choose it in the list that says **Itself**. **POST** listens after its fader and mute, **PRE** before them, so that a muted track still works as a trigger. **Sidechain HPF** keeps low notes from setting it off, with or without a source. Tracks can be moved and grouped freely; deleting the source ends it. A source that itself needs this strip first cannot be chosen. Plugins do not get a sidechain yet.
- **Gate**: closes when the sound falls below **Threshold**, and turns it down by **Range**, for hum and noise between the notes. **Attack** is how fast it opens, **Hold** how long it stays open after the sound has gone, and **Release** how slowly it closes.
- **De-Esser**: turns down only what lies above **Frequency**, and only while an "s" stands out there: by up to **Amount** once it is above **Threshold**. **Listen** plays just what it takes away.
- **Saturation**: **Tape**, **Tube** or **Clip**, stays about as loud whatever its **Drive**. **Tone** makes what it adds darker or brighter, and **Mix** blends it with the untouched sound.
- **Modulation**: a **Chorus**, **Flanger** or **Phaser**. The note button beside **Rate** makes it follow the tempo.
- Each of these four has a list of presets.
- **Multiband**: a compressor for each of four bands, with a **Threshold**, a **Ratio** and a **Gain** of its own. The three crossovers say where a band ends; with nothing to compress, the bands add up to the level that came in. In the picture the grey line is the bands' gains and the yellow one what is left of them now.
- **Width**: 0 % is mono, 100 % leaves the sides as they are. Everything below **Mono Below** is made mono, so that the bass stays in the middle.
- **Delay**: **Link L+R** off gives each side its own time, and the note button beside a time makes it follow the tempo, from 1/32 to 1/2 with dotted and triplet lengths. **Hi Cut** darkens the repeats.
- **Reverb**: Room, Chamber, Hall, Cathedral, Plate or Spring. Choosing one switches the reverb on and gives it the decay, size, pre-delay and damping that belong to it; **Mix** stays, and a click on the lit one brings them back. **Decay** is the time to fall by 60 dB, **Size** the length of the reflections. In projects from before Decay existed, Size and its automation are turned into the decay they stood for.

A plugin's card has **Open Editor**, which opens its own window, as a click on it in the mixer or the inspector does. VST3 bundles are read from `~/Library/Audio/Plug-Ins/VST3` and `/Library/Audio/Plug-Ins/VST3`. Their latency is compensated. An export waits for plugins that are still loading, and tells them that it runs offline; if one then sounds wrong, switch **Offline plugin mode** off in the export dialog.

The arrow on a plugin in the rack or the inspector, or **Presets** after a right click on it, opens its **presets**: those it comes with, and your own. **Save Preset...** keeps its settings as they are under a name, for every project. Loading one is a step that undo takes back. Your presets are files in `~/Library/Application Support/CrimSound/Plugin Presets`, in a folder for each plugin. A plugin instrument has the same arrow beside **Open Editor** on its page.

Each plugin is first tried in a process of its own, in the background, when CrimSound first sees it or a new version of it: it is loaded, plays for a moment and is let go of. One that crashes there, or does not come to an end within 30 seconds, is switched off and not offered. **Settings > Plugins** lists all of them with maker, kind and state, and has a search field. **Use Anyway** takes one that is switched off all the same, **Hide** leaves one out of the lists while projects that use it still do, and **Scan Again** looks for new ones and tries those again that did not pass. What came of it is kept in `~/Library/Application Support/CrimSound/plugins.json`; delete the file to have all of them tried again.

A plugin that passed still runs inside CrimSound, so one that crashes later takes the app with it. CrimSound then notes which one was at work, being loaded or running. At the next launch that plugin is switched off, and **Recover** opens the session without it. It keeps its place in the chain, its name and its settings, and says **switched off**, as it says **not installed** of one that is missing. Both come back by themselves, once you switch it on in the settings or install it and scan again.

## Clips, fades and takes

With the pointer, drag a clip to move it, or either edge to trim it; nothing in the file is lost. Hold Option to drag a copy. Edges and cuts land on the grid that **Snap** sets, unless Shift is held. Shift-click or a box drawn over empty lane space selects several clips, which then move, copy, duplicate and delete together. Hold Command to slip instead: the clip's edges stay, and the sound inside moves. The scissors split where you click, the fade tool drags the fade of the nearer edge, and the pencil draws MIDI clips. The waveform of a stereo clip shows the left channel above the right one. A split never changes the sound: fades and crossfades run on across the cut.

The two handles at the top of a selected audio clip set its fades, and the bar under the transport has its gain (from silence to +24 dB), fades and their curves (linear or equal power). Two clips that overlap crossfade over the overlap; **Crossfade** gives the selected clip and the one that follows it an overlap of 10, 50 or 200 ms, or none.

A click on the clip's name in that bar, or a right click on the clip, opens the **Clip** menu:

- **Rename Clip**, also by a double click on an audio clip. **Mute Clip** silences only that clip. **Color** gives it one of its own.
- **Reverse Clip** plays it backwards, between the same edges. **Normalize** brings its highest peak to 0, -1 or -3 dBFS, or its loudness to -14, -16 or -23 LUFS, and its gain back to 0 dB. Each plays a file beside the recording, as **Warp** does, and the recording is never changed. Reversed twice, it plays the recording itself again.
- **Strip Silence...** cuts out what stays below a threshold for longer than a time. The bar sets both, and the timeline shades what would go. The cuts fade over 5 and 20 ms.
- **Consolidate Clips** makes one new file and clip of the selected clips of a track, with their gains, fades and crossfades. Muted ones stay as they are.
- **Split into Stems...** takes a song apart: see below.
- **Flatten Takes** and **Pack into Takes**: see below.

Recording over an audio clip adds a take to it, and recording with the loop on adds one per round. **Takes** unfolds them under the **COMP** row, which shows what is heard: swipe over a take to hear it there, click it to switch the stretch between two changes to it, drag a change to move it, and click a take's name to use all of it. Where the comp changes takes it crossfades over 10 ms. **Flatten** replaces the clip by plain clips that sound the same, **Pack** turns the selected overlapping clips of a track into takes of one clip.

**Warp** makes an audio clip follow the tempo of the song: play the song faster or slower, and the clip lasts as long as it should, at the same pitch, with its beats on the song's. Choose **Follow the tempo** in the **Warp** menu of the bar under the transport, or press Option+W. CrimSound listens for the tempo of an imported file, and moves the clip by at most half a beat so that its first beat falls on one of the song's; a recording made here is taken to be in the song's tempo. If the guess is wrong, the same menu halves or doubles it, changes it by 1 or 0.1 BPM, or takes it from the number of bars the clip is long. Vocals that were sung here are warped from the start. All other clips stay as they are when the tempo changes.

**Warp markers** fix playing that drifts. Choose **Show markers** in the Warp menu, or press Option+M: thin lines show where sounds begin in the selected clip. Double-click one to pin it, and drag its marker to where it should be; it keeps to the grid unless Shift is held. The sound between two markers is stretched to fit, and beside the outer ones the clip keeps its tempo, so a single marker moves the whole clip. Another double click removes a marker. **Quantize to 1/4**, **1/8** or **1/16** pins every beat it hears to the nearest grid line, as far as **Quantize strength** says and with the piano roll's swing; Cmd+U does the same on the timeline's grid. **Keep tones smooth** suits voices, guitars and chords, and **Keep beats sharp** suits drums: it leaves the beginning of every sound as it was played. Clips with markers have one take: flatten the takes of others first.

**Pitch** beside it transposes the clip by up to 24 semitones either way, and its length stays; Option+Up and Option+Down go by one. Both work on all selected audio clips. The sound is worked out in the background each time you let go, and the clip is silent for that moment. The result is a file beside the recording, which itself is never changed; those no longer used stay in the project's `audio` folder. A clip also follows a tempo that changes or glides in its middle, unless it has several takes: then only its two ends are exact until you flatten them. Takes recorded over a warped or transposed clip become clips of their own.

**Import...** puts audio files (WAV, AIFF, MP3, M4A, FLAC) on the selected track at the playhead, and files dropped on a lane land where you drop them. They are copied into the project as WAV at its sample rate.

**File > Split into Stems...** breaks a song, such as an MP3, into the instruments it hears, each on a track of its own: **Vocals**, **Drums**, **Bass**, **Acoustic Guitar**, **Electric Guitar**, **Piano**, **Keys** (synths, organs and electric pianos), **Strings**, **Woodwinds**, **Brass** and a few rarer ones. An instrument that it does not find gets no track. With an audio clip selected it splits that one; with none it asks for a file and puts it on a new track at the playhead first. The tracks go right below the song, as loud and in the same place, with the same cuts, fades and warping, and the song's own clips are muted. Together the stems are the song again: what it cannot name is in **Other**, or with the loudest stem if there is little of it. Instruments of one kind that play at once, such as two guitars, stay together. One undo takes them away. It happens on this Mac, in the background, and the message at the bottom says how far it is; choose the command again to stop it. The first time, CrimSound asks to install what it needs. [docs/stems.md](docs/stems.md) has more.

**Import...** and dropping also take standard MIDI files (`.mid`), of type 0 and 1. Each track of the file becomes a MIDI track with a clip of its own, named as in the file, with its notes, pedal, wheels, bend and pressure; a file of type 0 gets a track per channel. CrimSound asks first whether to take the file's tempos and time signatures or keep the song's, and whether its tracks should sound like the file's: the nearest built-in sound for each General MIDI program, and a drum kit for channel 10. A file that is damaged is refused with the reason.

**File > Export MIDI...** writes the selected clips, the selected tracks or the whole song as a `.mid` file of type 1, with the song's tempo changes. Loops are written out, and muted notes are left out. To give one clip to another program, drag it off CrimSound's window and drop it in the Finder or on that program.

Scroll the timeline with the trackpad or wheel (Shift turns a wheel sideways). Pinch or Cmd+wheel zooms around the pointer. Hold what you drag near the left or right edge, or beyond it, and the view scrolls along, faster the further out; the piano roll does the same.

## Tracks

Double-click a track's name to rename it, and drag its header to another place. The buttons in the header of the selected track move, duplicate and delete it, together with its clips, sends, automation and plugins; each is one undo step. The last track cannot be deleted.

Click a header to select its track. Cmd-click adds or takes away one, Shift-click selects all up to there. Mute, solo, dragging and grouping then act on all of them.

Right-click, two-finger click or Control-click a header or a strip in the mixer for a menu of what applies to that track or [group](#groups): rename, duplicate, move, mute, solo, arm, its colour and group, input, monitoring, automation and takes, or for a group ungroup, colour and fold. The click selects the track, so the inspector and the rack show the rest of its settings. On one of several selected tracks, the menu has what acts on all of them.

The number in a track's header is on the track's colour. Click it, or the colour beside the name of a track or group in the inspector, to choose another one. With several tracks selected they all get it. The colour stays with the track wherever it moves, is saved with the project, and shows on the iPhone too.

### Freezing and bouncing

**Track > Freeze Track** renders a track with its instrument and effects into a file in the project's folder, and plays that instead. Its plugins are let go of, which frees the processor and memory they took. Volume, pan, mute, sends and their automation work as before. A frozen track has a snowflake in its header: click it, or choose the command again, to unfreeze, and its clips, plugins and settings are as they were. Changing any of them on a frozen track asks to unfreeze it first. After a tempo change, and if a file is missing, it is made again as soon as the song stops. A sidechain in a frozen track stays as it was when it was frozen. The iPhone plays the file, so it also has what plugins do.

**Track > Bounce in Place...** (Opt+B) makes a new audio track of the selected clips, or of the whole track if none is selected, with or without rack and plugins. The new track gets the volume, pan and sends of the old one, whose clips are muted, removed or kept, as you choose. Echoes and reverb ring out in both.

Both show how far they are, with a button to cancel. Nothing can play or be changed meanwhile.

### Templates

**Track > Save Track as Template...** keeps a track with its instrument, rack, plugins and their settings, sends, automation, colour and input, without its clips. With a group selected it keeps the group and all its tracks. **New Track from Template** lists them and adds one behind the other tracks. Its sends go to the returns of the same names, and a return the song lacks is added. **Save Strip Settings...** keeps the rack and the plugins alone, and **Load Strip Settings** puts them on the strip whose rack is shown, a return or the master too, in the place of what it had. The right-click menu of a track or group has saving and loading as well. Each use is one undo step.

**File > Save Project as Template...** keeps all tracks, groups and returns, the tempo, the time signature, the sample rate and the export settings, without clips, chords, markers, sections, automation and later changes of tempo or signature. **File > New from Template** begins a project with one. Singer and Guitar, Band, Beat and Podcast are built in; a template of your own with one of these names takes its place.

Templates are yours, not a project's: plain files in the format of `project.json`, in `~/Library/Application Support/CrimSound/Templates/`. **New from Template > Show Templates Folder** opens it, to rename, delete or copy them. A plugin that is not installed keeps its slot, which says so, and a template from a newer CrimSound is refused.

In [Compose](#compose), "set up a band" or "use the Lead Vocal template" adds what the template of that name has, without a model. In a project where nothing has been done yet, a project template replaces the empty tracks and sets the tempo.

### Groups

**Track > Group Tracks** (Cmd+G) puts the selected tracks, audio and MIDI alike, into a group with a strip of its own: fader, pan, mute, solo, meter, rack, plugins, sends and automation. Compress the group and you compress the sum of its tracks, while each keeps its own notes, clips and effects.

- The arrow in the group's row folds its tracks away, in the timeline and in the mixer. That changes only what you see.
- Click the group's row or its strip to see it in the inspector and the rack. Double-click its name to rename it, drag its row to move all of it.
- To add a track, drag it between the group's tracks, or choose the group in the track's inspector under **Group**. To take it out, drag it away or choose **None**.
- **Output** in a track's inspector says where it goes: through the group, straight to the **Master**, or to [outputs of your interface](#outputs-of-their-own). A track that goes to the master stays in the group's place on screen, but the group's fader, effects and mute do not touch it.
- A track's own sends to the returns work either way, and leave before the group's fader and effects. Muting the group silences the tracks that go through it, their sends too.
- Solo on a track lets it be heard through its group. Solo on a group plays all its tracks, also those that go straight to the master.
- **Ungroup** (Shift+Cmd+G) keeps the tracks and sends them to the master again. The group's own settings go with it.

There can be 16 groups, and none inside another.

A clip of more than 10 seconds is played from its file, read ahead of the playhead, so its length costs no memory; shorter ones are held in memory. Keep the files where they are while the project is open.

Undo covers clips, notes, the mixer, racks, plugins in their slots and what is set in their windows, tempo and automation, and a whole drag is one step. The undo and redo buttons say what they would do, up to 500 steps back. **Edit > Undo History...**, or a right click on either button, lists the steps by name with the present one ticked: a click goes back or forward to any of them. It does not cover the transport or the loop. It never deletes a WAV file, and loading a project clears it.

## Recording, meters and the output

A session has up to 256 tracks. With **Count-in** on (the timer button beside the metronome), recording starts after one bar of clicks: the playhead waits, the take begins exactly where it stands, and **Stop** during the count records nothing. Recording while already playing punches in at once. Notes played up to 0.1 s before the count ends land on the first beat; anything earlier is left out.

Arm as many audio tracks as you like, and one MIDI track with them: each gets a file and a clip of its own, and one undo takes the whole recording back. In the inspector of an audio track:

- **Input** lists the inputs of the device (1, 2) and its stereo pairs (1/2): choose what this track records. Its meter shows that input while the track is armed.
- **Monitor** plays the input through the track's rack, plugins and fader. **Auto** does so while the track is armed, except during playback without recording. Use headphones: through speakers it can howl. It is off at first. What you hear is late by the blocks and latencies of both devices plus about 2 ms, roughly 30 ms with an output block of 512 samples, so use the direct monitoring of your interface if that is in the way.

The input device is chosen in **CrimSound > Settings > Audio** (Cmd+,), once for all projects; "System default" follows the system. If the chosen device is not connected, CrimSound says so and waits for it rather than recording from another one. Below it are its inputs and stereo pairs. Give them names, like "Vocals", and switch off those that the tracks' lists should leave out, one by one or all of **Mono** or **Stereo**; a track that already records one goes on doing so. This is kept per device. A project from before the device was a setting still brings its own, unless you have chosen one.

A take has no length limit but the disk. It is written as 32-bit float WAV while you play, and the file can be opened at any time: after a crash all but about the last second is in `audio/`, without a clip. For a project that was never saved, the recovered session has such takes on a track of their own. When the disk is full, the device is unplugged or the Mac goes to sleep, the take ends there and what was recorded becomes a clip. Quitting during a take ends and keeps it, and then asks whether to save.

Takes are placed by the devices' time stamps and reported latencies, so they line up with what you heard; **Record offset** makes up for gear that reports them wrongly. The input can be another device than the output, at any sample rate: it is converted to the project's and follows the drift between the two clocks (within 0.3 ms in a test with clocks 350 ppm apart).

The light at the top of a meter comes on above 0 dBFS and stays on until it is clicked or playback starts. Peaks hold for two seconds.

The master plays to the device chosen under **Output** in its mixer strip, in the inspector with the master selected, or in **CrimSound > Settings > Audio**, once for all projects. A device with more than two outputs is listed once for every pair, such as 3/4. "System default" follows the system. If the chosen device is not connected, CrimSound says so and plays through the system's default until it is back. The output cannot be changed during a recording.

### Outputs of their own

A track, a group or a return can go to any output of that device instead of the master: choose it under **Output** in the inspector, in its strip in the mixer, or with a right click. The list has the device's stereo pairs, such as **Outputs 3/4**, and its single channels, such as **Output 3**, which get left and right as one mono signal. With several tracks selected, all of them go there. This is for a mixing desk behind a Dante or USB interface, for a headphone mix, or for a click that the hall must not hear.

- What goes there has its own effects, fader, pan, mute and sends, but not its group's or the master's, and waits for those, so that everything stays in time.
- It is not in the exported mix, and the export says so. With **Stems** it gets a file of its own.
- The project keeps the numbers of the outputs, whatever the device. If the one in use has fewer, the strip is silent there and its **Output** amber. The iPhone app plays all of it through the group or the master.

**Settings > Audio > Buffer size** says how many samples the output device takes at a time, from 32 to 2048 as far as it can, and how much later you hear what you play. A small buffer answers sooner, a large one leaves more time for plugins: if it crackles, choose a larger one. **The device's own** leaves it as it is.

**Cores for the mix** below it says how many of the Mac's cores work out the tracks beside each other. **Automatic** takes the fast ones, and small songs stay on one. An export then takes all cores, and it is the same to the last bit however many there are.

When the output device goes away, changes its settings or another one becomes the default, CrimSound opens the right one again by itself. Until that works the transport goes on silently. The Mac does not go to sleep on its own during playback, recording or export; if it is put to sleep, playback stops and a take up to that point is kept.

Click the CPU reading to open **Diagnostics**: the longest audio callback, overloads the device reported, places a long file was not read in time, allocations on the audio thread, input blocks that were lost (silence takes their place in the take, so the rest stays in time), lost MIDI events, the longest gap between two frames of the interface, and how busy each thread that works on the mix is now. Overloads, late files, allocations, lost input and lost events should all stay at 0.

Drag along the strip above the ruler to set the loop, and the ruler itself to move the playhead. Drag an edge of the loop to move only that edge, or its middle to move all of it. Double-click the left edge to take it back to the start of a section, or to the first bar without one before it, and the right edge to take it on to the next section, or after the last one to the end of the song. With Shift held, a drag draws a new loop, also over the old one. Recording follows the loop. Each round of a MIDI recording is a take of the whole clip, and the last one plays; **Take 2/3** above the timeline chooses the next. **Loop rec: Merge** adds every round to the clip instead.

**Punch** (O) keeps only part of a take: the bars marked in red on the strip under the loop, which is dragged the same way. Start as early as you like; what you play there becomes a clip of just those bars, or a take of the clip that was there, crossfaded at both ends. The recorded file has all you played, so a clip's left edge, or the change between two takes, can be dragged out over what came before. MIDI is cut the same way: punched over a clip it becomes a take with the other bars as they were, and a note you hold into the punch sounds from there.

A right click on the red strip, or the Transport menu, sets **pre-roll** and **post-roll**: playback begins up to four bars before the punch, or without one before the playhead, and goes on after the punch before it stops by itself. A punch inside the loop is recorded on every round, until you stop. One that reaches out of it is recorded straight through. The old clip is heard until the new take replaces it.

## Automation

**Mix Check** at the right of the mixer listens to the loop, or without one to the song from its beginning, 128 bars at most, and lists what stands out: clipping, what is lost in mono, tracks that are loud in the same range at the same time, and a song that is equally loud all the way through. A click on a line shows its strip. It renders the bars as an export does, so it takes a few seconds, does not work while the project plays, and nothing else can be done until it is over or cancelled.

**Track > Rough Mix**, also in the panel of Mix Check, sets a balance to work on: levels, places, EQ and reverb by what each track is, at about -18 LUFS with room above it. It finds out from names, instruments and notes, listens to the result and corrects it, and lists what it did to each track. Faders you have moved since the last one stay as they are. **Shift+B** plays the mix from before it and back, equally loud, until the next change. At the bar, "mix this", "master this to -14", which also drives the limiter until the song is that loud, "the bass is too loud", "more reverb on the vocal" and "pan the guitars apart" work without a model too. How it decides is in [docs/compose.md](docs/compose.md#mixing).

**Auto** unfolds a track's lanes, and **+ Lane** adds one for the volume, pan, a send, or any setting of the rack, the synth or a hosted plugin. A right click on a control, such as the pan knob in a track's header, and **Show Automation Lane** gets to its lane in one step. A group's lanes lie below its row. The aux returns and the master have an **Auto** button in the mixer and the inspector, and their lanes, for the master also the limiter's drive and ceiling, lie below the tracks.

- Click in a lane to add a breakpoint, double-click one to delete it. Drag it to move it, on the grid unless Shift is held.
- Drag over an empty part to select several breakpoints, or Shift-click them, then drag, delete or, with Option, copy them together.
- Drag a line up or down to bend it, Option-click it to make it straight.

The button beside **Auto** sets what a control does during playback:

- **Read**: follows its lane, and writes nothing.
- **Touch**: writes while the control is held, then returns to the lane over 200 ms.
- **Latch**: writes from the first touch until playback stops.
- **Write**: overwrites every lane of the strip while playing.
- **Off**: the lanes are kept but not followed, and the controls are free.

**CC Out** in a lane's head, or **Send the Lane as MIDI...** in a right click on its control, sends the lane out as a controller too: choose the output, the channel and the number. It goes to hardware and other programs in time with the song, with 0 for the bottom of the lane and 127 for the top, whatever it moves in CrimSound meanwhile. While you hold the control, and in a lane without points, what you do with it is sent. Starting, or going elsewhere in the song, sends where the line is there. The project names the output, and nothing is sent while that is not connected or has its **Track** switched off, with the strip on **Off**, or during an export.

A pass changes only the stretch it recorded. Saving does not end it, undo does, and turns Write into Read. Points are in musical time, so they follow the tempo.

## Loudness and export

The loudness panel shows momentary, short-term and integrated loudness (ITU-R BS.1770-4) and the highest true peak, which lights above -1 dBTP. **Auto** resets it whenever playback starts. The bar **C** is the correlation of the two sides: +1 is mono, 0 very wide, and below 0 the mix loses sound on a mono speaker.

**Ref**, beside **Mix Check**, compares the mix with a finished song. Choose one from the list beside it: it is copied into the project, plays along with the timeline and is brought to the loudness of the mix, as far as its peaks allow. **B** goes from one to the other. The same list says where in the song the timeline begins. The reference goes straight to the output, past the master's rack and limiter, and is never in an export.

**Export** writes the mix, stems or both as WAV, FLAC or MP3. **Project** runs from the start to the last clip or breakpoint, whichever is later, **Loop** over the loop, and **Selected clips** from the first of them to the end of the last, with everything that sounds there. The tail **Until silent** ends once every file has stayed below -90 dBFS for 1 s, and for longer than the longest gap between two echoes of the racks' delays or the tail a plugin asks for (10 s of it at most); 30 s is the limit.

**Normalize > Loudness** brings the mix to -14, -16 or -23 LUFS or a value of your own. The export is measured first. If its peaks would go above the **Highest peak**, a limiter holds them, driven until the loudness is right. It needs the full mix; stems all get one plain gain, and less of it where one would go over that peak.

**Sample rate** writes the files at 44.1, 48, 88.2 or 96 kHz (MP3: 44.1 or 48). It is the project's own unless you choose another one. Then the mix is converted as it is written, before the dither. The loudness and peaks shown are those before that, and peaks can come out a trace higher.

**Dither** adds the noise that keeps quiet sounds clean when they are rounded to 16 or 24 bits. **Shaped** moves that noise to where the ear hears less of it: only for the last step, not for a file that will be worked on.

Stems are taken before the master, as far as mute and solo let them be heard, so they sum to what goes into it. With a return soloed, its tracks feed it but get no files unless they are soloed too. A track without clips gets none either.

**Save As Preset...** keeps the settings under a name, for every project. The folder and the file's name are not part of it.

MP3 needs `libmp3lame`, looked for in the app's `Contents/Frameworks`, beside the program, and where Homebrew puts it (`brew install lame`).

## MIDI

**+ MIDI** adds a track, and **+ MIDI Clip** or a double click in its lane adds a clip. A clip also moves to another track of its kind. A looped clip repeats as far as its right edge is dragged. Notes follow the tempo, audio does not.

In the piano roll, **Draw** adds a note of the last used length where you click and stretches it as you drag, **Select** draws a box, with Shift adding to the selection. Drag a note to move it, with Option to copy it, either end to resize it, and double-click to delete it. All selected notes follow. Drag in the ruler to move the playhead.

- **Grid** goes from 1/1 to 1/64, with triplets and dotted values, or follows the zoom. Shift moves and draws without it.
- **Quantize** moves the starts of the selected notes, or of all if none is selected, to the grid. The Grid panel has its strength and swing; 100% swing is a triplet's feel.
- **Scale Lock** keeps drawn and moved notes to a scale and darkens the rows outside it. With **Key of the song** in its list it takes the song's key, and goes with it. The grid, quantizing and the scale are saved with the project.
- **Feel** changes the selected notes, or all if none is selected. **Humanize** moves them a little off the grid and varies how hard they are struck, another way at each click. **Legato** makes each note last until the next one. **Strum** plays the notes of a chord one after the other, the low or the high ones first. **Groove** lays a swing of an MPC, a laid back or a pushed feel over them, as strongly as **Amount** says. **Take from here** keeps the timing and velocities of a clip as a groove, and **Taken** lays it on another, until the app is closed.
- **Fit to chords** moves the selected notes, or all if none is selected, to the nearest note of the [chord track](#key-and-chords), and between the beats also to one of the key.
- The lane below shows velocities, the pedal, mod wheel, pitch bend or pressure, or with **CC** any controller from 0 to 119: its list begins with those the clip has. They are recorded and played like the others, to an instrument, a plugin, hardware and the other tracks. Drag across velocities to draw a ramp; drag one of several selected notes to change them together, or with Option to draw a ramp over the selected ones alone. In the other lanes click or drag to add points on the grid, drag a point to move it, double-click it to delete it, and drag with Option to rub points out.
- Scroll with the wheel or two fingers, zoom in time with Command and in pitch with Option held. **View** has the same as buttons, and **Fit clip**.
- **Follow** pages along with the playhead. It rests while you drag, and once you scroll away from the playhead until you click it or start playback again.

### Notation

This is an experiment and off at first: switch on **Settings > General > Experiments > Notation**. Then the piano roll has a **Score** button, which shows the clip on staves in place of its rows. The ruler, the playhead, the zoom, the velocities below, selecting, the arrow keys and undo are the same, and both show the same notes.

- With **Draw**, choose a value, **Dot** or **3** for a triplet, and click on a line or a space. Notes are in the song's key: the line of F is F sharp in D major. The arrow keys go on from there by semitones. Notes snap to eighths, or with Shift to sixteenths. Drag a head to move it, with Option to copy it, and double-click it to delete it. With **Select**, a value is given to the selected notes.
- **Stacc**, **Ten**, **Accent** and **Marc** mark the selected notes, and **Slur** plays them legato, each a little into the next. The same button takes the mark off again.
- **ppp** to **fff** are written at the first selected note, or at the playhead if none is selected, and count until the next. **Cresc** and **Dim** write a hairpin from the first selected note to the last. The same button, or a double click on a dynamic, takes it away.
- All of it is heard at once, also while the song plays, and in exports and MIDI files. The notes keep the length and velocity they have: a dynamic makes a note of velocity 100 as loud as it says, and one struck harder or softer keeps the difference. What is written is saved with the project and is played even with the experiment off.
- **Pizz** and **Trem** are short plucked notes and fast repeated ones. An instrument that has these sounds plays its own.

**Writing with the keys**: press **Write**. An amber line shows where the next note goes. While it is on, these keys write, and the commands that have them otherwise wait. **Escape** ends it.

| Key | What it does |
|---|---|
| **A** to **G** | A note, the one nearest to the last. With Shift it goes over the last one, for a chord |
| **3** to **8** | The value: thirty-second, sixteenth, eighth, quarter, half, whole |
| **.** and **;** | Dotted, triplet |
| **,** | A rest: moves on by the value |
| **]** **[** **-** | Staccato, accent, tenuto on the last note |
| Up and Down | The last note by a semitone, with Shift by an octave |
| Delete | Takes the last note away and goes back to it |

A note takes the place of what is on its staff there. What is on the other staff stays.

**How a track plays it**: press **Playback**. It is set for each track and saved with the project.

- **Dynamics** are played as velocities, or by a controller: Expression (11), the mod wheel (1) or Breath (2), whichever your instrument listens to. Then a hairpin swells under a held note. **Automatic** uses velocities, and Expression in clips where the dynamics change under a long note.
- **Ordinary, Legato, Staccato, Tenuto, Accent, Marcato, Pizzicato** and **Tremolo** can each be chosen by a key of the instrument, a keyswitch, or by a controller and its value. Look up in the instrument's manual which. CrimSound presses that key just before the note. A click on the key's name goes up an octave, and **-** and **+** go by one. C4 is middle C here, but some libraries call it C3 or C5.
- **Staves**: piano, treble, alto or bass. **Printed for** is for transposing instruments, such as B flat for a trumpet. The score in the app shows what sounds.

**Print** above the score, or **File > Export Score...**, writes the score, each track's part, or MusicXML for Dorico, Sibelius, Finale and MuseScore, into the exports folder. The PDFs have the tempos, sections and markers of the song. A part counts its empty bars, and parts are always transposed. Drum kits are left out, and MusicXML cannot be read back in.

What you played is not changed to be read: only the picture is put on a grid, of sixteenths, triplets or thirty-seconds, beat by beat. A staff shows two voices. There are no grace notes, trills, repeats or lyrics under the staves.

### Key and chords

A song has a key and a chord track, the row under the timeline's ruler. The button at its left chooses the key, or finds it from the notes. Click in the row to type a chord, such as `Dm9`, `F/A` or `G7sus4`, or bars of them, such as `Am | F G`, and press Enter. A double click on a chord types it anew. Drag one to move it, with Option to copy it; Delete takes the selected one away. `NC` is silence until the next chord.

Parts that [Compose](#compose) writes can follow the chords. Change one, and their notes under it are worked out again, in those bars and no others. Notes that you have moved, drawn or deleted stay as you left them, and the piano roll marks with an amber edge those of such a part that are not in the chord. Where you take the chords away, the notes stay. One undo takes back the chord and the notes together.

Arm a MIDI track to play it live. Every CoreMIDI source is connected, also ones plugged in later, and [other programs](#midi-ports) can play it too. With musical typing on, `A` to `'` are piano keys and `Z` and `X` change the octave. Of the shortcuts, only those on these letters are off then; space, R, C, M and the rest go on working. Recording adds what you play to the clip under the playhead, or makes one.

**Input** in the inspector chooses what a MIDI track listens to: all sources that are on for tracks or one of them, all channels or one. It counts for playing live and for recording. Unplugging a keyboard lets go of the keys and pedal it held. With **No input** a track plays its clips only.

**Learn MIDI** has a knob, fader or button of your hardware work one of CrimSound's. Right-click a fader, a pan, a send, a knob of the rack or of an instrument, the value of an automation lane, a mute, solo or record button, the switch of an effect, the name of a strip in the mixer to select it, the tempo, or a button of the top bar, choose **Learn MIDI**, and move something on the hardware. **Learn for the Selected Track** has it work that setting of whichever track is selected, so eight knobs are enough for all of them. From then on that control is no longer played or recorded as MIDI. Learn it for several controls, and it works them all.

**MIDI** in the top bar, or **Transport > MIDI Mapping** (Cmd+Shift+M), is for learning many of them. All that hardware can work is then tinted violet and shows what works it, such as `CC 7` or `Key C3`. A click on a control chooses it instead of working it, and what you move on the hardware next works it; go on with the next control. Delete removes what works the chosen one. At the left are all mappings, with the settings below for the chosen one. **Learn for the Selected Track** there counts for all that you learn from then on. The song can play meanwhile. Escape, the button or **Done** leaves.

What has a few choices, such as a filter's kind, the unison voices or the limiter's lookahead, goes through them with a knob. A key takes the next one each time. No mapping adds an effect to a strip that lacks it. A plugin's settings are learned at their automation lanes.

A knob does not make anything jump: it takes a control over where it meets or passes it, and until then the bar at the bottom says which way to turn. After the mouse, undo or automation has moved the control, the knob has to find it again. What it moves is written as automation in Touch, Latch and Write, as with the mouse, and is a step of undo. **Settings > MIDI** lists all mappings, to change or remove. They are yours, not a project's: each belongs to a device by its name, waits while that is unplugged, and names a track by its place. Play, stop, record and rewind keys that send MMC work without being learned.

**Settings > MIDI** also says what each mapping does with the hardware:

- **Min** and **Max** are the part of the control's way that a knob goes over. With Min above Max, or a click on **Invert**, up is down. The tempo starts with 60 to 187 BPM, a beat for each step of a knob.
- A key or a pad on a fader or a knob goes to Max and back to Min. **Toggle** does that by turns, **While Held** for as long as it is down. Buttons for mute, solo, record, the loop, the metronome and the like have the same choice.
- **How it counts** is for knobs that turn without end and send steps instead of places. Turn one slowly both ways when you learn it, at least four steps each, and CrimSound finds out: two's complement, signed bit or offset 64. Until then it moves nothing. If up is down, the hardware has the signed bit the other way round: choose **Steps, signed bit 2**. What does not clearly count in steps is taken for an ordinary knob.
- A controller from 0 to 31 whose lower bits follow each time on the one 32 above it, as MIDI has it for 14 bits, is learned as one control. Hardware that sends the lower bits first or only now and then is not recognized.

**The hardware can be told where the controls stand**, for motor faders, rings of lights and lit buttons: switch on **Remote** for it among the outputs of [Settings > MIDI](#midi-ports). Then whatever moves a mapped control, the mouse, automation, undo or another project, is sent to the hardware as the message that the knob itself sends, with its Min and Max. A knob without end is told its place, from 0 to 127. A knob that you turn is left alone until it has rested for 0.4 s. All of it is sent when the hardware is connected and when a project opens. If several controls are learned from one knob, it is told of the first.

**A knob that stands elsewhere** is one choice for all knobs that send places: **Pick Up**, as above, **Jump**, where the control goes at once to where the knob is, or **Scale**, where it moves along from where it is, by as much of the rest of its way as the knob does.

The pedal, wheels, pitch bend and channel pressure are recorded with the notes and drawn as a dotted line in the clip. Starting in the middle of a clip first sets them to what they were there. Stopping lets go of the pedal and centres the bend.

**Record offset** in the inspector shifts new recordings, MIDI and audio, by up to 100 ms, for gear that arrives late. It is one setting for the whole project.

**Plays** in the inspector sends a MIDI track to hardware or another program instead of an instrument of CrimSound's: any CoreMIDI destination, on one channel. Notes, pedal, wheels and MIDI effects go out in time with what you hear, played live or from clips, and stopping, muting, looping, **Panic** or another choice ends every note that is down. In the rack, **Late by** is how long after a note the hardware is heard, up to 200 ms: everything else then waits as long. CrimSound does not hear the hardware, so it is in no export and cannot be frozen; record it on an audio track. A project names the destination, and the track is silent while that is not connected.

**A MIDI track can play the notes of another one.** **Input** also lists the other MIDI tracks. A track that hears one of them plays what that one plays, from its clips and live, after its MIDI effects and before its instrument, and its own clips besides: two sounds for one part, say, or a chord track with an arpeggio on a second instrument. Nothing is played live on it meanwhile but what that track gets. **Plays** lists them too. There the notes go to the instrument of the other track, and the one they come from has no sound of its own: several parts on one instrument.

- Both are heard in time to the sample, also over several tracks one after the other. Tracks cannot hear each other in a circle: the lists have such a track greyed out.
- Muting the track that is heard ends its notes on the others. Soloing one that plays another's instrument lets that instrument be heard.
- An armed track records what it hears, as notes of its own. Choose another input before you play that back, or each note sounds twice.
- Moving or renaming tracks changes nothing. Deleting one that is heard or played on ends that, and undo brings it back.
- Exports have it all. Freezing a track takes in the notes it hears. A track that others hear cannot be frozen, and one that hears others cannot be bounced in place: CrimSound says why. A MIDI file has the notes a track hears on its part too, without what MIDI effects make of them, as with a track's own.

### MIDI ports

CrimSound makes three ports of its own, which are there for as long as it runs:

- **CrimSound In**: other programs send to it, and it is an input like a keyboard.
- **CrimSound Out**: an output that other programs listen to. What a track plays on it arrives there when it is heard.
- **CrimSound Bus**: whatever goes in comes out. A track can play it for another to hear or record, and its controllers can be learned by CrimSound's own knobs. A track that plays it does not hear it, nor does one whose notes go to such a track, or a note would go round without an end.

If a second CrimSound runs, only the first has them.

**Settings > MIDI** lists all ports with their switches, by name. An input has **Track**, for MIDI tracks to hear it, **Remote**, for its controls to be learned and to work CrimSound's, and **Sync**, for CrimSound to [follow its clock](#following-another-clock). With **Remote** off, all that it sends is played, also what was mapped before. An output has **Track**, for MIDI tracks to play it and lanes of automation to be [sent](#automation) to it, **Sync** and **Remote**. **Sync** is off at first and gives it the MIDI clock, with start, stop and the place in the song, for sequencers and drum machines to follow the tempo, its changes and the loop. The clock runs while the song plays. An output's **Remote** tells a controller where the controls stand that it works. It goes by the name: the output has to be called the same as the input the controls were learned from, and what CrimSound In works is told to CrimSound Out. It is off at first, because what has knobs is often a synth too, and would be turned by CrimSound without being asked. The bus has no such switch, since all that is said to it comes back. This **Remote** has nothing to do with the [iPhone app](#the-iphone-app), which has a page of its own.

MIDI over the network, with other Macs, iPads and programs, is set up in macOS's Audio MIDI Setup, which a button there opens: macOS lets no other program do it. In its MIDI Studio, choose **Configure Network Driver** and switch a session on. It is then a port in both lists.

#### Following another clock

Switch **Sync** on for an input, and the top bar has a button **Ext**. While it is pressed, CrimSound starts, stops and goes to a place in the song as the device or program at that input says, and plays at the tempo of its clock. A clock that comes unevenly is evened out. The first beat after a start is late by as long as your output takes, some hundredths of a second, and the song has caught up within the next few beats. After a jump in the clock's tempo that takes about two seconds. **Delay**, beside the switch, has the song later than that clock, or earlier, by up to 250 ms. **Ext** is green while the clock ticks and amber while CrimSound waits for it. *Follow External Clock* can also be given a key or be learned by a button.

- **The project stays as it is.** Following writes no tempo into it and is no step of undo. Tempo changes in the song are not played: the clock has them. Let go of **Ext**, and the song has its own tempo again.
- **Recordings are not stretched.** They begin in their place and keep their speed, and one that gets out of time with the clock is put right as it plays, which can be heard. Set the project's tempo near the clock's if the song has recordings.
- **The loop** goes round here while the clock goes straight on, and stays on its beats.
- **Recording** has no count-in. **Record** waits for the clock to start, or joins it at once if it plays. The take ends when the clock stops, jumps or starts anew. It begins where the clock does, not at a punch, and does not go round in the loop.
- **By hand**: stop the song, and it rests until the clock starts the next time, or until you press play, which joins the clock where it is. Go elsewhere while it plays, and it goes there in step, by whole beats. Play does not start a clock that rests.
- **A clock that stops coming** stops the song after half a second, and the bar at the bottom says so.

One clock is followed at a time: the first that ticks, until another starts a song while it rests. CrimSound does not follow its own. While **Ext** is pressed, an output gets no clock if the input of the same name has **Sync** on, **CrimSound Bus** too, and other outputs do. While it is not, an input is not listened to if its output gets the clock. A device that sends CrimSound's clock back under another name is not noticed: do not switch **Sync** on for that input.

Exporting, freezing and listening to the mix let go of **Ext**, as they render at the project's tempo. MIDI Time Code and Ableton Link are not supported.

The rack of a MIDI track has an **Instrument** page: the built-in synth, CrimSound Poly16, or, with **Plugin...**, any installed Audio Unit or VST3 instrument. Its sound goes on through the same effects, plugins and sends as an audio track.

**MIDI Effects** on the same page change notes on their way to the instrument, a plugin's too, played live and from clips alike. The notes in the clips stay as they are. They work in this order:

- **Chord** adds up to four notes to each, and **Scale** moves notes to the nearest of the song's key.
- **Arpeggio** plays what is held one note at a time: up, down, up and down, at random, or as it was played, from 1/1 to 1/32, over up to four octaves. **Gate** is how much of a step a note lasts. **Hold** goes on without the keys, until you press others or the song stops.
- **Repeat** strikes all that is held at every step. It waits while the arpeggiator is on.
- **Velocity** brings velocities nearer to **Centre** or further from it, at -100 % all are the same, and **Random** scatters them.

The bars can be automated. **Apply** writes what is heard into the track's clips, loops written out, and switches the effects off. What **Hold** plays where the track has no clip is not written. It takes the settings as they stand: automation of the effects is not written.

CrimSound Poly16 has up to 32 voices (16 unless you change it), two oscillators with unison, a sub-oscillator and noise, a low, band or high-pass filter, two envelopes and an LFO. **Presets** has 27 pitched sounds to start from, in families: **Guitars**, **Bass**, **Pianos & Keys**, **Orchestral** and **Synths**, and four kits under **Drums**. Seven more are in the pack [Plus](#plus-sounds). **Osc + Filter** and **Env + LFO** have the settings. The LFO runs freely or in time with the song (**Sync**), and **Wheel** is how much of its depth the mod wheel controls: at 100 % it is silent until the wheel is up.

Click a family to see its sounds: that changes nothing you hear until you choose one. The green line marks the family of the sound that plays, and a track opens on it. **Acoustic Guitar**, **Electric Guitar**, **Wide Electric Guitar**, **Bass Guitar**, **Grand Piano**, **Tine Keys** and **Bowed Strings** play recordings across the keyboard. **Lap Steel** slides into the note using the clean electric samples. Bend up or down two semitones and raise the mod wheel for more vibrato. **Grand Piano** is in stereo, with five recorded strengths that turn from soft and round to hard and bright, and rings on under the sustain pedal as long as the strings do. **Electric Guitar** is the pickup's own dry signal, soft to hard: put an amp or other effects behind it. Try the sustain pedal with **Felt Piano**, or **Air Keys** for tines layered with a sine an octave up. **Slow Bloom**, **Pulse Lead** and **Octave Bass** use the synth alone.

The recordings replace oscillator 1. Choosing a waveform there switches it back to synthesis. Choose the preset again to restore the recording. The Mac and iPhone include the same recordings, with no downloads or project media needed. The piano is [Salamander Grand Piano V3](packages/engine/ffi/SalamanderGrandPiano.txt) by Alexander Holm ([CC BY 3.0](https://creativecommons.org/licenses/by/3.0/), changed), the electric guitar [FreePats' Electric Guitar FSBS](packages/engine/ffi/FreePatsGuitar.txt) (CC0), and the rest is from [FluidR3](packages/engine/ffi/FluidR3.txt) (MIT). [The bank builder](scripts/instruments.py) says where to get them, what it does to them and what the bank holds. Both apps carry the three notices.

**Maple Kit**, **Studio Kit**, **Analog Kit** and **Hard Kit** turn the instrument into a drum kit with the keys of General MIDI: 36 is the kick, 38 the snare, 42 and 46 the hi-hat. The piano roll writes the drums' names on its keys. The sounds are computed, not samples.

For an acoustic sound, try **Maple Kit**. In Compose, say “Set up a maple drum kit” for an empty MIDI track or “Four bars of a maple drum groove” for a beat. Use 37 for a cross-stick, 40 for a rimshot and 44 for a foot closure. Try 51 and 59 for rides, 53 for the bell, 49 and 57 for crashes, 52 for china and 55 for splash. Cymbals ring across repeated strokes. Play softly for ghost notes and harder for more stick attack. The rack's **Drums** page has a level, from -24 to 6 dB, and a tuning, of up to an octave down or up, for each of the 16 drums. Of a kit only its whole level can be automated.

### Plus sounds

Plus is a pack of recorded instruments, which you download once, 133 MB, in **Settings > Sounds** on the Mac and on **Home** on the iPhone. Without it both apps have all the sounds above, and nothing is downloaded that you did not ask for. Its instruments are among the presets:

| Preset | Family | What it is |
|---|---|---|
| **Live Kit** | Drums | An acoustic kit as its microphones heard it, struck at five strengths with three takes each |
| **Jazz Bass** | Bass | A bass guitar played with the fingers |
| **Steel String Guitar** | Guitars | An acoustic guitar, played soft to hard |
| **Hollowbody Guitar** | Guitars | An electric guitar, with up to four takes of a note. It is dry: put an amp or other effects behind it |
| **Seventies Tines** | Pianos & Keys | A stage piano in stereo, with five strengths |
| **String Sections** | Orchestral | Cellos, violas and violins, each where they sound best |
| **Choir Pad** | Synths | Soft voices, as long as the key is held |

A note struck again takes the next of its takes, so a roll does not sound like a machine. **Live Kit** has the keys of the other kits and its own **Drums** page. The few drums it lacks, such as claps, the cross-stick and the shaker, come from the **Maple Kit**.

You can choose these presets before the download. Until then a similar sound plays, the instrument's page has **Get Plus...**, and a project with such sounds says so when it opens. **Remove** frees the space. The recordings are [free to use](packages/engine/ffi/PlusSounds.txt), also in music that you sell: most are CC0, and the tines are jRhodes3d by Jeff Learman ([CC BY 4.0](https://creativecommons.org/licenses/by/4.0/), changed). [scripts/plus.py](scripts/plus.py) builds the pack.

### Sampler and pads

**Sampler** plays a sound of your own on the keys. Press it on the **Instrument** page and choose a file, or drop an audio file on a MIDI track or on its rack: the file is copied into the project's `audio` folder. A clip goes in when you drag it onto a MIDI track, where it also stays in its own place, or with **Play in a Sampler** in its right-click menu, which makes a track for it. CrimSound listens for the note the sound was recorded at and puts it on that key; **Root** and **Fine** change it. On the **Sample** page, drag the green lines to where the sound starts and ends. **Loop** goes round between the amber lines while the key is held, without a click. **One-Shot** plays to the end however short the key is held, and **Reverse** plays backwards. The synth's filter, envelopes and LFO come after it, under **Osc + Filter** and **Env + LFO**.

**Slice** cuts the sound where notes begin in it, or at every beat, eighth or sixteenth, into up to 64 slices with a key each from C2 (36) up. **To Clip** adds a clip at the playhead that plays them in their old order, to rearrange in the piano roll. A sampler takes files of up to a minute, and holds them in memory. For a part of a longer recording, use **Consolidate Clips** on the clip first. If the file of a sampler is missing, the project opens all the same and says so. The iPhone plays samplers too, but does not edit them.

**Pads**, beside it, has 16 pads with a sound each, on the keys from C2 (36) up. Drop files on the track or its rack, and they fill the pads from the lit one on; **Load...** and **Play in a Sampler** on a clip fill the lit one. Click a pad to hear it. Each has its own **Level**, **Pan**, **Tune** and **Send**, which goes to the one return you choose for all pads. Pads in the same **Choke** group cut each other off, as a closed hat does an open one. A pad plays to its end however short its note is, ten seconds at most, and stops with the song. The piano roll writes the pads' names on its keys. A pad whose file is missing is amber and silent. What pads send is lost while the track is frozen, since its file has only the track itself. The iPhone plays pads too, but does not edit them.

## The Main track

**Main**, above all tracks, automates what belongs to the whole song. Its row has the time signatures: click a bar to choose the one that counts from there on, and drag a change by its name to another bar. A click on a change opens the same list, with **Remove Change**. **Auto** (T) unfolds the lane of the [tempo](#tempo-changes) under it.

The button beside **Auto** says what happens when you set the tempo or the time signature while the song plays, on Main or in the top bar:

- **Read**: it changes what holds at the playhead, and writes no change.
- **Latch**: it writes a change at the playhead. A tempo counts from the next beat, a time signature from the next bar, and both until the next change there is. Go on dragging and it writes one for every beat.

Neither can be changed while you record.

## Tempo changes

**Transport > Add Tempo Change at Playhead** puts one at the nearest bar line, up to 256 of them. Setting the tempo in the top bar changes the one that holds at the playhead, and **Remove Tempo Change** takes that one away. Notes, automation, the loop, the click and hosted plugins follow; audio stays where it is, unless it is warped.

A tempo jumps, or it glides there from the change before, evenly in time: **Transport > Glide to Tempo Change** switches the one that holds at the playhead. For a slowing end, add a change where the slowing begins, and one with a glide where it ends.

**View > Tempo Lane** (T), or **Auto** on the [Main track](#the-main-track), shows the tempo as a line above the tracks. The bar at its left sets the tempo at the playhead, as the top bar does. A click adds a change there, a drag moves it, a double click or Delete takes it away. An Option-click on a point lets the tempo glide there or jump again, and so does its right-click menu. Shift lets go of the grid and of whole beats per minute. The first point is the tempo the project begins with, and only goes up and down.

The project format is at version 39. A project says the lowest version that has all it holds: 39 with a lane that is sent as MIDI, 38 with MIDI between tracks or a track without MIDI input, 37 with effects in an order of their own, 36 with a sound of Plus, 35 with words in the outline of a song, 34 with articulations, slurs or dynamics, 33 at another sample rate than 48 kHz, 32 with more plugins on a strip than version 31 had room for, 31 with a track that plays hardware, 30 with drum pads, 29 with a sampler, 28 with a marker or a section, 27 with a punch or a pre-roll, 26 with a frozen track, 25 with warp markers or a clip that is stretched the second way, 24 with MIDI effects that are on or set, or their automation, 23 with a clip that has a name, a colour or a mute, or is reversed or normalized, 22 with a tempo that glides, 21 with the outline of a song, 20 with a part whose playing is set, 19 with a time signature other than 4/4, 18 with a multiband compressor, a stereo width or a reference song, 17 with a sidechain, 16 with a gate, de-esser, saturation or modulation that is on or set, 15 with a key or chords, 14 with a warped or transposed clip, 13 with the amp, 12 with lyrics, 11 with groups, 10 with auto-tuning, 9 with a level or tuning of a drum, 8 with a tempo change or a kit, else 7. CrimSound opens all versions up to its own.

## Time signatures

A click on the signature in the top bar, beside the tempo, opens a list from 2/4 to 12/8. It sets the one that holds at the playhead. **Transport > Add Time Signature Change at Playhead** begins another at the nearest bar line, up to 256 of them, and **Remove Time Signature Change** takes away the one that holds at the playhead. The row of the [Main track](#the-main-track) shows them all, to click and drag.

The ruler, the grids, the loop, the count-in, the click and hosted plugins count in the signature of each bar, with the accent on its first beat. The tempo is always in quarter notes: at 120 BPM a bar of 6/8 lasts a second and a half. Notes, clips and automation stay where they are when a signature changes, and the bars move beneath them. The loop keeps its bar numbers.

## Markers, sections and whole bars

The lane above the timeline's ruler names places in the song. Its upper row has **markers**: **+ Marker**, or **Transport > Add Marker at Playhead** (Shift+Option+M), puts one at the nearest line of the grid, also while it plays or records. A click goes there, a double click renames it, a drag moves it, and Delete takes it away. Option+Right and Option+Left go to the next marker and the one before.

The lower row has **sections**, such as Intro, Verse 1 or Chorus: drag over empty bars and type the name. Each kind has its colour, and a right click chooses another. A click selects the section's bars, a double click loops them. Drag an edge to make it longer or shorter. Delete takes only the name away. Shift-drag selects any bars, also across sections.

Drag a section to move it with all its music, or with Option a copy of it. For the selected bars the Edit menu and a right click have **Duplicate Bars** (Cmd+Shift+D), **Insert Empty Bars** and **Delete Bars**, which closes the gap. With no bars selected, Insert Empty Bars puts one at the playhead. All of these work on every track at once and are one step of undo each. Clips are cut at the edges, and automation, tempo changes, time signatures, chords, markers, sections and the outline of a song go along. The copy of Verse 1 is called Verse 2.

**Lock Against Compose** in the menu of a right click keeps Compose and AI programs from changing what is in a section.

"Loop the chorus", "go to verse 2" and "play from the bridge" work at the Compose bar without a model. Whoever composes, and AI programs, are told the sections and can write into one by its name. The iPhone app shows both on its ruler.

## Auto-tuning

**Tune** is an effect for audio tracks, added [like any other](#racks-and-plugins). It moves a voice, or any instrument that plays one note at a time, to the nearest note of a scale. Put it at the beginning of the chain, where an effect before it cannot mislead it.

- **Amount** is how much of the way to the note it goes: 0 % changes nothing, 100 % is exactly on it. **Speed** is how long it takes, from 1 to 500 ms: slow keeps vibrato and slides, 1 ms is the robot voice. **Gentle**, **Tight** and **Robot** set both. Both can be automated.
- **Chromatic** tunes to the nearest of all twelve notes. **Major** and **Minor** (natural) only use the notes of the key picked below them.
- While it is on and the track plays, or you sing into it with monitoring, the page shows the pitch and the note it goes to. After about four seconds of singing it says which key that sounds like, and **Use** sets it. **Listen Again** starts over. A key and its relative, such as C major and A minor, have the same notes, so either tunes the same.

It finds pitches from 70 to 1200 Hz, and leaves chords, breath and consonants as they are. Large shifts change the colour of a voice a little. It makes the track 11 ms late, which the other tracks wait for, and which you hear when you monitor through it.

## Compose

Say or type what you want to hear, and it is written as MIDI notes on tracks: "four bars of mellow chords in D minor with a slow hip hop beat", then "make that darker", "add a bass under it" or "change bar 2 to G minor". It sets the key and the [chord track](#key-and-chords) of the song, and pads, basses and arpeggios follow them. Say how it is to be played, too: "laid back", "from quiet to loud", "with ghost notes and a fill every four bars", "bend into the high notes", "open the filter over eight bars", "a riser into the chorus". It knows the beats and basses of rock, pop, funk, hip hop, trap, house, techno, disco, drum and bass, reggae, bossa, jazz swing, country and ballads. **Settings > Compose** chooses who composes:

- a program that you have installed and signed in to, which uses your own plan: **Claude Code**, **Codex**, **OpenCode** or **GitHub Copilot**. The page says whether you are signed in, where the program can tell. Until you choose, the first that is ready is used.
- a service with your own key: **OpenRouter**, **OpenAI**, **Anthropic**, or any address that speaks OpenAI's chat format, such as Ollama on this Mac. Keys are kept in your login keychain.
- a program of your own, described in a file. You see all that it runs before it does.
- **No model**: simple phrases only, such as "play Am F C G on strings", "a house beat for 8 bars" or "tempo 96".

**A whole song.** Ask for one, as in "write a whole song: a sad indie ballad in A minor, about three minutes", and you get an outline first: its sections with their length, energy, instruments and chords. Press **Vocals** to have it sung: the outline then says which sections are sung, and shows their words. Change it on the page or in words, then press **Compose It**. It is written section by section, each fitting what is there, then the transitions and a rough mix. **Stop** keeps what is written, and **Go On** writes the rest, also after the project was closed. "Undo the bridge" takes back that section alone. This takes ten or more requests to whoever composes: **Settings > Compose** limits the requests and minutes.

**A guide track.** "Add a guide track", or ask for one with the music, as in "write a whole song about rain with a guide track". A voice counts in for one bar before the song and says "Chorus", "Bridge" and so on one bar before each [section](#markers-sections-and-whole-bars) begins. If the music starts at bar 1, CrimSound puts an empty bar before it for the count. **Track > Make Guide Track** does the same without Compose, and on the iPhone it is in the project menu. After you rename or move sections, make it again: the new one takes the old one's place. The voice has 67 phrases recorded, such as "Verse 2", "Final Chorus" and "Guitar Solo". For a name that it does not know it says "next section". **Track > Add Guide Word at Playhead** puts any of them, or "Stop", "Drums In" and the like, on the beat where you are, and these stay when you make the guide again. Mute it before you export, unless you want it in the file.

"Play", "stop", "undo", "loop bars 3 to 6", "mute the bass" and the like are done at once, whoever composes.

When a composition is done, a green message over the timeline says so, with a button to play it. It does not play by itself, unless you say so, as in "a house beat, and play it", or turn on **Play what was composed as soon as it is done** in **Settings > Compose**.

If a request can mean two things, it asks back, and your next request is the answer. Ask for "three versions of the bass" and the bar has a button for each: they take each other's place in the song. **Log** shows the conversation, with what each request changed: **Show** selects it, **Undo This** takes back the last one. It is saved with the project, until **Clear**.

**Brief** says what the song is, with rules such as "never change the drums", and goes with every request. After "from now on, no strings" CrimSound offers to keep that as a rule. To keep a track as it is, right-click it and choose **Lock Against Compose**: AI programs cannot change it either.

**Read answers out** speaks the answers; they stay silent while you record, or while an audio track is armed.

**Vocals.** Turn on **Vocals** in the bar and say what is sung, such as "a verse and a chorus about leaving home". Words and melody go into the song's sections, and the voice is silent everywhere else. **Lyrics…** opens all of it to read and change, and **Sing** has a [singer on this Mac](docs/vocal-generation.md) sing it, each section in its place. Singing a section again replaces what was sung there. See [Vocals](docs/compose.md#vocals).

**Settings > Compose** has **Work step by step**. With it on, Claude Code looks at the tracks and notes itself and changes them bit by bit, with CrimSound's tools and no others: it cannot run commands, read files or use the web. All it changes for one request is still one step of undo. The other programs cannot be limited like that, and write a whole plan at once.

A paired [iPhone](#the-iphone-app) can send requests as well. Each uses your plan or key.

Cmd+J types a request, and holding V talks; a tap on V starts listening, and another ends it. You may pause while you talk. It listens for 10 minutes at most, or for as long as you choose under **Listen for at most** in **Settings > Compose**. When that is over, your words stay in the bar until you send them or go on. Speech becomes text on this Mac. The first time, CrimSound downloads what it needs for that, and after that no internet is needed. Before macOS 26, or with **Use the Mac's Dictation** on in the same settings, Dictation has to be turned on, with English (United States). If it is off, or macOS keeps CrimSound from the microphone or from speech recognition, a button in the bar opens System Settings at the right place. Talking needs the app from `make app`, because macOS asks an app, not a program, for the microphone and speech recognition.

Whoever composes is sent your words, the last few requests, and the track names, tempo, key, chords and MIDI notes of the project. Working step by step, it can also look at the mixer, the effects' settings and the project's name, and have the mix measured: it is told numbers about the sound, such as loudness and peaks. Never audio. Whatever comes back is one step of undo, and ordinary notes to edit. [docs/compose.md](docs/compose.md) has how it works and how to add a provider.

## AI programs

AI programs that you run on this Mac, such as Claude Code or Codex, can read and change the open project: look at tracks, notes and clips, write music, change single notes, clips, bars and tracks, set the mixer, effects and automation, play and undo. They can search the names, tempos and keys in the [browser](#the-browser), and learn the names of your folders, not where those are. They can have the mix measured, and are told numbers about it, never the sound. They cannot record, export, open, save or touch files or plugins. **Settings > MCP Server** has the text that adds CrimSound to each program. Nothing listens on the network. [docs/mcp.md](docs/mcp.md) has the tools and who gets in.

## Remote control

**Settings > Remote Control** is off until you turn it on. Then **Pair a Device** shows a code for two minutes, which you type on the device. From then on that device can play, stop, record, move the playhead, set the loop and the tempo, arm, mute and solo tracks, move faders and pans, undo, and [compose](#compose) with your AI plan or key, and it sees the tracks and their meters. It cannot open, save or read files. The connection is encrypted, and a device that is not paired gets nothing. **Forget** ends a device's access at once.

The keys of paired devices are in your login keychain. After you replace CrimSound with another build, macOS may ask whether it may use them.

The iPhone app has a page for this: see [The iPhone app](#the-iphone-app). `make remote-client` builds a client for the terminal: see [docs/remote.md](docs/remote.md).

## The code

[AGENTS.md](AGENTS.md) says what is where, how to add to it, and how several people or agents can work on it at once. [docs/realtime.md](docs/realtime.md) has the rules for code on the audio thread.
