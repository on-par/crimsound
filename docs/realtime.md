# Code on the audio thread

The system's audio thread calls C, which mixes and calls the Blood functions that `apps/mac/src/engine/roots.blood` names, and for the iPhone `apps/ios/src/player/roots.blood`: `daw_synth_render` per MIDI track, `daw_dsp_strip` and `daw_dsp_pitch` per strip, and for automation `daw_auto_at` and `daw_auto_value`. They run on the audio thread, so code they reach must not allocate, lock, use a service or trap. C code there reports problems with `daw_note`, never `daw_log`: the UI thread prints them on its next poll. Clips, notes and automation reach the audio thread as immutable lists behind one atomic pointer each, freed once two blocks have begun without them.

The mix is worked out by several threads, `packages/engine/ffi/pool.m`. The audio thread hands out the tracks, then the groups and then the returns, takes its share of them, and goes on when all are done. Its helpers are realtime threads in the device's workgroup, and all that is said here holds for them too. `buses.c` splits a strip into `work_*`, which run beside each other and may write only what is that strip's own, and `mix_*`, which the audio thread runs one after the other, always in the same order. Whatever strips share, such as the sums, belongs into the second, or a mix would sound different on another number of cores: `apps/ios/src/player/cores_tests.blood` compares exports to the last bit. Something `static` that a source, an effect or a plugin's slot writes needs a place per strip, or per thread: `pool_here` numbers them. A strip that listens to another waits for it. Small sessions stay on the audio thread. An export has helpers of its own, which are ordinary threads.

`make bench` prints how much of real time a session of 64 full tracks takes, by the number of cores. It opens no window and no device.

The audio of the one strip whose EQ is on the screen, before and after it, goes into a ring of atomic floats that the UI thread reads and analyses. Nothing waits for it: a picture that was overwritten while it was read is wrong for a frame.

A plugin leaves its slot through one atomic pointer and is destroyed only after the audio thread has finished a block begun without it. A plugin that is missing or refuses its saved state keeps its slot and that state, so saving again loses nothing.

The engine is in `packages/engine` and knows no device: `ffi/internal.h` declares at its end what the program around it brings, such as an output that calls `engine_render`, and the plugins, inputs and monitoring that a chunk goes through. The functions among them that run on the audio thread keep to the same rules.

The structs that cross over are written twice, in `packages/engine/engine.blood` or `packages/dsp` and in `packages/engine/ffi/daw_audio.h` or `internal.h`. Those that only the Mac has are in `apps/mac/src/engine/audio.blood` and `apps/mac/ffi/daw_mac.h`. Change both. `engine_sizes` in `engine.blood` tells the C side how large the opaque ones are.
