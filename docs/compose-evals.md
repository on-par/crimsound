# How well each provider composes

The last run of `evals/compose` for each provider that was tried. `make eval-compose PROVIDER=claude` writes its part here anew: see [compose.md](compose.md#measuring-it).

**Passed** counts answers without anything a program can find wrong: that it is a plan, changes the tracks and bars that were asked for and no others, and keeps to the key, the tempo and the instruments that were named. It says nothing of whether the music is good. **No answer** is a provider that failed or took too long, which does not count against how it composes. Tokens in include what came from a cache. A model that judges its own music likes it: so far it has said yes to everything, so its judgements show nothing yet.

<!-- claude -->
## claude

2026-12-27, on 2c295bb: 72 cases, 3 times each.

| Kind | Passed | Asked again | No answer | Seconds each | Tokens in | Tokens out |
|---|---|---|---|---|---|---|
| played | 9 of 12 | 0 | 0 | 11 | 3992 | 1591 |
| question | 9 of 9 | 0 | 0 | 8 | 4576 | 1060 |
| cannot | 9 of 9 | 0 | 0 | 2 | 4994 | 80 |
| easy | 36 of 36 | 0 | 0 | 3 | 3361 | 280 |
| edit | 36 of 36 | 0 | 0 | 4 | 5098 | 410 |
| follow-up | 30 of 30 | 0 | 0 | 4 | 3917 | 413 |
| hard | 36 of 36 | 0 | 0 | 15 | 4735 | 2406 |
| order | 12 of 12 | 0 | 0 | 2 | 4581 | 158 |
| style | 21 of 21 | 0 | 0 | 13 | 3377 | 1866 |
| tempo | 15 of 15 | 0 | 0 | 5 | 4110 | 589 |
| All | 213 of 216 | 0 | 0 | 7 | 4232 | 940 |

| Case | Kind | Passed | Why not | A model's judgement | Seconds | Tokens in / out |
|---|---|---|---|---|---|---|
| ask-01-which-part | question | 3 of 3 |  |  | 3 | 5791 / 210 |
| ask-02-do-not-ask | question | 3 of 3 |  |  | 9 | 3344 / 1285 |
| ask-03-versions | question | 3 of 3 |  |  | 11 | 4592 / 1686 |
| cannot-01-audio | cannot | 3 of 3 |  |  | 2 | 4601 / 59 |
| cannot-02-waltz | cannot | 3 of 3 |  |  | 3 | 4589 / 121 |
| cannot-03-email | cannot | 3 of 3 |  |  | 2 | 5794 / 61 |
| easy-01-chords-d-minor | easy | 3 of 3 |  |  | 2 | 3352 / 145 |
| easy-02-named-chords | easy | 3 of 3 |  |  | 2 | 3357 / 115 |
| easy-03-two-chords-a-bar | easy | 3 of 3 |  |  | 3 | 3370 / 216 |
| easy-04-rock-beat | easy | 3 of 3 |  |  | 3 | 3355 / 260 |
| easy-05-house-beat | easy | 3 of 3 |  |  | 5 | 3362 / 565 |
| easy-06-bass-line | easy | 3 of 3 |  | yes; yes; yes | 5 | 3359 / 572 |
| easy-07-melody | easy | 3 of 3 |  | yes; yes; yes | 5 | 3364 / 601 |
| easy-08-arpeggio | easy | 3 of 3 |  |  | 2 | 3369 / 145 |
| easy-09-seventh-chords | easy | 3 of 3 |  |  | 3 | 3371 / 238 |
| easy-10-place | easy | 3 of 3 |  |  | 2 | 3358 / 143 |
| easy-11-one-instrument | easy | 3 of 3 |  |  | 3 | 3356 / 184 |
| easy-12-misheard | easy | 3 of 3 |  |  | 3 | 3357 / 179 |
| edit-01-second-bar | edit | 3 of 3 |  |  | 4 | 4592 / 388 |
| edit-02-octave-up | edit | 3 of 3 |  |  | 3 | 5790 / 343 |
| edit-03-fewer-notes | edit | 3 of 3 |  |  | 3 | 4593 / 262 |
| edit-04-softer | edit | 3 of 3 |  |  | 2 | 4588 / 53 |
| edit-05-chorus-only | edit | 3 of 3 |  |  | 8 | 5817 / 1071 |
| edit-06-fill | edit | 3 of 3 |  |  | 5 | 5798 / 562 |
| edit-07-remove | edit | 3 of 3 |  |  | 2 | 4585 / 45 |
| edit-08-empty-bars | edit | 3 of 3 |  |  | 3 | 5803 / 162 |
| edit-09-other-chord | edit | 3 of 3 |  |  | 6 | 4607 / 959 |
| edit-10-walking | edit | 3 of 3 |  |  | 7 | 4593 / 857 |
| edit-11-left | edit | 3 of 3 |  |  | 2 | 5803 / 73 |
| edit-12-two-tracks | edit | 3 of 3 |  |  | 2 | 4603 / 149 |
| follow-01-darker | follow-up | 3 of 3 |  |  | 3 | 3661 / 197 |
| follow-02-bass-under | follow-up | 3 of 3 |  |  | 3 | 3666 / 267 |
| follow-03-beat-to-it | follow-up | 3 of 3 |  |  | 6 | 3670 / 589 |
| follow-04-melody-over | follow-up | 3 of 3 |  |  | 6 | 4915 / 774 |
| follow-05-go-on | follow-up | 3 of 3 |  |  | 2 | 3666 / 122 |
| follow-06-longer-loop | follow-up | 3 of 3 |  |  | 5 | 4919 / 508 |
| follow-07-other-sound | follow-up | 3 of 3 |  |  | 2 | 3669 / 115 |
| follow-08-chords-for-melody | follow-up | 3 of 3 |  |  | 5 | 3551 / 485 |
| follow-09-drums-to-riff | follow-up | 3 of 3 |  |  | 6 | 3517 / 700 |
| follow-10-busier-hats | follow-up | 3 of 3 |  |  | 4 | 3937 / 369 |
| hard-01-90s-house | hard | 3 of 3 |  | yes; yes; yes | 20 | 3770 / 3319 |
| hard-02-whole-section | hard | 3 of 3 |  | yes; yes; yes | 24 | 3386 / 4186 |
| hard-03-bridge | hard | 3 of 3 |  |  | 12 | 5822 / 1891 |
| hard-04-counter-melody | hard | 3 of 3 |  |  | 12 | 5815 / 1716 |
| hard-05-reharmonise | hard | 3 of 3 |  |  | 7 | 5816 / 916 |
| hard-06-modulate | hard | 3 of 3 |  |  | 13 | 5811 / 2139 |
| hard-07-call-response | hard | 3 of 3 |  | yes; yes; yes | 17 | 3382 / 2856 |
| hard-08-negations | hard | 3 of 3 |  |  | 6 | 3376 / 697 |
| hard-09-other-key | hard | 3 of 3 |  |  | 11 | 5806 / 1531 |
| hard-10-one-chord | hard | 3 of 3 |  |  | 6 | 4612 / 851 |
| hard-11-three-more | hard | 3 of 3 |  |  | 12 | 5819 / 1689 |
| hard-12-whole-song | hard | 3 of 3 |  |  | 38 | 3409 / 7080 |
| order-01-write-and-play | order | 3 of 3 |  |  | 3 | 3356 / 323 |
| order-02-do-not-play | order | 3 of 3 |  |  | 2 | 3355 / 171 |
| order-03-hear-chorus | order | 3 of 3 |  |  | 2 | 5803 / 41 |
| order-04-loop-verse | order | 3 of 3 |  |  | 2 | 5811 / 95 |
| played-01-varied-drums | played | 0 of 3 | 3 velocities, not 6 | yes; yes; yes | 12 | 3386 / 1678 |
| played-02-crescendo | played | 3 of 3 |  | yes; yes; yes | 7 | 3375 / 816 |
| played-03-lively-piano | played | 3 of 3 |  | yes; yes; yes | 16 | 3392 / 2331 |
| played-04-build | played | 3 of 3 |  | yes; yes; yes | 11 | 5815 / 1539 |
| style-01-bossa | style | 3 of 3 |  | yes; yes; yes | 15 | 3378 / 2381 |
| style-02-trap | style | 3 of 3 |  | yes; yes; yes | 14 | 3370 / 2132 |
| style-03-reggae | style | 3 of 3 |  | yes; yes; yes | 9 | 3382 / 1302 |
| style-04-jazz | style | 3 of 3 |  | yes; yes; yes | 17 | 3380 / 2727 |
| style-05-dnb | style | 3 of 3 |  | yes; yes; yes | 10 | 3373 / 1515 |
| style-06-country | style | 3 of 3 |  | yes; yes; yes | 11 | 3386 / 1428 |
| style-07-ballad | style | 3 of 3 |  | yes; yes; yes | 11 | 3369 / 1574 |
| tempo-01-named | tempo | 3 of 3 |  |  | 6 | 3362 / 895 |
| tempo-02-in-words | tempo | 3 of 3 |  |  | 8 | 3384 / 1224 |
| tempo-03-buried | tempo | 3 of 3 |  |  | 6 | 3416 / 730 |
| tempo-04-later | tempo | 3 of 3 |  |  | 2 | 5796 / 65 |
| tempo-05-alone | tempo | 3 of 3 |  |  | 2 | 4592 / 32 |
<!-- end claude -->
