# The MCP server

AI programs that you run on this Mac (Claude Code, Codex, OpenCode, Copilot, or any other that speaks the [Model Context Protocol](https://modelcontextprotocol.io)) can read and change the project that is open in CrimSound.

What such a program reads goes to the AI behind it: track names, notes, settings, tempo, and with `analyze` and `rough_mix` numbers about the sound, such as its loudness. Never audio, and never the project's folder.

## Adding it to an AI program

**Settings > MCP Server** has the text to copy, with the helper's real path in it:

| Program | How |
|---|---|
| Claude Code | `claude mcp add --scope user crimsound -- <helper>` |
| Codex | `codex mcp add crimsound -- <helper>` |
| OpenCode | `opencode mcp add --global crimsound -- <helper>` |
| Copilot | an entry in `~/.copilot/mcp-config.json`. If the file is there already, add only the part `"crimsound":{...}` to its `mcpServers` |

The helper is `crimsound-mcp`, beside the app's own program: `CrimSound.app/Contents/MacOS/crimsound-mcp`, or `build/crimsound-mcp` after `make mcp`.

## How it goes together

```
AI program  --stdio, MCP-->  crimsound-mcp  --Unix socket-->  CrimSound
```

- `apps/mcp` is the helper. The AI program starts it, and it may be started while CrimSound is closed: it answers `initialize`, `ping` and `tools/list` itself. A call of a tool it passes on as it came, and prints the app's answer. If the app cannot be reached, the call's result is an error that says so. It connects with the first call, and again after the app was closed and opened. A line is sent a second time only if the app has certainly not read the first.
- `packages/mcp` has the messages: `protocol` reads and writes JSON-RPC, `tools` has the list of tools and turns a call into a `McpTool`.
- `apps/mac/ffi/gate.m` is the socket, and decides who gets in.
- `apps/mac/src/mcp`: `mcp` is the service, `mcp_session` what each tool does to the session, and `mcp_edit` what those do that change what is there. The edits themselves are in `packages/session` (`note_edit`, `song_clips`, `bars`), and work on a copy: an edit happens whole or not at all. Every change goes through `carry_out` in `apps/mac/src/compose/door.blood`, and so through the messages a click would send.

It speaks revision 2026-07-28 of MCP, which has no handshake, and the older 2025-11-25, 2025-06-18 and 2024-11-05, which have one. Batches are refused.

## Who gets in

- There is no network port. The socket is `~/Library/Application Support/CrimSound/mcp/gate.sock`, and is there only while the app runs.
- Its folder is the user's own, mode 0700. If it is a link or belongs to somebody else, the server does not start. The socket has mode 0600.
- Of every connection the system is asked which user's it is (`getpeereid`). One of another user is closed before a byte of it is read. The helper checks the app in the same way.
- A socket left behind by a crash is removed only if it is a socket of this user and nobody answers there. The folder is locked meanwhile, so of two CrimSounds only one has the server.
- Any program that you run yourself can get in. There is no password: such a program could read your files anyway.

| Limit | |
|---|---|
| Connections at a time | 8 |
| A line | 262144 bytes; a longer one ends the connection |
| Lines of one connection that wait | 64; more end the connection |
| Until the first line | 10 seconds |
| Answers that nobody reads | 4 MiB, then the connection ends |
| Calls carried out at one tick of the app | 8, and none while you drag something |
| Notes told at once | 3000 |

What a program says first is `{"v":1,"hello":"crimsound-mcp","work":""}`, and the answer `{"v":1,"ok":true}`. After that each line is an MCP message. `work` is empty, or the token of a request, for a program that Compose has started itself. The helper takes it from `CRIMSOUND_MCP_WORK`.

## Programs that Compose starts

With **Let it work step by step** on, Compose gives such a program these tools: see [compose.md](compose.md#step-by-step). Its connection differs from others:

- It is let in only with the token of the request that is in flight. The token is 32 random letters, new each time a program is started. It goes to the program in its environment, not among its arguments, and is never logged. Any other token is refused.
- Once the request is over, cancelled ones too, the token is worth nothing and the connection is closed, even if the program lives on.
- All it changes is the request's step of undo, called "Compose". `begin_step` changes nothing about that, and `undo` takes back only what was changed for the request, never a step of the person's.
- `play` waits until the request is done, and then new music plays only if the person wants that: see [compose.md](compose.md#when-it-is-done).

## Tools

| Tool | |
|---|---|
| `get_project` | Tempo, time signature, key, chord track, sections, markers, loop, transport, and every track with its sound, level, effects and bars. No notes |
| `get_notes` | A MIDI track's notes in a range of bars, beats and pitches, and the chords they make |
| `describe` | What a part is like, without its notes: how many, how high and loud, its rhythm, key, chords or drums, and which bars repeat |
| `get_clips` | The clips of a track or of all, by number: place, length, and an audio clip's name, gain, fades and warp |
| `get_automation` | A track's lanes and their points, in the units `write_automation` takes |
| `analyze` | What some bars sound like, in numbers and words: see [below](#what-analyze-tells) |
| `rough_mix` | Levels, places, EQ, low cuts and sends for the whole song by the role of each track, checked by listening, and with `master_lufs` the limiter driven to a loudness. It leaves faders alone that somebody has moved since the last one: see [Mixing](compose.md#mixing). Answers when it is done, which may take a minute |
| `guide_track` | Makes or renews an audio track on which a voice counts in and says each section's name a bar before it: see [A guide track](compose.md#a-guide-track) |
| `get_changes` | What the person has changed since the program last asked: tracks, bars, levels, effects, tempo, time signature, key, chords, sections and markers |
| `edit_notes` | Changes some notes and leaves the rest: chosen by bars, beats, pitch, voice or drum, and then transposed, shifted, quantized, humanized, made louder or longer, muted, deleted, or with new ones beside them |
| `edit_clips` | Moves, copies, splits, trims, repeats, mutes and deletes clips, and sets an audio clip's gain and fades |
| `edit_bars` | Copies, moves, inserts and deletes whole bars, on all tracks or some. On all, sections and markers go along, and a copied section gets the next number |
| `edit_tracks` | Adds, renames, moves, removes, colours and groups tracks, and adds a return |
| `write_music` | A plan, the same as Compose's: parts with notes, chords or drums, [how they are played](compose.md#how-a-part-is-played), tempo, time signature, key and chord track, sections, transitions, tracks to remove. A part can go into a section by its name |
| `set_chords` | The key of the song, and chords on its chord track. Parts that [follow the chords](compose.md#key-and-chords) play the new ones at once |
| `set_mixer` | Level, pan, mute, solo |
| `list_settings`, `set_setting` | Effects, what a compressor or a gate listens to, sends, the built-in instrument, a kit's drums, the master's limiter |
| `find_sound` | Searches the presets of the built-in instruments, the EQ and the amp, the track templates, and the files of the folders that the person has added to the browser: by name, kind, tempo and key. It answers with names, and with the path of a file from the name of its folder on, never with where that folder is. Nothing outside those folders is searched |
| `write_automation` | Points for a track's level, its pan, or any setting of `list_settings` with a number, but for the limiter's and a kit's single drums |
| `play`, `stop`, `locate`, `loop` | |
| `undo` | Takes back the last step, whoever made it |
| `begin_step` | What follows is a new step of undo |

Tracks go by name, or by place as `#2`. If two have the same name, only the place will do. A group goes by its name, for its level, effects and automation, and where tracks are asked for it stands for all it has. Bars and beats count from 1. A beat is the lower number of the bar's time signature: 6/8 has six, and a beat that the bar does not have is refused. The beats of notes are quarter notes, whatever the signature, and count from 0 at the first bar asked for, as in a plan.

Of a clip that repeats, a change of only some rounds writes it out as plain notes, and the answer says so. A clip grows for a note that leaves it, but never over another clip. Muting an audio clip sets its gain to -60 dB, and unmuting to 0 dB.

`get_changes` compares with the project as it was when the program last called `get_project` or `get_changes`, or last changed something itself, so its own changes are not in it. A tool that changes something says when there is news. Two changes of the person in one bar between two calls are told as one.

All that one connection changes is a single step of undo called "AI Edit", until the program calls `begin_step`, a minute passes without a change, or you change something yourself.

A call is refused, with the reason in words, while you record, while the lyrics editor is open, while CrimSound exports, listens to the mix or asks you something about the project, and for changes also while automation is being recorded. Looking is always possible. So is a change to a track, or in the bars of a section, that the person has locked: `get_project` says which are, and gives their brief and rules for the song.

Calls are only answered between two of the app's ticks, so nothing may keep the app from them. Questions that macOS draws are sheets, shown with `app_ask` and `app_ask_file` in `apps/mac/ffi/shell.m`, and never `runModal`, which returns only once it is answered. Those about installing or choosing a voice, and notices, do not stand in the way of a change. If a call is not answered in time, the helper closes the connection, and the app drops what it had not read: it is not carried out later.

## What `analyze` tells

The bars are rendered offline by `packages/engine/ffi/bounce.m`, as for an export, but into no file: every 100 ms of a strip become one `SoundBlock` of `packages/dsp/analysis.blood`, and those become text. This is all that is sent:

- for the master, and for each track, group or return that was named, or all that can be heard: loudness (integrated, and the loudest 3 seconds), true peak, crest factor, samples over full scale, how alike both sides are, what is lost in mono, the level in ten octave bands, the bars in which it is silent, and, if it sounds one note at a time, its range and key;
- the master's loudness in each bar, or in every few of a long stretch;
- the tempo of the recordings on audio tracks;
- what stands out, in words: peaks and clipping, tracks that are loud in the same band at the same time, and a mix without lows, highs or changes. **Mix Check** in the mixer shows the person the same lines.

There is one engine, so nothing can play or be changed meanwhile, and CrimSound shows that it listens, with a button to stop it. The call is refused while the project plays or records, while an export or another `analyze` runs, and while plugins load. It takes at most 128 bars and 6 minutes of music. The answer comes when the bars have been rendered, for which the helper waits 3 minutes instead of 30 seconds.

## What is left out, on purpose

Recording and arming, exporting, opening, saving, files, importing audio, and plugins with their settings. `find_sound` tells the names of files, and there is no tool that opens one: to use it, the person drags it out of the browser. It does not tell of plugin presets. `McpTool` has no case for any of them, and a test makes sure that no tool comes out as `RemoteCommand.Record`.

## Trying it

```sh
make mcp
printf '%s\n' '{"jsonrpc":"2.0","id":1,"method":"tools/list"}' | build/crimsound-mcp
make test-gate     # the socket: modes, users, limits, hostile input
```

`CRIMSOUND_MCP_SOCKET` names another socket. An app started with another home (`CFFIXED_USER_HOME`) has its socket there, and the helper looks there too if it has the same. A socket's path may have 103 bytes at most.
