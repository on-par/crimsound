# Code on the audio thread

CoreAudio calls C, which mixes and calls the Blood functions that `apps/mac/src/engine/roots.blood` names: `daw_synth_render` per MIDI track and `daw_dsp_strip` per strip, and for automation `daw_auto_at` and `daw_auto_value`. They run on the audio thread, so code they reach must not allocate, lock, use a service or trap. C code there reports problems with `daw_note`, never `daw_log`: the UI thread prints them on its next poll. Clips, notes and automation reach the audio thread as immutable lists behind one atomic pointer each, freed once two blocks have begun without them.

A plugin leaves its slot through one atomic pointer and is destroyed only after the audio thread has finished a block begun without it. A plugin that is missing or refuses its saved state keeps its slot and that state, so saving again loses nothing.

The structs that cross over are written twice, in `apps/mac/src/engine/audio.blood` or `packages/dsp` and in `apps/mac/ffi/daw_audio.h` or `apps/mac/ffi/internal.h`. Change both. `engine_sizes` in `audio.blood` tells the shim how large the opaque ones are.
