# VoiceBoy

## Quality gates

- Before saying a task is finished, run `make check` once (not after every commit) and fix what it reports:
  a surviving mutant needs a test that fails on that change; code over a size limit needs splitting.
- Never edit baselines (`tools/*/baseline*`), gate thresholds, or run `make size-baseline` /
  `make crap-baseline` to make a gate pass. Only the user accepts a new baseline. If a gate cannot
  reasonably be met, stop and explain why.
