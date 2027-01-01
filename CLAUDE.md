# VoiceBoy

## Quality gates

- Before saying a task is finished, run `crap check --recompute` once (not after every commit) and fix what it
  reports: a new or worse function needs tests or splitting.
- Never edit baselines (`tools/*/baseline*`, `.crap/baseline.json`), gate thresholds (`.crap.toml`), or run
  `crap baseline` to make a gate pass. Only the user accepts a new baseline. If a gate cannot
  reasonably be met, stop and explain why.
