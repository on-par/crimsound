# How well each provider composes

The last run of `evals/compose` for each provider that was tried. `make eval-compose PROVIDER=claude` writes its part here anew: see [compose.md](compose.md#measuring-it).

**Passed** counts answers without anything a program can find wrong: that it is a plan, changes the tracks and bars that were asked for and no others, and keeps to the key, the tempo and the instruments that were named. It says nothing of whether the music is good. **No answer** is a provider that failed or took too long, which does not count against how it composes. Tokens in include what came from a cache. A model that judges its own music likes it: so far it has said yes to everything, so its judgements show nothing yet.

<!-- claude -->
## claude

2026-12-27, on 4b5ccdf: 78 cases, 1 times each.

| Kind | Passed | Asked again | No answer | Seconds each | Tokens in | Tokens out |
|---|---|---|---|---|---|---|
| played | 3 of 4 | 0 | 0 | 13 | 4379 | 1893 |
| hard | 11 of 12 | 0 | 0 | 15 | 5126 | 2365 |
| question | 3 of 3 | 0 | 0 | 6 | 4969 | 738 |
| cannot | 3 of 3 | 0 | 0 | 3 | 5384 | 162 |
| easy | 12 of 12 | 0 | 0 | 4 | 3753 | 374 |
| edit | 12 of 12 | 0 | 0 | 5 | 5491 | 401 |
| follow-up | 10 of 10 | 0 | 0 | 6 | 4306 | 516 |
| harmony | 6 of 6 | 0 | 0 | 4 | 4981 | 404 |
| order | 4 of 4 | 0 | 0 | 3 | 4972 | 321 |
| style | 7 of 7 | 0 | 0 | 14 | 3767 | 2165 |
| tempo | 5 of 5 | 0 | 0 | 7 | 4501 | 742 |
| All | 76 of 78 | 0 | 0 | 8 | 4650 | 970 |

| Case | Kind | Passed | Why not | Seconds | Tokens in / out |
|---|---|---|---|---|---|
| ask-01-which-part | question | 1 of 1 |  | 3 | 6181 / 193 |
| ask-02-do-not-ask | question | 1 of 1 |  | 6 | 3739 / 773 |
| ask-03-versions | question | 1 of 1 |  | 9 | 4987 / 1247 |
| cannot-01-audio | cannot | 1 of 1 |  | 3 | 4992 / 73 |
| cannot-02-waltz | cannot | 1 of 1 |  | 4 | 4979 / 287 |
| cannot-03-email | cannot | 1 of 1 |  | 3 | 6182 / 126 |
| easy-01-chords-d-minor | easy | 1 of 1 |  | 2 | 3743 / 162 |
| easy-02-named-chords | easy | 1 of 1 |  | 2 | 3748 / 169 |
| easy-03-two-chords-a-bar | easy | 1 of 1 |  | 3 | 3763 / 247 |
| easy-04-rock-beat | easy | 1 of 1 |  | 3 | 3748 / 338 |
| easy-05-house-beat | easy | 1 of 1 |  | 6 | 3759 / 669 |
| easy-06-bass-line | easy | 1 of 1 |  | 7 | 3746 / 982 |
| easy-07-melody | easy | 1 of 1 |  | 6 | 3758 / 774 |
| easy-08-arpeggio | easy | 1 of 1 |  | 3 | 3759 / 190 |
| easy-09-seventh-chords | easy | 1 of 1 |  | 3 | 3765 / 244 |
| easy-10-place | easy | 1 of 1 |  | 3 | 3748 / 273 |
| easy-11-one-instrument | easy | 1 of 1 |  | 3 | 3750 / 203 |
| easy-12-misheard | easy | 1 of 1 |  | 3 | 3748 / 233 |
| edit-01-second-bar | edit | 1 of 1 |  | 4 | 4990 / 421 |
| edit-02-octave-up | edit | 1 of 1 |  | 4 | 6184 / 352 |
| edit-03-fewer-notes | edit | 1 of 1 |  | 4 | 4988 / 370 |
| edit-04-softer | edit | 1 of 1 |  | 2 | 4980 / 64 |
| edit-05-chorus-only | edit | 1 of 1 |  | 8 | 6212 / 1079 |
| edit-06-fill | edit | 1 of 1 |  | 4 | 6193 / 429 |
| edit-07-remove | edit | 1 of 1 |  | 2 | 4979 / 31 |
| edit-08-empty-bars | edit | 1 of 1 |  | 2 | 6193 / 131 |
| edit-09-other-chord | edit | 1 of 1 |  | 6 | 4990 / 821 |
| edit-10-walking | edit | 1 of 1 |  | 7 | 4984 / 831 |
| edit-11-left | edit | 1 of 1 |  | 2 | 6203 / 72 |
| edit-12-two-tracks | edit | 1 of 1 |  | 13 | 4996 / 208 |
| follow-01-darker | follow-up | 1 of 1 |  | 15 | 4052 / 360 |
| follow-02-bass-under | follow-up | 1 of 1 |  | 4 | 4056 / 334 |
| follow-03-beat-to-it | follow-up | 1 of 1 |  | 6 | 4063 / 650 |
| follow-04-melody-over | follow-up | 1 of 1 |  | 6 | 5302 / 784 |
| follow-05-go-on | follow-up | 1 of 1 |  | 4 | 4054 / 351 |
| follow-06-longer-loop | follow-up | 1 of 1 |  | 5 | 5306 / 516 |
| follow-07-other-sound | follow-up | 1 of 1 |  | 4 | 4056 / 183 |
| follow-08-chords-for-melody | follow-up | 1 of 1 |  | 5 | 3945 / 542 |
| follow-09-drums-to-riff | follow-up | 1 of 1 |  | 7 | 3908 / 809 |
| follow-10-busier-hats | follow-up | 1 of 1 |  | 5 | 4322 / 635 |
| hard-01-90s-house | hard | 1 of 1 |  | 13 | 4163 / 2056 |
| hard-02-whole-section | hard | 1 of 1 |  | 23 | 3782 / 3795 |
| hard-03-bridge | hard | 1 of 1 |  | 14 | 6210 / 2295 |
| hard-04-counter-melody | hard | 1 of 1 |  | 12 | 6207 / 1613 |
| hard-05-reharmonise | hard | 0 of 1 | left Bass as it was; has no bass | 7 | 6206 / 961 |
| hard-06-modulate | hard | 1 of 1 |  | 13 | 6202 / 2185 |
| hard-07-call-response | hard | 1 of 1 |  | 17 | 3779 / 2883 |
| hard-08-negations | hard | 1 of 1 |  | 4 | 3767 / 506 |
| hard-09-other-key | hard | 1 of 1 |  | 15 | 6195 / 2282 |
| hard-10-one-chord | hard | 1 of 1 |  | 8 | 5008 / 1015 |
| hard-11-three-more | hard | 1 of 1 |  | 12 | 6205 / 1699 |
| hard-12-whole-song | hard | 1 of 1 |  | 39 | 3790 / 7084 |
| harmony-01-one-bar | harmony | 1 of 1 |  | 3 | 5218 / 254 |
| harmony-02-another-part | harmony | 1 of 1 |  | 2 | 5218 / 148 |
| harmony-03-new-song | harmony | 1 of 1 |  | 4 | 3764 / 392 |
| harmony-04-richer | harmony | 1 of 1 |  | 4 | 5233 / 403 |
| harmony-05-go-on | harmony | 1 of 1 |  | 5 | 5227 / 543 |
| harmony-06-melody | harmony | 1 of 1 |  | 6 | 5225 / 681 |
| order-01-write-and-play | order | 1 of 1 |  | 7 | 3750 / 938 |
| order-02-do-not-play | order | 1 of 1 |  | 3 | 3745 / 198 |
| order-03-hear-chorus | order | 1 of 1 |  | 2 | 6194 / 87 |
| order-04-loop-verse | order | 1 of 1 |  | 2 | 6197 / 62 |
| played-01-varied-drums | played | 0 of 1 | 3 velocities, not 6 | 15 | 3775 / 2155 |
| played-02-crescendo | played | 1 of 1 |  | 8 | 3759 / 1174 |
| played-03-lively-piano | played | 1 of 1 |  | 15 | 3785 / 2339 |
| played-04-build | played | 1 of 1 |  | 13 | 6197 / 1902 |
| style-01-bossa | style | 1 of 1 |  | 15 | 3761 / 2427 |
| style-02-trap | style | 1 of 1 |  | 16 | 3764 / 2548 |
| style-03-reggae | style | 1 of 1 |  | 11 | 3769 / 1519 |
| style-04-jazz | style | 1 of 1 |  | 21 | 3771 / 3291 |
| style-05-dnb | style | 1 of 1 |  | 11 | 3771 / 1725 |
| style-06-country | style | 1 of 1 |  | 12 | 3770 / 1560 |
| style-07-ballad | style | 1 of 1 |  | 13 | 3762 / 2088 |
| tempo-01-named | tempo | 1 of 1 |  | 11 | 3755 / 1567 |
| tempo-02-in-words | tempo | 1 of 1 |  | 10 | 3777 / 1412 |
| tempo-03-buried | tempo | 1 of 1 |  | 6 | 3809 / 626 |
| tempo-04-later | tempo | 1 of 1 |  | 2 | 6183 / 71 |
| tempo-05-alone | tempo | 1 of 1 |  | 5 | 4980 / 33 |
<!-- end claude -->
