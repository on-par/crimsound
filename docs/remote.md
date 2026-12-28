# Remote control

A device on the local network can control CrimSound once it is paired. This is off until the user turns it on. The parts:

| Where | What |
|---|---|
| `packages/remote` | The messages, checked. Pure, and for both ends |
| `apps/mac/ffi/remote.m` | Bonjour, TLS, keys, connections. Knows nothing of what the messages say |
| `apps/mac/src/remote` | The settings page and the service. `remote_session.blood` alone turns commands into ordinary messages and the session into state |
| `packages/remote-link` | The other end of the connection: finds Macs, pairs, keeps the keys. For the two below |
| `apps/ios/src/remote` | The iPhone app's Remote page |
| `apps/ios/src/compose` | The iPhone app's Compose page |
| `apps/remote-client` | A client for the terminal |

## Who gets in

Everything is encrypted and authenticated by TLS 1.2 from Network.framework, with a pre-shared key and a fresh key exchange (`TLS_ECDHE_PSK_WITH_CHACHA20_POLY1305_SHA256`): a recording of the traffic stays unreadable even if a key gets out later. There is no cryptography of our own. Without a key the handshake fails, so no message is read or sent. Network.framework also offers suites without the fresh key exchange and cannot be told not to: whoever agrees on one of those is disconnected before the first message, and `packages/remote-link` does the same. Only devices on the local link can connect. Sessions are never resumed, or a forgotten device could come back.

**Pairing** has a Bonjour service and a port of its own, `_crimsound-pair._tcp`, which exist only while a code is on the screen: for two minutes, five connections or one device, whichever ends first. Closing the settings ends it too. The code is the key, with the identity `crimsound-pairing`. It is 80 random bits, in 16 letters, so that it cannot be found by trying even for someone who gets between the two. Case, spaces and dashes do not matter; O counts as 0, I and L as 1.

1. The device sends `{"v":1,"id":1,"cmd":"pair","name":"Kim's phone"}`.
2. The Mac puts a key for it into the keychain, answers `{"v":1,"news":"paired","id":1}` and hangs up.
3. The key itself is never sent. Both ends derive it from their connection with TLS's exporter (RFC 5705, `sec_protocol_metadata_create_secret`), without a context: 32 bytes for `EXPORTER-crimsound-remote-key`. The device's identity is 16 bytes for `EXPORTER-crimsound-remote-id`, written as 32 lower-case hex digits. Derive them as soon as the connection is ready, and keep them when the answer has come.

**Control** is `_crimsound._tcp`. There the key and identity from pairing count. With no paired device there is no such service. Network.framework does not tell a server which of its keys was used, so forgetting one device disconnects all of them; the others can connect again at once.

What this does not cover: the identity is a random number, but it is sent in the clear and stays the same. Anyone on the network can see that a Mac offers the service, and under which name, and can use up a code's five connections, so that a new one is needed. A paired device is trusted: it can start a recording, which may open the microphone.

## Messages

Each is its length in four bytes, the highest first, and then one JSON object in UTF-8. At most 40960 bytes go to the Mac and 65536 to the device; whoever announces more is disconnected. `v` is the version, 1. Fields that are not known are ignored. A higher version is refused, whatever else is in the message.

**To the Mac.** `id` is the sender's number for it, and comes back with the answer. Tracks go by the `id` in the state.

| `cmd` | Fields | |
|---|---|---|
| `play`, `stop`, `undo` | | |
| `record` | | Starts a take, or ends the one that runs |
| `locate` | `frame`, or `bar` | `frame` at 48 kHz whatever the project's rate, as `position` in the meters is, so a device need not know that rate. `bar` from 0. Never both. The Mac knows where its bars begin |
| `loop` | `on`, and `from` and `to` or neither | Whole bars from 0, `to` exclusive |
| `tempo` | `bpm` | 40 to 240 |
| `arm`, `mute`, `solo` | `track`, `on` | |
| `fader` | `track`, or 0 for the master, `db` | -60, which is silence, to 6 |
| `pan` | `track`, `pan` | -1 to 1 |
| `release` | | The fader or pan was let go |
| `ping` | | Does nothing, and is answered even while the Mac is busy: whoever hears nothing can ask whether the Mac is still there |

Requests in words are for Compose, and only `packages/remote/words.blood` reads them. Whoever is paired may send them: each request uses the person's AI plan or key.

| `cmd` | Fields | |
|---|---|---|
| `compose` | `req`, `text` | `text` is at most 16000 bytes, and loses its control characters |
| `compose_cancel` | `req` | |
| `compose_new` | | A new conversation |
| `compose_pick` | `req`, `version` | One of the versions a request offered, from 1 to 3 |

`req` is the device's own name for a request: 8 to 32 of `a-z`, `0-9` and `-`, never used twice. It should not begin with `mac-`, as the names of the Mac's own requests in the log do. The device may send a `compose` again with the same `req` until it has an answer or sees the `req` in the state's log. The Mac does not run it twice: it answers as if it had just taken it, even if it would refuse a new one by then, and even if the log no longer has it. A request that was refused has not been taken, and may be sent again. All of this is in the Mac's memory: if the app quits, a request in flight is lost, the log is empty, and the device may send it again.

What was asked for goes on when the connection is lost. After the next one the state says how it went. `compose_cancel` for a request that is over already is carried out, and changes nothing; for one the Mac never got it is `failed`. During a drag with the mouse at the Mac, a `compose` or `compose_pick` is `busy`.

There is nothing else: no files, no projects, no plugins. The Mac's own rules hold, as if someone had clicked there.

**From the Mac**, told apart by `news`:

- `state`: everything, whenever anything in it changes: `project`, `playing`, `recording`, `bpm`, `signature` (such as `6/8`), `loop_on`, `loop_from`, `loop_to`, `punch_on`, `punch_from`, `punch_to` (the bars that a take keeps), `undo` (what the button would say, or empty), `master_db`, and `tracks` with `id`, `name`, `kind`, `db`, `pan`, `mute`, `solo`, `arm`, `color` (0xRRGGBB as a number). Also `compose`: `ready` (a model is set up), `who` (the program's or service's name), `busy` (the `req` being worked on, or empty), `listen` (for how many minutes it may be listened to, 0 for no limit), `brief` (what the person has written about the song, with its rules, cut to 300 characters; the iPhone shows it over the conversation) and `log`, the last 12 requests with `req`, `said`, `stage` (`asking`, `again`, `done`, `question`, `failed` or `cancelled`), `reply`, `changed`, `versions`, `picked` and `fresh` (a new conversation begins). `said` and `reply` are cut to 300 characters, `changed` to 200.

  A device gets the words of the conversation, also what was said at the Mac itself, and never how it was done: no plan, no notes, no model's name, no key, nothing of an account, no path. What a provider says when it fails may hold any of these, so a device gets `reply` in general words then, and the Mac's bar has the rest. `apps/mac/src/remote/remote_compose.blood` sees to that, and its tests prove it.
- `meters`: `position`, `bar` and `beat` there, both from 1, and `meters` with `id` (0 for the master), `l` and `r`, about 15 times a second while they move. A device that is slow gets fewer, never old ones.
- `answer`: `id`, and `why`, which is empty if the command was carried out, or `malformed`, `too long`, `version`, `unknown command`, `value`, `track`, `recording` (not during one), `busy` (the Mac asks something, or exports) or `failed`. For requests in words also `no model` (its program is missing, or nobody is signed in) or `working` (on the last one). There an empty `why` means taken, not done: what comes of it is in the state.

## The iPhone's side

- What is on the screen is the Mac's `state`, never what was asked for. While a finger holds a fader, an amber outline shows where the finger is, and the cap stays where the Mac has it. Commands of a drag go out one at a time, the next one after the answer, so that a slow network makes the fader coarser and not late. A refused command changes nothing and says why.
- After 1.5 seconds without news it sends a `ping`. Without news for 2.5 seconds, it hides every control and says that there is no answer. After 8 it hangs up and connects again.
- It connects by itself to a paired Mac, also after the network or the Mac was away, until **Leave**. When a Mac refuses its key three times in a row, it stops and says that it has to be paired again.
- In the background it hangs up, and it connects again afterwards: iOS stops the app there, or while the iPhone plays a project, lets it go on without anyone to see the Mac. A take goes on without it.
- It resolves the Mac's Bonjour name and connects to the address: a connection to the name itself goes on looking after TLS has failed, and never says that the key was refused.
- Its keys are in the iPhone's keychain, for this device alone and only while it is unlocked, one for each Mac by its name.

**Compose** sends requests in words to the Mac it is connected to, and shows what the Mac's `log` says of them. The iPhone composes nothing itself. The last request, once it is `done` with something in `changed`, is marked green as a finished composition.

- It checks what is missing in this order, and says the first thing that is: a paired Mac, a connection, `ready`. Until nothing is missing it sends nothing, and keeps the words in the field.
- One request is under way at a time. It has a `req` of its own, `ph-` with the time, a random number and a count, and it keeps that name until it is over: after 3 seconds without an answer, and after a new connection, it goes out again under the same name, unless the Mac took it or the `log` has it. The Mac carries out a name once. So a lost connection neither loses a request nor runs it twice. Only the answer to the last try counts.
- A refused request, and one that was taken but is in no `log`, puts its words back into the field. The iPhone keeps nothing of a request that is over, beyond the `log` the Mac sends. It goes to no other Mac than the one it was meant for.
- A question from the Mac is answered by the next request. Versions are chosen with `compose_pick`, on the last exchange only, and only on one a device began: the Mac's own start with `mac-`.
- **Hold to Talk** listens while it is held, or from one tap to the next. Only the iPhone recognises the words: `apps/ios/host/speech.m` asks for recognition on the device, and does not listen at all where there is none for the language. No audio is stored or sent, and the Mac gets text only. What is heard goes into the field, where it can be changed, and is sent with **Send**. If the iPhone may not or cannot listen, it says why, and typing still works.
- While it listens, the iPhone's own playing stops. In the background it stops listening.

## Trying it

```sh
make remote-client
build/remote-client pair "0123 4567 89AB CDEF" "Terminal"
build/remote-client run "play; slide 1 0 -20 2; wait 1; undo; stop"
build/remote-client watch 30
build/remote-client knock     # what has to be refused
build/remote-client forget
```

With **No model** chosen so that nothing is spent, this shows one request done, one new track, and one undo that takes it back:

```sh
build/remote-client run "compose play Am F C G on strings; wait 2; compose-again; reconnect; compose-again; wait 2; undo; wait 1"
```

`compose-cancel`, `compose-new` and `pick 2` do what they say to the last request.

`CRIMSOUND_REMOTE_LOCAL=1` in the app's environment keeps the service to this Mac and gives it a neutral name. `REMOTE_CLIENT=2` makes the client another device. The simulator shares the Mac's network, so the iPhone app finds the Mac there too.
