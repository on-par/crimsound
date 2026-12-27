# How well each provider composes

The last run of `evals/compose` for each provider that was tried. `make eval-compose PROVIDER=claude` writes its part here anew: see [compose.md](compose.md#measuring-it).

**Passed** counts answers without anything a program can find wrong: that it is a plan, changes the tracks and bars that were asked for and no others, and keeps to the key, the tempo and the instruments that were named. It says nothing of whether the music is good. **No answer** is a provider that failed or took too long, which does not count against how it composes. Tokens in include what came from a cache. A model that judges its own music likes it: so far it has said yes to everything, so its judgements show nothing yet.

<!-- claude -->
## claude

2026-12-27, on 29c76e1: 78 cases, 1 times each.

| Kind | Passed | Asked again | No answer | Seconds each | Tokens in | Tokens out |
|---|---|---|---|---|---|---|
| easy | 10 of 12 | 0 | 0 | 3 | 4542 | 306 |
| follow-up | 9 of 10 | 0 | 0 | 5 | 5097 | 522 |
| hard | 11 of 12 | 0 | 0 | 14 | 5915 | 2197 |
| question | 3 of 3 | 0 | 0 | 8 | 5760 | 1086 |
| cannot | 3 of 3 | 0 | 0 | 3 | 6175 | 112 |
| edit | 12 of 12 | 0 | 0 | 4 | 6279 | 384 |
| harmony | 6 of 6 | 0 | 0 | 4 | 5772 | 417 |
| order | 4 of 4 | 0 | 0 | 3 | 5764 | 230 |
| played | 4 of 4 | 0 | 0 | 8 | 5168 | 1038 |
| style | 7 of 7 | 0 | 0 | 11 | 4559 | 1611 |
| tempo | 5 of 5 | 0 | 0 | 5 | 5290 | 640 |
| All | 74 of 78 | 0 | 0 | 6 | 5440 | 840 |

| Case | Kind | Passed | Why not | Seconds | Tokens in / out |
|---|---|---|---|---|---|
| ask-01-which-part | question | 1 of 1 |  | 3 | 6972 / 171 |
| ask-02-do-not-ask | question | 1 of 1 |  | 9 | 4530 / 1382 |
| ask-03-versions | question | 1 of 1 |  | 11 | 5777 / 1704 |
| cannot-01-audio | cannot | 1 of 1 |  | 2 | 5778 / 59 |
| cannot-02-waltz | cannot | 1 of 1 |  | 3 | 5771 / 230 |
| cannot-03-email | cannot | 1 of 1 |  | 2 | 6977 / 48 |
| easy-01-chords-d-minor | easy | 1 of 1 |  | 2 | 4539 / 192 |
| easy-02-named-chords | easy | 0 of 1 | chord 3 is not the one that was named | 3 | 4546 / 199 |
| easy-03-two-chords-a-bar | easy | 0 of 1 | chord 1 is not the one that was named; chord 2 is not the one that was named | 3 | 4555 / 299 |
| easy-04-rock-beat | easy | 1 of 1 |  | 3 | 4536 / 123 |
| easy-05-house-beat | easy | 1 of 1 |  | 3 | 4544 / 235 |
| easy-06-bass-line | easy | 1 of 1 |  | 7 | 4541 / 905 |
| easy-07-melody | easy | 1 of 1 |  | 4 | 4539 / 534 |
| easy-08-arpeggio | easy | 1 of 1 |  | 3 | 4547 / 268 |
| easy-09-seventh-chords | easy | 1 of 1 |  | 4 | 4552 / 302 |
| easy-10-place | easy | 1 of 1 |  | 3 | 4539 / 223 |
| easy-11-one-instrument | easy | 1 of 1 |  | 2 | 4534 / 96 |
| easy-12-misheard | easy | 1 of 1 |  | 3 | 4536 / 293 |
| edit-01-second-bar | edit | 1 of 1 |  | 4 | 5773 / 415 |
| edit-02-octave-up | edit | 1 of 1 |  | 3 | 6970 / 365 |
| edit-03-fewer-notes | edit | 1 of 1 |  | 3 | 5772 / 308 |
| edit-04-softer | edit | 1 of 1 |  | 2 | 5775 / 67 |
| edit-05-chorus-only | edit | 1 of 1 |  | 7 | 7000 / 795 |
| edit-06-fill | edit | 1 of 1 |  | 5 | 6975 / 571 |
| edit-07-remove | edit | 1 of 1 |  | 2 | 5773 / 31 |
| edit-08-empty-bars | edit | 1 of 1 |  | 3 | 6982 / 177 |
| edit-09-other-chord | edit | 1 of 1 |  | 8 | 5787 / 1221 |
| edit-10-walking | edit | 1 of 1 |  | 5 | 5773 / 373 |
| edit-11-left | edit | 1 of 1 |  | 2 | 6983 / 86 |
| edit-12-two-tracks | edit | 1 of 1 |  | 3 | 5790 / 194 |
| follow-01-darker | follow-up | 1 of 1 |  | 3 | 4844 / 314 |
| follow-02-bass-under | follow-up | 1 of 1 |  | 6 | 4845 / 696 |
| follow-03-beat-to-it | follow-up | 0 of 1 | made 2 new tracks, not at most 1 | 8 | 4848 / 965 |
| follow-04-melody-over | follow-up | 1 of 1 |  | 6 | 6096 / 889 |
| follow-05-go-on | follow-up | 1 of 1 |  | 5 | 4852 / 381 |
| follow-06-longer-loop | follow-up | 1 of 1 |  | 4 | 6104 / 473 |
| follow-07-other-sound | follow-up | 1 of 1 |  | 2 | 4848 / 60 |
| follow-08-chords-for-melody | follow-up | 1 of 1 |  | 5 | 4732 / 620 |
| follow-09-drums-to-riff | follow-up | 1 of 1 |  | 6 | 4690 / 625 |
| follow-10-busier-hats | follow-up | 1 of 1 |  | 3 | 5113 / 201 |
| hard-01-90s-house | hard | 1 of 1 |  | 14 | 4947 / 2194 |
| hard-02-whole-section | hard | 1 of 1 |  | 19 | 4572 / 3226 |
| hard-03-bridge | hard | 1 of 1 |  | 7 | 7001 / 951 |
| hard-04-counter-melody | hard | 1 of 1 |  | 12 | 6989 / 1781 |
| hard-05-reharmonise | hard | 0 of 1 | left Bass as it was; has no bass | 8 | 6997 / 1005 |
| hard-06-modulate | hard | 1 of 1 |  | 16 | 6990 / 2767 |
| hard-07-call-response | hard | 1 of 1 |  | 18 | 4560 / 2875 |
| hard-08-negations | hard | 1 of 1 |  | 3 | 4554 / 375 |
| hard-09-other-key | hard | 1 of 1 |  | 12 | 6986 / 1637 |
| hard-10-one-chord | hard | 1 of 1 |  | 7 | 5798 / 953 |
| hard-11-three-more | hard | 1 of 1 |  | 13 | 7000 / 1985 |
| hard-12-whole-song | hard | 1 of 1 |  | 36 | 4581 / 6615 |
| harmony-01-one-bar | harmony | 1 of 1 |  | 3 | 6006 / 199 |
| harmony-02-another-part | harmony | 1 of 1 |  | 2 | 6008 / 165 |
| harmony-03-new-song | harmony | 1 of 1 |  | 4 | 4561 / 433 |
| harmony-04-richer | harmony | 1 of 1 |  | 5 | 6024 / 457 |
| harmony-05-go-on | harmony | 1 of 1 |  | 5 | 6016 / 505 |
| harmony-06-melody | harmony | 1 of 1 |  | 6 | 6016 / 744 |
| order-01-write-and-play | order | 1 of 1 |  | 5 | 4536 / 618 |
| order-02-do-not-play | order | 1 of 1 |  | 3 | 4543 / 198 |
| order-03-hear-chorus | order | 1 of 1 |  | 2 | 6983 / 40 |
| order-04-loop-verse | order | 1 of 1 |  | 2 | 6993 / 65 |
| played-01-varied-drums | played | 1 of 1 |  | 12 | 4568 / 1598 |
| played-02-crescendo | played | 1 of 1 |  | 6 | 4555 / 587 |
| played-03-lively-piano | played | 1 of 1 |  | 6 | 4566 / 580 |
| played-04-build | played | 1 of 1 |  | 10 | 6984 / 1387 |
| style-01-bossa | style | 1 of 1 |  | 6 | 4559 / 797 |
| style-02-trap | style | 1 of 1 |  | 15 | 4553 / 2174 |
| style-03-reggae | style | 1 of 1 |  | 9 | 4558 / 1292 |
| style-04-jazz | style | 1 of 1 |  | 14 | 4564 / 1948 |
| style-05-dnb | style | 1 of 1 |  | 9 | 4556 / 1474 |
| style-06-country | style | 1 of 1 |  | 8 | 4571 / 1082 |
| style-07-ballad | style | 1 of 1 |  | 15 | 4551 / 2509 |
| tempo-01-named | tempo | 1 of 1 |  | 9 | 4545 / 1305 |
| tempo-02-in-words | tempo | 1 of 1 |  | 7 | 4561 / 947 |
| tempo-03-buried | tempo | 1 of 1 |  | 6 | 4592 / 852 |
| tempo-04-later | tempo | 1 of 1 |  | 2 | 6979 / 68 |
| tempo-05-alone | tempo | 1 of 1 |  | 2 | 5773 / 30 |
<!-- end claude -->
