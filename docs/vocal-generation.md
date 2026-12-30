# Local vocals in CrimSound (Mac)

Choose **Set Up...** under **Settings > General > Local vocals**. CrimSound asks before it installs what it needs. Choose **Install** and keep working: a small window shows the progress and says when it is ready. If you choose **Not Now**, CrimSound asks again when you press **Sing**.

Setup downloads about 1 GB: [Warble](https://github.com/erz0r/warble), [CHiAKi](https://huggingface.co/chiakic/chiaki-diffsinger), a [ContentVec encoder](https://huggingface.co/ozada/onnx_rvc), and a Python of its own. All of it goes into `~/Library/Application Support/CrimSound/Vocals`, about 1.5 GB. Delete that folder to remove it, with your renders. It needs neither Homebrew nor Xcode. After a failure, **Try Again** goes on from the voice files that are already there, and `setup.log` in that folder says what went wrong. Rendering runs locally in a separate process. No recording or lyrics need to be uploaded.

- **Sing**, in the Compose bar with **Vocals** on and on the page of a song's outline, sings all words of the song. **File > Sing or Convert Vocals…** sings the selected clip. If that is a melody without words, the lyrics editor opens for it.
- What is sung goes on an audio track right below the melody’s and named after it, such as “Vocal (sung)”. Each phrase lies where its notes are, wherever the playhead is, and nothing lies between the sections. The first time, the melody’s own instrument is muted. Singing a section again replaces what was sung there. One Undo takes it back.
- **Voice** in the lyrics editor chooses who sings. CHiAKi has three ways to sound: natural, soft and breathy, and powerful. **Add a Voice…** at the end of that list takes the unpacked folder of another [DiffSinger](https://github.com/openvpi/DiffSinger) singer that knows English, with its own modes, or a trusted, authorized RVC v2 ONNX voice, which converts what CHiAKi sings. Use a single-speaker pitch-aware export at 32, 40 or 48 kHz. This preview uses speaker 0 without a retrieval index. It cannot train voices or load PyTorch checkpoints. Added voices are copied to `Vocals/bank` and `Vocals/voices`: remove one there.
- For a low male voice, add the singer Lem and choose **Lem: Quoll (male, low)**. If half of the vocal lies above middle C, all of it is sung an octave lower. A singer without a pitch model of its own, such as Lem, gets glides and vibrato by rule. Without them every note is dead straight and sounds like a robot.
- To convert a recording, select its audio clip (0.2–30 seconds, one take): the result lands at the same place in the song. With nothing selected and nothing to sing, choose a dry mono or stereo WAV, which goes to the playhead.
- Press **Sing** again to cancel a running render.
- The vocal waits while you record, export, drag, edit lyrics or await an answer from Compose. If you open another project before it is done, it is not added there. If the tempo changes meanwhile, the vocal still comes and CrimSound says to render it again.
- The project keeps its own copy of the audio. Remove unwanted renders and logs under `Vocals/Renders` manually.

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

Turn on **Vocals** in the Compose bar and press **Lyrics…**. The editor opens the whole vocal, under a heading for each section. If nothing is sung yet, it opens with the headings of the sections that usually are, such as verses and choruses, or with the melody that is selected.

For a second voice, write its melody on a track of its own, select the clip and press **Lyrics…**: the editor opens that melody, and the first voice keeps its words. To open the whole vocal instead, click its track. With several voices that have words, **Lyrics…**, **Sing** in the Compose bar and requests for vocals are about the selected track. The editor's title says which track the words are for.

- Type or paste plain text. Words under a heading such as `[Verse 1]`, on a line of its own, go to the section of that name, the second `[Chorus]` to the second chorus. Each new line gets a bar of its own. Split a word such as `day-light` with a hyphen, or type a separate `+` to carry a vowel onto another note. Each unsplit word occupies one note. The singer looks a split word up as a whole, so `mem-o-ries` sounds like “memories” and not like three words: use hyphens, not spaces, inside a word. A word is sung through any rest between its syllables.
- Click a note to select its syllable. Drag up or down to change pitch, sideways to move on a quarter-beat grid, or drag the right edge to change duration. Shorten a note to leave a rest. Bars are those of the song, and its sections stand below the notes. Text edits reuse existing notes in order and keep matching beginnings and endings where possible. If inserted syllables need more room, later notes move forward.
- **Apply & Sing** saves the edit to the open session and has all of it sung. Highlight words to have only their sections sung. **Apply** saves without singing. Use File > Save to keep the project on disk.
- Long sections render in pieces of up to 30 seconds or 128 notes, cut where there is a breath. A single syllable with all its holds must fit one piece. Each note must last at least 50 ms. If one piece fails, those before it are still added. All of a render is made equally loud together, so a soft line stays softer. The credit requirements above still apply.
