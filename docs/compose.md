# Composing by words

Words become a plan, and a plan becomes notes. A model never touches the session: it answers with a small JSON object, which is checked, and only then applied, as one step of undo. It is off until the user turns it on under **Settings > Labs**. The parts:

| Where | What |
|---|---|
| `packages/compose` | What a model is told (`prompt`), who can be asked and how (`provider`, and `program` for programs as descriptions), the plan and its checks (`plan`), chords, styles and voice leading (`theory`, `style`), phrases that need no model (`phrase`), and a plan into a `Session` (`perform`) |
| `apps/mac/ffi/ask.m` | Starts a program or posts to a service, with a time limit. The keys, in the keychain |
| `apps/mac/ffi/speech.m` | Speech to text, on this Mac only |
| `apps/mac/src/compose` | The bar, the page in the settings, and waiting for all of these |

## The way of a request

1. Speech or typing gives text.
2. `read_act` takes what is certain, such as "play" or "mute the bass". With **No model**, `read_phrase` takes the rest.
3. Anything else goes to the provider: `compose_rules`, and `compose_request` with the tracks, tempo and notes there are and the last turns.
4. `read_plan` reads the answer. If it is no plan, the reason is sent back once.
5. `apply_plan` puts it on the timeline.

## A plan

```json
{"say": "Dusty chords over a lazy beat.", "tempo": 84, "tempos": [{"bar": 9, "bpm": 100}], "parts": [
  {"track": "Keys", "instrument": "Electric Keys", "bar": 1, "bars": 4, "repeat": 2, "chords": "Dm9 | Bbmaj7 | Gm7 | A7", "style": "sustained"},
  {"track": "Lead", "bar": 5, "bars": 1, "notes": "D5 0 1.5 90; F5 1.5 .5 84; A4+C5 2 2 96"},
  {"track": "Drums", "instrument": "Studio Kit", "bars": 1, "repeat": 8, "swing": 0.3, "drums": [{"hit": "kick", "steps": "X.....x...x....."}]}
]}
```

`compose_rules` in `prompt.blood` describes every field to the model, and `plan.blood` holds the limits. A field that is new belongs in both. Chords and styles are there so that a model can be short: the app chooses the notes.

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
| `tool_args`, `tool_env` | Instead of `args`, and besides `env`, when it works through the MCP server. `{mcp_config}`, `{helper}` and `{token}` are replaced too. Without them it writes plans only |
| `sign_in`, `account` | Shown, never run |
| `tried` | Whether it has answered somebody. If not, the page says "Untried" |

A file with a field that means nothing, or a letter that cannot be seen, is refused, and the page says why.

**Nothing of a user's own program is started, not even to check its sign-in, before they have agreed.** The page shows its whole path, every argument, what is set and unset, and what goes to its input. What they agree to is the text of the file (`Settings.compose_agreed`), so any change to it asks again. The file is read again before every look and every request, `State.may_run` compares, and `run_provider` in `asking.blood` is the only place that starts a program.

## Which provider is used

Until the user chooses one, or one has been sent a request, the first in the list that is signed in is used. One that cannot say comes last, and a service with a key never by itself. After that it changes only when they say so. If a request fails and the provider turns out to be missing or signed out, the bar says so and offers one that is ready.

**Try** on the page sends a provider "Answer with the word ok." and nothing of the project. Copilot and the services are marked as untried: nobody has had an answer from them yet.

A built-in program is given its text and nothing else: no tools, an empty folder to run in, no shell between. A model that can be talked into something by a track's name can then still only write a plan.

## What is sent, and what is kept

- The provider gets the words, the last six requests with their plans, and the names, tempo and MIDI notes of the project, cut short in a long one. Never audio, a file, a path, or the project's name.
- Programs run as the user and use their own sign-in. The app starts them and does not read their credentials, and of what a sign-in check writes it keeps only whether somebody is signed in. The descriptions of Claude Code and Codex take `ANTHROPIC_API_KEY` and `OPENAI_API_KEY` out of their environment, so that they use the plan and not a key.
- A user's own program gets the same text as the others. What it does with it, only its maker knows.
- Keys are in the login keychain. Blood code never gets one back: it writes `{key}` in a header, and `ask.m` puts it in. Services need HTTPS, except on this Mac, and redirects are not followed.
- Speech recognition is refused if it would leave this Mac.

## Limits

- 4/4 only, as the rest of the app. Tempo changes jump.
- 32 parts a plan, 512 bars a part, 4 minutes for an answer.
- It is one of the labs: `State.lab` says whether it is there, and is the one place for it, if that should ever depend on more than a setting.
