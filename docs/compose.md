# Composing by words

Words become a plan, and a plan becomes notes. The model answers with a small JSON object, which is checked, and only then applied, as one step of undo. A program that can be held to CrimSound's own tools may work [step by step](#step-by-step) instead. Either way a model never touches the session itself: all it wants goes through `carry_out`, and so through the messages a click would send. The parts:

| Where | What |
|---|---|
| `packages/compose` | What a model is told (`prompt`), who can be asked and how (`provider`, and `program` for programs as descriptions), the plan and its checks (`plan`), chords, styles and voice leading (`theory`, `style`, `genre`), how a part is played (`touch`), settings that move and transitions (`moves`), phrases that need no model (`phrase`), parts that follow the chord track (`follow`), [whole songs](#a-whole-song) (`outline`, and `writing` for one step after the other), a tempo that a request names (`tempo_said`), for how long it may listen (`listening`), and a plan into a `Session` (`perform`) |
| `apps/mac/ffi/ask.m` | Starts a program or posts to a service, with a time limit. The keys, in the keychain |
| `apps/mac/ffi/speech.m` | Speech to text, on this Mac only, and answers read out |
| `packages/listen/ffi/heard.h` | What was understood since listening began, for the `speech.m` of both apps. `make test-heard` |
| `apps/mac/src/compose` | `finished` decides whether a composition plays, and tells that it is done. The bar, the page in the settings, and waiting for all of these. `door` lets requests and changes in, `conversation` keeps the log and the versions, `asking` starts providers, `tools` is for working step by step, `whole_song` for writing a song from its outline, with `outline_view` as its page, `tempo` sets a named tempo that was missed |
| `packages/mcp`, `apps/mcp`, `apps/mac/src/mcp` | The tools for that, which other AI programs can use too: see [mcp.md](mcp.md) |
| `apps/compose-eval`, `evals/compose` | How well all of this does: see [Measuring it](#measuring-it) |
| `apps/ios/src/compose` | The iPhone's page, which sends requests to the Mac: see [remote.md](remote.md) |

## The way of a request

1. Speech or typing at the Mac, or a paired device, gives text. `request_compose` in `door.blood` takes it or says why not. One request is in flight at a time.
2. `read_acts` takes what is certain, such as "play" or "loop bars 1 to 4 and mute the bass". `template_said` comes before it: "set up a band" uses the template of that name, and is a request like any other if there is none. What is said [about the mix](#mixing) goes to a program that has the tools, which can listen to what comes of it. With **No model**, `read_phrase` takes the rest.
3. Anything else goes to the provider: `compose_rules`, and `compose_request` with the tracks, tempo and notes there are and the last turns.
4. `read_plan` reads the answer. If it is no plan, the reason is sent back once.
5. `apply_plan` puts it on the timeline, and then `do_acts` does what the plan's `do` says. Both are one step of undo. Whether it plays is [decided apart](#when-it-is-done).

What was asked, what came of it and what it changed is in `Compose.log`, the last 200 exchanges at most. **Log** in the bar shows it. An exchange also says which tracks and bars it changed (`Exchange.places`, found by comparing the session before and after). **Show** selects them, and **Undo This** takes them back while that is the last step; the model is told.

## A tempo that is named

The rules tell a model to set a tempo that the request names. In a long request it may miss it, so the app looks too, for plans, for programs with tools and for songs. `tempo_said` reads the words: a number beside "BPM", "beats per minute" or "tempo", from 40 to 240. It counts only if it is certain. If several tempos are named, or one with a bar, a part of the song or a word such as "not" or "then speed up" beside it, the model has the say alone.

`State.tempo_missed` then sets it, as part of the same step of undo, if the song still has the tempo it had when the request was made. A tempo the model has set itself stays, such as 70 for "140 BPM, half time", and so do changes of tempo later in the song. If the music begins behind such a change, nothing is set.

## What stays with a song

**The brief** is a short text of the person's on what the song is, and **rules** that hold for all of it. They are written on Compose's page in the settings, **Brief** in the bar opens it, and they are saved in `project.json` and undone like anything else. At most 1500 bytes and 12 rules of 200. They go with every request, before the conversation, into the rules of a program that works with tools, and into what `get_project` answers (`brief_told`).

CrimSound offers a line, and adds it only when **Keep** is pressed: a rule after a request such as "from now on, no strings" or "never use a piano" (`lasting_wish`), and the request itself as the brief once a whole song has been written while the brief is empty.

**A lock** on a track, in the menu of a right click, keeps it from everything but the person's own hand and remote control. `State.lock_refuses` in `door.blood` tries a plan or an edit on a copy of the session and compares the track; for one control it is enough which strip it is on. The reason goes back to the model, and `carry_out` refuses in any case. So a change of the chord track is refused while a locked part follows it, and so are bars that are inserted on all tracks. The rough mix leaves locked tracks alone. A locked track may still move in the list, and what it is heard through, a return, its group or the master, is not locked with it. A section can be locked too, in the menu of a right click on it: then nothing may change what is in its bars, on any track: notes, audio, automation and chords. `locked_section_touched` cuts the section out of the song before and after a change and compares the two, so it may move when bars go in before it. The level and the effects of a track are no part of it.

**The conversation** is in `conversation.json` beside `project.json`, 512 KB at most, the oldest exchanges going first. It is written when the project is saved, and after an exchange if nothing else is unsaved. Opening the project brings back the log, the turns and what the versions were, though none of those can be chosen any more. One that cannot be read is renamed to `conversation.json.damaged`, and the project opens without it. **Clear** in the log empties it, **New** only begins a new conversation. Neither touches the brief.

**What is sent of it** is cut by size (`fold_turns`): up to twelve of the last turns, 9000 bytes together, only the last with its whole plan. Of each before that a line stays, what was asked and what came of it, 2000 bytes in all. A request is below 72 000 bytes with all of that; the lyrics that Song and Lyrics add come on top.

## Listening

It listens until the person lets go of V or taps it again. How long they pause does not matter: Apple's recognizer may begin its text anew after a pause, or end by itself, and then `heard.h` keeps what was said and `speech.m` starts another one. If the input is unplugged, the next one is opened.

**Listen for at most** in **Settings > Compose** (`Settings.compose_listen`) is 10 minutes at first, or 2, 5, 30 or without a limit. Without one the microphone stays open until somebody ends it, which macOS shows in the menu bar; the sound still never leaves the Mac and is not kept. When the time is up, or the microphone is lost, the words stay in the bar and nothing is sent, whatever **Compose as soon as I stop talking** says. **Compose** sends them, and V goes on from there. The iPhone goes by the Mac's setting, which is in the state it gets, and sends only what the person sends in any case.

A request has at most 16,000 bytes (`MAX_ASK`), about 20 minutes of talking. A longer one is refused with its words kept, and never cut.

## When it is done

New music does not start playing by itself. `State.plays_after` in `finished.blood` decides, not the model, for plans and for programs with tools:

| The request | Plays |
|---|---|
| Changed the song | If the person's own words ask to hear it, or with **Play what was composed as soon as it is done** in **Settings > Compose** (`Settings.compose_autoplay`, off at first) |
| Changed the song, and the words say "don't play it", or the last order is `stop` | Never |
| Changed nothing, such as "play me the chorus" | If the model says `play` |
| Needs no model, such as "play" or "loop bars 1 to 4 and play" | At once |

`hearing_asked` in `packages/compose` reads the person's words. Only a clause that asks for nothing else counts, such as "and play it" or "let me hear it": "play Am F C G on strings" says what to write. What is not certain starts nothing. An answer to a question counts together with the request before it. A program with tools that uses `play` is told that this waits for its end (`hold_play`). Other AI programs on the MCP server play when they like.

What has changed the song is told in a green message over the timeline, with what was done and **Play**, which begins where the music does. The icon in the Dock bounces if another app is in front. The message stays until it is put away, something plays, or the next request, and it goes with undo. If the music plays by itself, it goes after 12 seconds. A failure stays in the bar, in amber.

## A question back

An answer with `ask` changes nothing. The exchange becomes `Stage.Question`, the question stands over the bar, and the next request is the answer, because the model gets the last turns with every request. The bar takes the keyboard if the request was typed. If it was said, it does not, so that V stays the key to talk with.

## Step by step

With **Work step by step** in **Settings > Compose**, a program is started with CrimSound's tools and does the work itself: `get_project`, `describe` and `get_notes` to look, `analyze` to learn what the mix sounds like, `edit_notes` and the other edit tools to change what is there, `set_chords` for the key and the chords, `write_music` for new parts. This needs the MCP server, since the tools come through it, and a description with `tool_args`. If one of these is missing, or the server cannot listen, the request goes out for a plan as always, exactly the same.

- It is told `compose_tool_rules`, and a request without the notes, which it can look up.
- It gets a token for this request alone, which ties its connection to it: see [mcp.md](mcp.md#programs-that-compose-starts). It has 8 minutes.
- All it changes is one step of undo, however many tools it calls, unless you change something in between. The log keeps which tracks and bars that was.
- It ends with one sentence, which is the reply. If it fails or is cancelled half way, what it had written stays, the reply says so, and one undo takes it back.
- It asks back as with a plan: `{"ask": "..."}` in place of the sentence, before it has changed anything. `write_music` takes no `ask`. Versions work the same way, `{"versions": [...]}`. A plan in place of the sentence is applied if nothing was written with tools, and else only its `say` counts.

**Only a program that can be shown to have CrimSound's tools and no others gets `tool_args`.** A track's name can talk a model into things, so it must not have a shell, files or the web. What was found, with the versions of December 2026:

| Program | |
|---|---|
| Claude Code 2.1.355 | Can. `--tools ""` leaves none of its own tools, `--strict-mcp-config` no other server, and `--restricted` with an empty `--setting-sources` none of the person's hooks, plugins or instructions. A stand-in for its model that called Bash, Read, Write, WebFetch, Task and another server's tool was refused each |
| Codex 0.179.0 | Cannot. It has only switches that turn single features off. With all of them off it still offers `apply_patch`, which edits files |
| OpenCode 2.2.5 | Cannot. It reaches MCP tools only through its `execute`, which also has `fetch` |
| Copilot 1.0.18 | Not shown. `--available-tools` seems to do it, but the account's policy refuses every request |

To look again, start the program against a server of your own in place of its model, and read the list of tools it sends.

## A whole song

One answer cannot hold a song. So a request for one gets an outline first, and then a request for each section.

1. `asks_whole_song` reads the person's words: "write a whole song about rain", "make me a slow ballad", "outline a waltz". Only what is certain counts. While a song has an outline, **Outline** beside the bar shows its page.
2. The provider is asked with `outline_rules` for an `Outline`: title, key, tempo, time signature, up to 16 tracks with their sounds and what they are for, and the sections, each with its bars, energy from 1 to 5, purpose, tracks and chords. Nothing is written yet. On the page, sections get longer or shorter, louder or quieter, or go; words change the rest ("make the bridge shorter and call it Break").
3. **Compose It**, or "compose it", begins. The song stands behind all music there is. The first step needs no provider: `tracks_plan` makes the tracks and sets the tempo, the signature, the key, the chord track and the sections on the timeline from the outline.
4. Then `SongRun` asks for one section at a time, for the transitions, and for a rough mix. `step_request` has the outline, what the step is to write, and the project with what was written so far, so that a second verse can take up the first. `read_step` refuses a plan that writes outside the section's bars or on other tracks, and takes no tempo, chords or instruments from it, since the outline has settled them.
5. It is done, or it rests: when somebody stops it, when it has used the minutes or requests of **Settings > Compose** (`compose_song_minutes`, 30, and `compose_song_requests`, 40), or when two steps in a row fail. **Go On** writes the rest.

An answer that cannot be used is asked for once more with the reason, and then the step is skipped, and the page says so. Steps are always asked for as plans, also with **Work step by step** on.

All of one stretch of writing is one step of undo. "Undo the bridge" takes back a single section, which Go On then writes anew.

How far it is, is in `Session.song` (`SongWork`, project format 21): it is saved with the project and goes with undo, so a song goes on after the app was closed. `Session.song_places` is the one place that says where its sections are. They are the outline's own, and the edits of whole bars take them along (`Session.outline_moved`).

## Mixing

**Track > Rough Mix**, "mix this" at the bar and the tool `rough_mix` are the same, and need no model. `packages/compose/mix.blood` decides, and `apps/mac/src/compose/mixing.blood` listens and carries it out.

1. Each track that can be heard and has clips gets a role (`role_of`): from its name, such as "Kick", "vox" or "Gtr 2", else from its instrument or the drums it plays, else from its notes: low ones one at a time are a bass, long chords a pad, short ones keys, a line above that a lead. Audio whose name says nothing is "other".
2. The song is rendered into numbers as [Mix Check](mcp.md#what-analyze-tells) does it, 128 bars at most.
3. `shape_tracks` gives a track what it has none of yet: a place (`role_pans`: vocal, lead, kick, snare and bass in the middle, two of a kind on either side), the EQ's preset for its role with a low cut below its lowest note if that is C3 or higher, and sends (`role_sends`). A return with a reverb or a delay is made if there is none.
4. `mix_faders` sets each fader so that the track is as loud as its role should be beside a lead vocal, in LU: lead and drums -2; kick, snare and bass -4; keys and guitar -6; backing vocals, brass and other -7; plucks -8; pads and strings -9; cymbals -10; percussion -12. The whole comes to -18 LUFS, or less if a true peak would go above -2 dBTP. A single track stays below -3 dBTP, and a fader between -30 and +6 dB.
5. It listens again and corrects, up to four times in all, until every fader is within 0.2 dB of where it belongs.

It is one step of undo. A track remembers where its fader was left (`Track.mixed`, saved with the project). A fader that stands elsewhere the next time was moved by somebody, by hand or in words, and stays, and so does one with automation. Places, EQ and sends are only ever given once. "Mix this from scratch" moves all faders. Groups for drums and backing vocals are made if they are asked for: "mix this with groups". A mix that is there already, within 0.75 dB, is not touched. If it is cancelled, all of it is taken back.

Other words that need no model: "the bass is too loud" (3 dB), "turn the keys up a bit", "more reverb on the vocal", "less delay on the lead", "pan the guitars apart", "pan the keys left". `tracks_meant` finds the tracks by name, and else by role. With a provider, a name nobody has goes to the model. A program with tools gets all of these: its rules tell it to begin with `rough_mix`, to `analyze`, change and `analyze` again, and to stop when nothing is left that matters or after three rounds. A model without tools answers with `mix` in its plan, and cannot check what comes of it.

**Before / After** (Shift+B, or the button in the panel) has the engine play the mix as it was before the last rough mix, turned to be as loud as the new one as far as its peaks allow, and back. The project stays the new one all the time. The next change ends it, and so do exporting and recording.

If asked for a master, "master this" or "mix and master this to -16", or `master_lufs` in the tool, it then drives the master's limiter until the song is within 0.5 LU of that loudness, -14 LUFS if none is named, listening up to five times. The faders are always set with the limiter out of the way, so that mixing again does not take its loudness for the mix. Without such a request the limiter stays as it is, and the answer says how loud the song is with it. To bring only an export to a loudness, see **Normalize > Loudness** there.

It sets no compressor, sidechain, de-esser or gate: all of these depend on a threshold that is heard rather than looked up. A program with tools can set them.

## A guide track

"Add a guide track" at the bar, `"do": ["guide track"]` in a plan, the tool `guide_track` and **Track > Make Guide Track** are the same: an audio track on which a voice counts the beats of the bar before the song and says the name of each section one bar before it begins. The section that the song begins with is not announced, as the count is there.

- `Session.with_guide` in `packages/session/guide.blood` decides what is said and where, and no model does. It goes by the sections on the timeline, else by those of an outline, else by the markers. If the music begins with bar 1, an empty bar is inserted before it, on all tracks. In 6/8 and the like the count is in threes once eighths are too fast to say.
- The voice is recorded: `packages/session/voice` has a file for each phrase of `GUIDE_BANK` and for the numbers up to 12, and both apps bring them along. `guide_phrase` finds the one for a name: the same words, or the longest phrase in it, so "Verse 9" is announced as "verse". A section with none is announced as "next section", and the reply says so. A marker with none is left out. `scripts/guide-voice.py` makes the recordings, with a model whose licence allows giving them to others, which that of macOS's voices does not.
- Only what is needed is copied into the project, at its sample rate. Music and guide are one step of undo.
- A phrase that the person has put somewhere, with **Track > Add Guide Word at Playhead** or on the iPhone, is on the same track and stays when the guide is made again. Nothing else is said meanwhile.
- A model that forgets it does not matter: `asks_guide` reads the person's words too. For a whole song it reads those the song was asked for with, and the guide is made after the last step.
- The bars that a plan's `do` or the person names are those from before the inserted bar.
- Asked for again, it takes the place of the last one, on the same track whatever that is called now. It does not follow sections that are renamed later until then. Its files are known by their names, `guide voice - Chorus.wav`, or `guide word - Stop.wav` for those that the person has put, and those that are there are used again.
- A rough mix leaves it out. Mix Check and exports have it, unless it is muted. A locked section or track that it would change refuses it, as anything else.

## Versions

A plan with `versions` offers up to three. The first is written, the others are kept with the exchange. `pick_version` takes the last step back and writes another in its place, so there is always one step. It does so only if the song is as that exchange left it, or as it was before it (`State.pick_way`, by the numbers of the undo steps). Whatever the person has changed since is a step of its own and is never taken back: then nothing is written, and the bar says why. Opening another song ends the offer.

A `mute` or `solo` in `do` belongs to the step and comes with every version. `loop` happens once, as does playing, and choosing another version starts nothing.

## What a model can have the app do

`do` is a list of short commands, read by `read_order`: play, stop, go to a bar, loop bars, loop off, mute, unmute, solo, unsolo, the metronome, and a [guide track](#a-guide-track). Anything else makes the whole plan a bad one. There is no word for recording, undo, saving, opening or exporting, and none should be added. They go through `carry_out`, as a remote control's commands do.

## Answers read out

With `Settings.compose_speak` the app reads its answers out, if they were asked for at the Mac. `State.may_speak` says when: never during a recording, while an input is open (an armed audio track opens one), or while Compose listens. The page says so in few words. `speech.m` checks the same every 5 ms on a queue of its own and stops, so it also falls silent when the main thread is busy opening an input.

## A plan

```json
{"say": "Dusty chords over a lazy beat.", "tempo": 84, "tempos": [{"bar": 9, "bpm": 100}], "key": "D minor",
 "chords": [{"bar": 1, "chords": "Dm9 | Bbmaj7 | Gm7 | A7", "repeat": 2}], "parts": [
  {"track": "Keys", "instrument": "Electric Keys", "bar": 1, "bars": 8, "follow": "chords", "style": "sustained"},
  {"track": "Strings", "instrument": "Strings", "bar": 5, "bars": 4, "chords": "Dm | Gm | Bb | A", "style": "sustained"},
  {"track": "Lead", "bar": 5, "bars": 1, "notes": "D5 0 1.5 90; F5 1.5 .5 84; A4+C5 2 2 96"},
  {"track": "Drums", "instrument": "Studio Kit", "bars": 1, "repeat": 8, "swing": 0.3, "vary": 0.3, "fill": "every 4", "feel": "laid back", "drums": [{"hit": "kick", "steps": "X.....x...x....."}]}
], "transitions": [{"kind": "riser", "bar": 9, "bars": 2}]}
```

`compose_rules` in `prompt.blood` describes every field to the model, and `plan.blood` holds the limits. A field that is new belongs in both: a test fails if the rules do not name it. Beside music, a plan may have `"ask": "The verse or the whole song?"`, which stands alone, `"do": ["go to bar 5", "play"]`, and `"versions": [PLAN, PLAN]` in place of music of its own. Chords and styles are there so that a model can be short: the app chooses the notes.

`"ramp": true` in one of `tempos` lets the tempo glide there from the change before, or from the beginning.

`"signature": "3/4"` sets the time signature from bar 1, and `"signatures": [{"bar": 9, "signature": "6/8"}]` changes it later. A bar of a part is as long as the signature makes it, and beats in `notes` are quarter notes from 0, so a bar of 6/8 has three. Steps of drums are sixteenths unless `grid` says how many share a bar. A part is written in the signature of its first bar: one that goes on past a change has to be two parts.

`"sections": [{"name": "Chorus 1", "bar": 9, "bars": 8}]` names bars on the timeline, in place of the names they had. A part says `"section": "Chorus 1"` in place of `bar` to go into one, of the plan or of the project: it begins there and goes round until the section is full. With a `bar` too, or a `repeat`, it does what they say, but it may not leave the section. `Plan.at_sections` turns the names into bars, once, before anything else looks at the plan. A name that means no section, or several, makes the plan a bad one. `places_known` has the sections of the timeline and those of an outline that are not on it.

## How a part is played

A model writes plain notes on the grid and says how they are played. The app does the rest, in `touch.blood`, from the notes, their places and a seed, so the same plan always gives the same notes. Whatever is asked for, notes stay in the part's bars and on their pitches, never overlap on one pitch, and have velocities from 1 to 127. A part without these fields is written exactly as it is said.

| Field | Does |
|---|---|
| `feel`, `amount` | `laid back`, `pushed`, `tight` or `loose`: moves notes by up to a sixteenth of a beat, and accents them by the habits of what plays the track (`player_of`): a drummer's hats and late snare, a pianist's rolled chords, a guitarist's strokes down on the beat and up between |
| `dynamics` | `p < f > mp`, evenly over the whole part. A note's own velocity counts beside the part's |
| `accents` | Steps over one bar |
| `vary` | Bars after the first one differ: a kick less or more, ghost notes, an open hat, a note less between the beats |
| `fill` | `end` or `every 4`: half a bar of snare and toms, and a crash on what follows |
| `articulation` | For all notes. Behind a single note, also `bend` and `fall`. Bends are pitch bend, up to 2 semitones, vibrato the mod wheel, and `pedal` a pedal that changes with the bar and the chord. Notes that are struck together do not bend |
| `seed` | Another take of the same |
| `beat` | A genre's drums. `style` takes the same names for chords, and `bass-` before one for a bass: `genre.blood` |
| `automation` | Points for any setting that `list_settings` names, over the part's bars. Behind them the setting goes back to where it was, if the track plays on |

A part that says one of the first six, or has a fill, is written out over its rounds and not looped, since no two of them are alike. One that follows the chords keeps how it is played (`Follow.touch`, project format 20), and only the bars whose chord changes are worked out again. Its pedal stays where it was.

`transitions` lead into a bar: `riser` and `reverse cymbal` get a track of their own, with noise from the built-in synth and a lane or two, and `drum drop` empties the drums' bars.

A new genre is a row in `genre.blood` and its name in `GENRES`.

## Key and chords

`key` and `chords` of a plan are those of the song. They go to `Session.key` and `Session.chords`, on the row under the timeline's ruler, and every request tells the model what is there. A part with `"follow": "chords"` has a style and no chords of its own: `follow_part` writes it from the track. If there is none in its bars, neither on the track nor in the plan, the plan is a bad one.

Its clip keeps how it is played and the chords it was written from, with the keys that were held (`MidiClip.follow`). When the chord track changes, whoever changes it, `refollow` compares the two and works out only the chords that differ. A note that is not just as it was written is the person's and stays. So does what a deleted note left: nothing is put in its place. Where the track has no chord any more, the notes stay. Such a part is written out over its bars and not looped, since the chords need not repeat.

A clip loses `follow` where its notes no longer stand for chords in order: when another take is chosen, or a loop is written out. Pasted and moved clips follow the chords of the place where they are.

## Adding a provider

**A service** that speaks OpenAI's chat format is a row in `providers()` in `provider.blood`. One with a language of its own also needs a `Wire`, with its arm in `ask_of` (what to post) and in `answer_of` (how to find the text).

**A program** is a description, not code. The built-in ones are texts in `program.blood`. A user's own is a `.json` file in `~/Library/Application Support/CrimSound/providers/`:

```json
{"id": "my-model", "name": "My model", "program": "/opt/my/bin/model",
 "args": ["ask", "--system", "{rules}", "{model_args}", "--json"], "model_args": ["--model", "{model}"],
 "input": "request", "unset": ["MY_KEY"],
 "answer": "json", "text_at": "result.text", "where": ["ok=true"], "error_at": "error",
 "check": ["auth", "status"], "check_json_true": "signedIn",
 "sign_in": "model login", "account": "What pays for it"}
```

| Field | Is |
|---|---|
| `id`, `name`, `program`, `args` | Needed. `id` has small letters, digits and `-`, and neither it nor `name` may be a built-in's. `program` is a name that is looked for where programs are, or a whole path |
| `args`, `model_args` | `{rules}`, `{request}`, `{both}` and `{model}` in an argument are replaced, and never split it. `model_args` are added only with a model, where one argument is just `{model_args}`, or else at the end. Together at most 64 |
| `model` | Used while the user names none |
| `input` | What goes to its input: `request`, `both` (the usual: rules, then request) or `none` |
| `env`, `unset` | `NAME=value` to set, and names to take out of its environment |
| `answer` | `text`: all it writes, if it ends well. `json`: one object. `lines`: objects, one a line |
| `text_at`, `where`, `error_at`, `joins` | The field with the text, such as `item.text`. What an object must have, `field=value`, or not have, `field!=value`. The field that says what went wrong: if it is `text_at` too, it does so in the objects that `where` leaves out. The last text counts, or with `joins` all of them together |
| `check`, `check_json_true`, `check_lacks` | Arguments to find out whether it is signed in. It must end well and not write `check_lacks`; with `check_json_true` only that field must be true. Without `check` it cannot say |
| `tool_args`, `tool_env` | Instead of `args`, and besides `env`, when it works through the MCP server. `{mcp_config}`, `{helper}` and `{token}` are replaced too. Without them it writes plans only. `{mcp_config}` is `{"mcpServers":{"crimsound":{...}}}`, and the token has to reach the helper as `CRIMSOUND_MCP_WORK`: `"tool_env": ["CRIMSOUND_MCP_WORK={token}"]`, if the program passes its environment on |
| `sign_in`, `account` | Shown, never run |
| `tried` | Whether it has answered somebody. If not, the page says "Untried" |

A file with a field that means nothing, or a letter that cannot be seen, is refused, and the page says why.

**Nothing of a user's own program is started, not even to check its sign-in, before they have agreed.** The page shows its whole path, every argument, what is set and unset, and what goes to its input. What they agree to is the text of the file (`Settings.compose_agreed`), so any change to it asks again. The file is read again before every look and every request, `State.may_run` compares, and `run_provider` in `asking.blood` is the only place that starts a program.

## Measuring it

`evals/compose/cases` has requests, each with the session it starts from and what must hold afterwards. A change to the rules, a new field or another model is judged by them, not by trying a request or two.

```sh
make eval-compose                                  # the recorded answers: no provider, no network. Part of make verify
make eval-compose PROVIDER=claude                  # asks the provider, three times each, and writes docs/compose-evals.md
make eval-compose PROVIDER=claude ARGS="--runs 1 --cases easy,edit-03 --name before"
```

`PROVIDER` is the beginning of a provider's id, a description of your own (`my-model.json`), or `offline` for what the app does without a model. A service takes its key from `COMPOSE_KEY`, and `custom` its address from `--url`. The answers stay in `build/eval-compose`, in a folder for each provider or `--name`, so that two can be compared. Only a run of all cases without a `--name` changes [compose-evals.md](compose-evals.md). `--go-on` asks only for what is missing after a run was cut off, and `--jobs` says how many are asked at once.

It asks as the app does, plans only: the same rules, the same request, once more if the answer is no plan. What the app adds by itself, such as [a tempo that was missed](#a-tempo-that-is-named), is not in it, nor is working step by step.

`--judge` also asks the provider what no program can check, for the cases that have a `judge`: "Does this sound like bossa?", with the notes as text. The verdicts are in the table, and do not count.

A whole song is written, and told as a table, with

```sh
make eval-compose PROVIDER=claude ARGS="--song 'Write a whole song: a slow waltz about snow'"
```

It agrees to the outline as it comes, and takes one request for each step. The numbers of notes and requests are facts, but whether the song is any good is for ears.

To read what an answer wrote: `build/compose-eval show evals/compose CASE claude build/eval-compose/claude/CASE.1.json`.

### Adding a case

A file in `evals/compose/cases`, whose name begins with its kind:

```json
{
  "kind": "edit",
  "said": "change only the second bar of the keys, to D minor",
  "from": ["loop"],
  "expect": {"tracks": ["Keys"], "bars": [2, 2], "chords": "Dm"}
}
```

`from` are files in `evals/compose/sessions`, each a request and the plan that came of it: together they make the session, and with `"recalled": true` the conversation too. `here` is the playhead's bar, and `selected` a track. `Expect` in `apps/compose-eval/src/cases.blood` has all that can be expected. What is not said is strict: no other track may change, none may be made, and in a session that is not empty the tempo and the time signature stay.

Every case needs an answer in `evals/compose/recorded`, or `make verify` fails. `make eval-compose PROVIDER=claude ARGS="--cases NAME --keep"` keeps the first good one of a run. An answer that must be found bad can be written beside it, with part of the reason in `fails`.

## Which provider is used

Until the user chooses one, or one has been sent a request, the first in the list that is signed in is used. One that cannot say comes last, and a service with a key never by itself. After that it changes only when they say so. If a request fails and the provider turns out to be missing or signed out, the bar says so and offers one that is ready.

**Try** on the page sends a provider "Answer with the word ok." and nothing of the project. Copilot and the services are marked as untried: nobody has had an answer from them yet.

A built-in program that writes a plan is given its text and nothing else: as few tools as its flags allow, an empty folder to run in, no shell between.

## What is sent, and what is kept

- The provider gets the words, the brief with its rules, the last requests with their plans and a line for each older one, and the names, tempo, key, chords and MIDI notes of the project, cut short in a long one. Never audio, a file, a path, or the project's name.
- Step by step it is sent the words, the brief with its rules, the last requests and the track names, and looks up the rest: notes, mixer, effects' settings, and the project's name too. With `analyze` and `rough_mix` it is told numbers about the sound of the mix. Never audio or a path.
- Programs run as the user and use their own sign-in. The app starts them and does not read their credentials, and of what a sign-in check writes it keeps only whether somebody is signed in. The descriptions of Claude Code and Codex take `ANTHROPIC_API_KEY` and `OPENAI_API_KEY` out of their environment, so that they use the plan and not a key.
- A user's own program gets the same text as the others. What it does with it, only its maker knows.
- Keys are in the login keychain. Blood code never gets one back: it writes `{key}` in a header, and `ask.m` puts it in. Services need HTTPS, except on this Mac, and redirects are not followed.
- The conversation is kept on this Mac, in the project's folder. It holds what was asked, the answers, and plans with their notes, so whoever gets the folder can read it.
- Speech recognition is refused if it would leave this Mac.

## Limits

- 96 parts a plan, 512 bars a part, 4 minutes for an answer, 8 step by step.

## Songwriting on Mac

Press **Song** in the Compose bar. With no MIDI clip selected, ask for an original verse and chorus, or press **Edit…** to start by hand. The new vocal melody gets its own MIDI track at the current bar or loop start. Select that clip to revise it. Try “keep the verse and rhythm, give the chorus a higher ending”.

Song uses the configured Compose provider and the checked JSON plan path, even when step-by-step tools are enabled. Sending a Song request includes the selected melody and its complete lyric text alongside normal project and conversation context. Recent answers can travel with subsequent requests. Use **New** to clear conversation context before switching providers. Typing in the lyric editor alone requires no provider. Local rendering is separate.

A Song answer supplies one original vocal part, with one note per syllable, C3–C5 and at least a quarter beat per note. The app chooses the destination, checks for other clips in the way and refuses a stale answer if the project changed. Ask for a complete revised part. The provider can change timing, so check the result and use Undo if needed. AI revisions require a bar-aligned clip on a uniquely named track. Use a single unlooped melody without takes, controllers, hidden or overlapping notes. The editor accepts up to 1024 syllables and 32 KB of text.

The editor keeps the words on the MIDI clip in project format 12. The notes in time order supply pitch, onset and duration. Each Apply or accepted plan makes one undo step when it changes the project. Projects without lyrics still use the earlier format they need. See [Local vocals](vocal-generation.md#sing-from-the-lyrics-editor) for editing and rendering.

### Lyrics from a description

Press **Lyrics** instead of **Song** and describe the song: “a slow country song about leaving home, with a hopeful chorus”. The provider writes a title and words with sections, split into syllables, and no music (`packages/compose/lyrics.blood`). They open in the lyrics editor, with a melody to start from (`packages/compose/melody.blood`): a phrase for each line, in the key of the song's notes or else C major, with held notes and rests. The same line of a chorus gets the same melody each time. Words typed or pasted into the editor by hand still get plain notes in a row.

- **Apply** puts them on a new vocal track, as one step of undo. If the selected clip has lyrics already, they take the place of its words, and lines that stay keep their notes. A selected clip without lyrics is never written over. Then **Song** can write the melody: “write a melody for these words”.
- Until then they are a draft, which changes nothing in the project. After **Cancel**, **Draft…** in the bar opens it again as it was written. The next lyrics replace it, **New** throws it away, and it is not saved with the project.
- “Make the second verse sadder” changes the draft or the selected clip's lyrics. A lyrics request sends those words, the track names and tempo, and the recent conversation, but no notes.

It needs a provider, and works at the Mac's bar only, not from paired devices.
