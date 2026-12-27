# VoiceBoy

## Quality gates

- Before saying a task is finished, run `make check` once (not after every commit) and fix what it reports:
  a surviving mutant needs a test that fails on that change; code over a size limit needs splitting.
- Never edit baselines (`tools/*/baseline*`, `.crap/baseline.json`), gate thresholds (`.crap.toml`), or run
  `make size-baseline` / `crap baseline` to make a gate pass. Only the user accepts a new baseline. If a gate cannot
  reasonably be met, stop and explain why.
- `make check` fails when a branch changes gate files (baselines, thresholds, gate tools, Makefile, this file). Never
  set `ACCEPT_GATE_CHANGES=1` yourself; ask the user to approve the change, and use it only once they have.
