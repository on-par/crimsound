# The MCP server

With **Settings > Labs > MCP server** on, AI programs that you run on this Mac (Claude Code, Codex, OpenCode, Copilot, or any other that speaks the [Model Context Protocol](https://modelcontextprotocol.io)) can read and change the project that is open in CrimSound. It is off at first. Off, nothing listens.

What such a program reads goes to the AI behind it: track names, notes, settings, tempo. Never audio, and never the project's folder.

## Adding it to an AI program

**Settings > Labs > MCP server > Set Up...** has the text to copy, with the helper's real path in it:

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
- `apps/mac/src/mcp`: `mcp` is the service, `mcp_session` what each tool does to the session. Every change goes through `carry_out` in `apps/mac/src/compose/door.blood`, and so through the messages a click would send.

It speaks revision 2026-07-28 of MCP, which has no handshake, and the older 2025-11-25, 2025-06-18 and 2024-11-05, which have one. Batches are refused.

## Who gets in

- There is no network port. The socket is `~/Library/Application Support/CrimSound/mcp/gate.sock`, and is there only while the switch is on and the app runs.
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
| `get_project` | Tempo, loop, transport, and every track with its sound, level, effects and bars. No notes |
| `get_notes` | A MIDI track's notes in a range of bars, and the chords they make |
| `write_music` | A plan, the same as Compose's: parts with notes, chords or drums, tempo, tracks to remove |
| `set_mixer` | Level, pan, mute, solo |
| `list_settings`, `set_setting` | Effects, sends, the built-in instrument, a kit's drums, the master's limiter |
| `write_automation` | Points for a track's level or pan |
| `play`, `stop`, `locate`, `loop` | |
| `undo` | Takes back the last step, whoever made it |
| `begin_step` | What follows is a new step of undo |

Tracks go by name, or by place as `#2`. If two have the same name, only the place will do. A group goes by its name, for its level, effects and automation; grouping itself is left to the person. Bars and beats count from 1.

All that one connection changes is a single step of undo called "AI Edit", until the program calls `begin_step`, a minute passes without a change, or you change something yourself.

A call is refused, with the reason in words, while you record, while CrimSound exports or asks you something, and for changes also while automation is being recorded. Looking is always possible.

## What is left out, on purpose

Recording and arming, exporting, opening, saving, files, importing audio, and plugins with their settings. `McpTool` has no case for any of them, and a test makes sure that no tool comes out as `RemoteCommand.Record`.

## Trying it

```sh
make mcp
printf '%s\n' '{"jsonrpc":"2.0","id":1,"method":"tools/list"}' | build/crimsound-mcp
make test-gate     # the socket: modes, users, limits, hostile input
```

`CRIMSOUND_MCP_SOCKET` names another socket. An app started with another home (`CFFIXED_USER_HOME`) has its socket there, and the helper looks there too if it has the same. A socket's path may have 103 bytes at most.
