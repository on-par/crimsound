# Composing by words

Words become a plan, and a plan becomes notes. A model never touches the session: it answers with a small JSON object, which is checked, and only then applied, as one step of undo. It is off until the user turns it on under **Settings > Labs**. The parts:

| Where | What |
|---|---|
| `packages/compose` | What a model is told (`prompt`), who can be asked and how (`provider`), the plan and its checks (`plan`), chords, styles and voice leading (`theory`, `style`), phrases that need no model (`phrase`), and a plan into a `Session` (`perform`) |
| `apps/mac/ffi/ask.m` | Starts a program or posts to a service, with a time limit. The keys, in the keychain |
| `apps/mac/ffi/speech.m` | Speech to text, on this Mac only, and answers read out |
| `apps/mac/src/compose` | The bar, the page in the settings, and waiting for all of these |

## The way of a request

1. Speech or typing gives text.
2. `read_acts` takes what is certain, such as "play" or "loop bars 1 to 4 and mute the bass". With **No model**, `read_phrase` takes the rest.
3. Anything else goes to the provider: `compose_rules`, and `compose_request` with the tracks, tempo and notes there are and the last turns.
4. `read_plan` reads the answer. If it is no plan, the reason is sent back once.
5. `apply_plan` puts it on the timeline, and then `do_acts` does what the plan's `do` says. Both are one step of undo.

What was asked, what came of it and what it changed is in `Compose.log`, the last 24 exchanges, in memory only. **Log** in the bar shows it.

## A question back

An answer with `ask` changes nothing. The exchange becomes `Stage.Question`, the question stands over the bar, and the next request is the answer, because the model gets the last turns with every request. The bar takes the keyboard if the request was typed. If it was said, it does not, so that V stays the key to talk with.

## Versions

A plan with `versions` offers up to three. The first is written, the others are kept with the exchange. `pick_version` takes the last step back and writes another in its place, so there is always one step. It does so only if the song is as that exchange left it, or as it was before it (`State.pick_way`, by the numbers of the undo steps). Whatever the person has changed since is a step of its own and is never taken back: then nothing is written, and the bar says why. Opening another song ends the offer.

A `mute` or `solo` in `do` belongs to the step and comes with every version. `play` and `loop` happen once.

## What a model can have the app do

`do` is a list of short commands, read by `read_order`: play, stop, go to a bar, loop bars, loop off, mute, unmute, solo, unsolo, and the metronome. Anything else makes the whole plan a bad one. There is no word for recording, undo, saving, opening or exporting, and none should be added. They go through `carry_out`, as a remote control's commands do.

## Answers read out

With `Settings.compose_speak` the app reads its answers out, if they were asked for at the Mac. `State.may_speak` says when: never during a recording, while an input is open (an armed audio track opens one), or while Compose listens. `speech.m` checks the same every 5 ms on a queue of its own and stops, so it also falls silent when the main thread is busy opening an input.

## A plan

```json
{"say": "Dusty chords over a lazy beat.", "tempo": 84, "tempos": [{"bar": 9, "bpm": 100}], "parts": [
  {"track": "Keys", "instrument": "Electric Keys", "bar": 1, "bars": 4, "repeat": 2, "chords": "Dm9 | Bbmaj7 | Gm7 | A7", "style": "sustained"},
  {"track": "Lead", "bar": 5, "bars": 1, "notes": "D5 0 1.5 90; F5 1.5 .5 84; A4+C5 2 2 96"},
  {"track": "Drums", "instrument": "Studio Kit", "bars": 1, "repeat": 8, "swing": 0.3, "drums": [{"hit": "kick", "steps": "X.....x...x....."}]}
]}
```

`compose_rules` in `prompt.blood` describes every field to the model, and `plan.blood` holds the limits. A field that is new belongs in both: a test fails if the rules do not name it. Beside music, a plan may have `"ask": "The verse or the whole song?"`, which stands alone, `"do": ["go to bar 5", "play"]`, and `"versions": [PLAN, PLAN]` in place of music of its own. Chords and styles are there so that a model can be short: the app chooses the notes.

## Adding a provider

Add a row to `providers()` in `provider.blood`. A service that speaks OpenAI's chat format needs nothing else. A program, or a service with a language of its own, also needs a `Wire`, with its arm in `ask_of` (what to start or post) and in `answer_of` (how to find the text). If a program can say whether it is signed in, add that to `sign_in_check` and `signed_in`. `compose_tests.blood` has an answer of each kind.

A program is given its text and nothing else: no tools, an empty folder to run in, no shell between. A model that can be talked into something by a track's name can then still only write a plan.

## What is sent, and what is kept

- The provider gets the words, the last six requests with their plans, and the names, tempo and MIDI notes of the project, cut short in a long one. Never audio, a file, a path, or the project's name.
- Programs run as the user and use their own sign-in. The app starts them and does not read their credentials. It takes `ANTHROPIC_API_KEY` and `OPENAI_API_KEY` out of their environment, so that they use the plan and not a key.
- Keys are in the login keychain. Blood code never gets one back: it writes `{key}` in a header, and `ask.m` puts it in. Services need HTTPS, except on this Mac, and redirects are not followed.
- Speech recognition is refused if it would leave this Mac.

## Limits

- 4/4 only, as the rest of the app. Tempo changes jump.
- 32 parts a plan, 512 bars a part, 4 minutes for an answer.
- It is one of the labs: `State.lab` says whether it is there, and is the one place for it, if that should ever depend on more than a setting.
