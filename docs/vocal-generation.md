# Local vocals in CrimSound (Mac Labs)

Turn on **Settings > Labs > Local vocals**. The first time, CrimSound asks whether to install what it needs. Choose **Install** and keep working: a small window shows the progress and says when it is ready. If you choose **Not Now**, **Set Up...** stays beside the switch, and CrimSound asks again when you render a vocal. Then choose **File > Render Local Vocal…**.

Setup downloads about 1 GB: [Warble](https://github.com/erz0r/warble), [CHiAKi](https://huggingface.co/chiakic/chiaki-diffsinger), a [ContentVec encoder](https://huggingface.co/ozada/onnx_rvc), and a Python of its own. All of it goes into `~/Library/Application Support/CrimSound/Vocals`, about 1.5 GB. Delete that folder to remove it, with your renders. It needs neither Homebrew nor Xcode. After a failure, **Try Again** goes on from the voice files that are already there, and `setup.log` in that folder says what went wrong. Rendering runs locally in a separate process. No recording or lyrics need to be uploaded.

- With a MIDI clip selected, enter one English syllable per note, with spaces between words and hyphens inside them, as in `to-mor-row`. Use `+` for a held vowel, or leave the field empty for “la”. Try “let the light come through” on five notes. Use a single melody up to 30 seconds, with 1–128 non-overlapping notes of at least 50 ms each. Leave a little space before the first note for consonants.
- **Voice** chooses who sings. CHiAKi has six ways to sound: natural, soft and breathy, powerful, bright, deep, and a baritone that sings an octave lower. CrimSound remembers the choice, and **Apply & Sing** in the lyrics editor has the same list.
- **Add a Voice…** at the end of that list takes the unpacked folder of another [DiffSinger](https://github.com/openvpi/DiffSinger) singer that knows English, with its own modes, or a trusted, authorized RVC v2 ONNX voice, which converts what CHiAKi sings. Use a single-speaker pitch-aware export at 32, 40 or 48 kHz. This preview uses speaker 0 without a retrieval index. It cannot train voices or load PyTorch checkpoints. Added voices are copied to `Vocals/bank` and `Vocals/voices`: remove one there.
- To convert a recording, select its audio clip (0.2–30 seconds, one take): the result lands at the same place in the song. With nothing selected, choose a dry mono or stereo WAV, which goes to the playhead.
- Reopen the command to cancel a running render. The result appears on an audio track right below the melody’s and named after it, such as “Vocal 1 (sung)”, at the clip’s start and in time with the song. Rendering over a vocal that is already there makes another track, so mute the one you do not want. One Undo removes the result.
- The vocal waits while you record, export, drag, edit lyrics or await an answer from Compose. If you open another project before it is done, it is not added there. If the tempo changes meanwhile, the vocal still comes and CrimSound says to render it again.
- The melody’s own instrument goes on playing: mute its track to hear the vocal alone. The project keeps its own copy of the audio when the lab is turned off. Remove unwanted renders and logs under `Vocals/Renders` manually.

For published work, [CHiAKi’s terms](https://huggingface.co/chiakic/chiaki-diffsinger#terms-of-use-summary) require “Vocal: CHiAKi (DiffSinger)” or “Guide Vocal: CHiAKi (DiffSinger)” after conversion. Check the target voice’s terms separately.

## Research and alternatives

Start with a dry solo vocal if you have one. Voice conversion changes the singer’s tone while following the guide’s words, pitch and phrasing. If you have only MIDI and lyrics, synthesize the guide first. The following are other ways to prepare voices and guides. Hosted account access remains untested.

## From notes and lyrics to a guide

1. In [OpenUtau](https://github.com/openutau/OpenUtau), import a single melody line, check the tempo and assign syllables to notes. Check sustained vowels across several notes and listen for misplaced consonants. Render harmonies separately.
2. Choose a DiffSinger voicebank for the language and its recommended phonemizer, which turns lyrics into speech sounds. Install the required vocoder, which produces the waveform. [OpenUtau’s DiffSinger guide](https://github.com/openutau/OpenUtau/wiki/DiffSinger-support) describes Core ML on macOS. Export a dry WAV with the leading silence intact.
3. This is **inference** with an existing singer. To sing directly in your own voice, you would need a personal DiffSinger bank. [Training one](https://github.com/openvpi/DiffSinger/blob/main/docs/BestPractices.md) requires preparing singing recordings with timed phoneme labels and score information. For a first trial, convert the guide instead, provided the bank permits that use.

## Local conversion on Apple silicon

[Retrieval-based Voice Conversion (RVC)](https://github.com/RVC-Project/Retrieval-based-Voice-Conversion-WebUI) has a [community Mac fork](https://github.com/NevilPatel01/RVC-WebUI-MacOS) documenting both steps. Test them separately on the target Mac before promising speed or GPU support.

- **Train once.** Record your own isolated voice without backing, doubles, reverb or tuning. The fork suggests at least ten minutes of low-noise speech. For singing, include the registers and vowels you expect to use. Train a pitch-aware model and keep its checkpoint and retrieval index private.
- **Convert each take.** Load the model and index, supply the guide WAV and start with zero pitch shift. Compare a short phrase against the guide for octave jumps, blurred consonants and changes in timing. Fix phrasing in the guide before retrying.

## Hosted conversion with Kits AI

Train a custom voice in Kits first. Its [dataset guide](https://docs.kits.ai/train/high-quality-datasets) recommends 30–60 minutes of varied clean audio. Check that the account’s [model list](https://docs.kits.ai/api-reference/api-endpoints/voice-model-api/fetch-voice-models) exposes that specific voice before uploading a guide. The [public API index](https://docs.kits.ai/llms.txt) documents conversion and model lookup. I found no public endpoint for training a clone from recordings.

With explicit upload consent, [submit the solo file and voiceModelId](https://docs.kits.ai/api-reference/introduction/quick-start) using a bearer token, then [poll by job ID](https://docs.kits.ai/api-reference/api-endpoints/voice-conversion-api/fetch-conversion-by-id) and download the completed audio. Training recordings and subsequent guides both leave the Mac. Check plan limits and retention before use.

[Kits’ terms](https://www.kits.ai/terms-of-service) grant personal and commercial use of custom-model output and assign ownership of the custom model to Kits. For local tools, RVC and OpenUtau use MIT licenses and [OpenVPI DiffSinger](https://github.com/openvpi/DiffSinger) uses Apache 2.0. Check weights, voicebank, vocoder and guide rights separately, including permission for conversion, commercial release and redistribution.

For either route, import the result as a new take at the guide’s original start. Keep the guide, check sync at both ends and add effects after conversion.

## Sing from the lyrics editor

Enable **Local vocals** as well as [Songwriting](compose.md#songwriting-on-mac). Select the melody and open **Song > Edit…** in the Compose bar.

- Type or paste plain text. Put headings such as `[Verse 1]` and `[Chorus]` on separate lines. Split a word such as `day-light` with a hyphen, or type a separate `+` to carry a vowel onto another note. Each unsplit word occupies one note. The singer looks a split word up as a whole, so `mem-o-ries` sounds like “memories” and not like three words: use hyphens, not spaces, inside a word. A word is sung through any rest between its syllables.
- Click a note to select its syllable. Drag up or down to change pitch, sideways to move on a quarter-beat grid, or drag the right edge to change duration. Shorten a note to leave a rest. Bar and beat numbers start at the clip edge. Text edits reuse existing notes in order and keep matching beginnings and endings where possible. If inserted syllables need more room, later notes move forward.
- **Apply** updates the project. To hear the words, highlight a phrase or leave the cursor in a section and choose **Apply & Sing**. The first syllable must start a sound. This saves the edit to the open session and runs the local singer. Use File > Save to keep the project on disk.
- Long selections render as separate WAVs in order, each up to 30 seconds or 128 notes. Holds stay with their syllable. A single syllable with all its holds must fit one render. Each note must last at least 50 ms. When the last one is done, all go on one audio track, each at its own place in the song. If one fails, those before it are still added. The credit requirements above still apply.
