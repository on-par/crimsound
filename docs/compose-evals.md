# How well each provider composes

The last run of `evals/compose` for each provider that was tried. `make eval-compose PROVIDER=claude` writes its part here anew: see [compose.md](compose.md#measuring-it).

**Passed** counts answers without anything a program can find wrong: that it is a plan, changes the tracks and bars that were asked for and no others, and keeps to the key, the tempo and the instruments that were named. It says nothing of whether the music is good. **No answer** is a provider that failed or took too long, which does not count against how it composes. Tokens in include what came from a cache.
