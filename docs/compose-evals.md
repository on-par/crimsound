# How well each provider composes

The last run of `evals/compose` for each provider that was tried. `make eval-compose PROVIDER=claude` writes its part here anew: see [compose.md](compose.md#measuring-it).

**Passed** counts answers without anything a program can find wrong: that it is a plan, changes the tracks and bars that were asked for and no others, and keeps to the key, the tempo and the instruments that were named. It says nothing of whether the music is good. **No answer** is a provider that failed or took too long, which does not count against how it composes. Tokens in include what came from a cache. A model that judges its own music likes it: so far it has said yes to everything, so its judgements show nothing yet.

<!-- claude -->
## claude

2026-12-27, on cd464ef: 78 cases, 1 times each.

| Kind | Passed | Asked again | No answer | Seconds each | Tokens in | Tokens out |
|---|---|---|---|---|---|---|
| hard | 11 of 12 | 0 | 0 | 14 | 5915 | 2191 |
| question | 3 of 3 | 0 | 0 | 7 | 5759 | 976 |
| cannot | 3 of 3 | 0 | 0 | 3 | 6175 | 153 |
| easy | 12 of 12 | 0 | 0 | 3 | 4542 | 316 |
| edit | 12 of 12 | 0 | 0 | 4 | 6280 | 402 |
| follow-up | 10 of 10 | 0 | 0 | 5 | 5099 | 452 |
| harmony | 6 of 6 | 0 | 0 | 4 | 5771 | 425 |
| order | 4 of 4 | 0 | 0 | 2 | 5762 | 161 |
| played | 4 of 4 | 0 | 0 | 8 | 5169 | 1177 |
| style | 7 of 7 | 0 | 0 | 7 | 4558 | 1032 |
| tempo | 5 of 5 | 0 | 0 | 5 | 5291 | 618 |
| All | 77 of 78 | 0 | 0 | 6 | 5440 | 782 |

| Case | Kind | Passed | Why not | Seconds | Tokens in / out |
|---|---|---|---|---|---|
| ask-01-which-part | question | 1 of 1 |  | 3 | 6973 / 228 |
| ask-02-do-not-ask | question | 1 of 1 |  | 6 | 4528 / 925 |
| ask-03-versions | question | 1 of 1 |  | 12 | 5775 / 1774 |
| cannot-01-audio | cannot | 1 of 1 |  | 2 | 5783 / 57 |
| cannot-02-waltz | cannot | 1 of 1 |  | 4 | 5766 / 337 |
| cannot-03-email | cannot | 1 of 1 |  | 2 | 6977 / 66 |
| easy-01-chords-d-minor | easy | 1 of 1 |  | 2 | 4537 / 193 |
| easy-02-named-chords | easy | 1 of 1 |  | 3 | 4540 / 260 |
| easy-03-two-chords-a-bar | easy | 1 of 1 |  | 4 | 4549 / 280 |
| easy-04-rock-beat | easy | 1 of 1 |  | 2 | 4533 / 141 |
| easy-05-house-beat | easy | 1 of 1 |  | 3 | 4542 / 252 |
| easy-06-bass-line | easy | 1 of 1 |  | 5 | 4535 / 649 |
| easy-07-melody | easy | 1 of 1 |  | 7 | 4538 / 962 |
| easy-08-arpeggio | easy | 1 of 1 |  | 3 | 4552 / 204 |
| easy-09-seventh-chords | easy | 1 of 1 |  | 3 | 4550 / 291 |
| easy-10-place | easy | 1 of 1 |  | 2 | 4547 / 175 |
| easy-11-one-instrument | easy | 1 of 1 |  | 3 | 4538 / 196 |
| easy-12-misheard | easy | 1 of 1 |  | 3 | 4539 / 191 |
| edit-01-second-bar | edit | 1 of 1 |  | 4 | 5776 / 365 |
| edit-02-octave-up | edit | 1 of 1 |  | 3 | 6977 / 293 |
| edit-03-fewer-notes | edit | 1 of 1 |  | 4 | 5773 / 344 |
| edit-04-softer | edit | 1 of 1 |  | 2 | 5768 / 53 |
| edit-05-chorus-only | edit | 1 of 1 |  | 6 | 6997 / 697 |
| edit-06-fill | edit | 1 of 1 |  | 5 | 6986 / 606 |
| edit-07-remove | edit | 1 of 1 |  | 2 | 5772 / 32 |
| edit-08-empty-bars | edit | 1 of 1 |  | 4 | 6986 / 225 |
| edit-09-other-chord | edit | 1 of 1 |  | 8 | 5788 / 1301 |
| edit-10-walking | edit | 1 of 1 |  | 6 | 5770 / 672 |
| edit-11-left | edit | 1 of 1 |  | 2 | 6978 / 86 |
| edit-12-two-tracks | edit | 1 of 1 |  | 2 | 5791 / 149 |
| follow-01-darker | follow-up | 1 of 1 |  | 3 | 4844 / 293 |
| follow-02-bass-under | follow-up | 1 of 1 |  | 4 | 4843 / 393 |
| follow-03-beat-to-it | follow-up | 1 of 1 |  | 2 | 4848 / 140 |
| follow-04-melody-over | follow-up | 1 of 1 |  | 8 | 6101 / 954 |
| follow-05-go-on | follow-up | 1 of 1 |  | 4 | 4849 / 383 |
| follow-06-longer-loop | follow-up | 1 of 1 |  | 5 | 6104 / 492 |
| follow-07-other-sound | follow-up | 1 of 1 |  | 3 | 4848 / 179 |
| follow-08-chords-for-melody | follow-up | 1 of 1 |  | 6 | 4734 / 546 |
| follow-09-drums-to-riff | follow-up | 1 of 1 |  | 5 | 4698 / 544 |
| follow-10-busier-hats | follow-up | 1 of 1 |  | 6 | 5122 / 593 |
| hard-01-90s-house | hard | 1 of 1 |  | 15 | 4945 / 2275 |
| hard-02-whole-section | hard | 1 of 1 |  | 18 | 4566 / 2962 |
| hard-03-bridge | hard | 1 of 1 |  | 9 | 7000 / 1224 |
| hard-04-counter-melody | hard | 1 of 1 |  | 12 | 6995 / 1860 |
| hard-05-reharmonise | hard | 0 of 1 | left Bass as it was; has no bass | 8 | 7000 / 1020 |
| hard-06-modulate | hard | 1 of 1 |  | 12 | 6991 / 2035 |
| hard-07-call-response | hard | 1 of 1 |  | 19 | 4567 / 3219 |
| hard-08-negations | hard | 1 of 1 |  | 5 | 4555 / 569 |
| hard-09-other-key | hard | 1 of 1 |  | 12 | 6991 / 1610 |
| hard-10-one-chord | hard | 1 of 1 |  | 7 | 5789 / 920 |
| hard-11-three-more | hard | 1 of 1 |  | 14 | 6995 / 2067 |
| hard-12-whole-song | hard | 1 of 1 |  | 35 | 4584 / 6528 |
| harmony-01-one-bar | harmony | 1 of 1 |  | 3 | 6006 / 233 |
| harmony-02-another-part | harmony | 1 of 1 |  | 3 | 6005 / 293 |
| harmony-03-new-song | harmony | 1 of 1 |  | 3 | 4560 / 447 |
| harmony-04-richer | harmony | 1 of 1 |  | 4 | 6027 / 381 |
| harmony-05-go-on | harmony | 1 of 1 |  | 4 | 6018 / 427 |
| harmony-06-melody | harmony | 1 of 1 |  | 6 | 6012 / 766 |
| order-01-write-and-play | order | 1 of 1 |  | 3 | 4541 / 270 |
| order-02-do-not-play | order | 1 of 1 |  | 3 | 4530 / 212 |
| order-03-hear-chorus | order | 1 of 1 |  | 2 | 6985 / 102 |
| order-04-loop-verse | order | 1 of 1 |  | 2 | 6991 / 61 |
| played-01-varied-drums | played | 1 of 1 |  | 7 | 4566 / 870 |
| played-02-crescendo | played | 1 of 1 |  | 3 | 4552 / 265 |
| played-03-lively-piano | played | 1 of 1 |  | 13 | 4572 / 1875 |
| played-04-build | played | 1 of 1 |  | 11 | 6987 / 1699 |
| style-01-bossa | style | 1 of 1 |  | 5 | 4559 / 600 |
| style-02-trap | style | 1 of 1 |  | 7 | 4557 / 991 |
| style-03-reggae | style | 1 of 1 |  | 5 | 4563 / 753 |
| style-04-jazz | style | 1 of 1 |  | 8 | 4562 / 1110 |
| style-05-dnb | style | 1 of 1 |  | 8 | 4553 / 1165 |
| style-06-country | style | 1 of 1 |  | 8 | 4559 / 1202 |
| style-07-ballad | style | 1 of 1 |  | 10 | 4550 / 1400 |
| tempo-01-named | tempo | 1 of 1 |  | 6 | 4543 / 931 |
| tempo-02-in-words | tempo | 1 of 1 |  | 6 | 4568 / 846 |
| tempo-03-buried | tempo | 1 of 1 |  | 9 | 4590 / 1212 |
| tempo-04-later | tempo | 1 of 1 |  | 2 | 6979 / 72 |
| tempo-05-alone | tempo | 1 of 1 |  | 2 | 5777 / 29 |
<!-- end claude -->
