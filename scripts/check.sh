#!/usr/bin/env bash
# Quality gates for a finished task: run once before merging a branch into master, not on every commit.
#   size      file/type/function size and cohesion did not get worse          (instant)
#   crap      no new complex-and-untested function; refreshes coverage        (~1.5 min)
#             (global `crap` CLI, settings in .crap.toml, baseline in .crap/baseline.json)
#   mutation  the tests catch deliberate bugs in the lines this branch changed (~30 s per mutant)
#   memsoak   only when audio/transcription code changed: memory stays flat   (~1.5 min)
# Every gate runs even when an earlier one fails, so one pass reports everything; exits 1 if any failed.
# Usage: scripts/check.sh [--base <rev>]     (make check; default base: where the branch left master)
#
# Tripwire: a branch that changes the gates themselves (baselines, thresholds, gate tools, Makefile, CLAUDE.md) fails
# unless ACCEPT_GATE_CHANGES=1. Lowering the bar is the easiest way to "pass", so it needs a human's approval.

set -uo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
project_dir="$(cd "${script_dir}/.." && pwd)"
cd "$project_dir"

base=""
while [[ $# -gt 0 ]]; do
    case "$1" in
    --base)
        base="${2:-}"
        shift 2
        ;;
    *)
        echo "Usage: $0 [--base <rev>]" >&2
        exit 2
        ;;
    esac
done

if [[ -z "$base" ]]; then
    branch="$(git rev-parse --abbrev-ref HEAD)"
    if [[ "$branch" == "master" ]]; then
        base="HEAD"
    else
        base="$(git merge-base HEAD master)"
    fi
fi

# Files changed since base: committed on the branch, uncommitted, and untracked.
changed="$( { git diff --name-only "$base"; git ls-files --others --exclude-standard; } | sort -u)"
audio_re='^(Sources/App/(AudioTranscriber|LiveAudioStreamer|AudioLoader)\.swift|Sources/Engine/|Sources/BridgingHeader\.h|deps/|tools/memsoak/)'

results=()
failed=0
gate() {
    local name="$1"
    shift
    printf '\n==================== %s ====================\n' "$name"
    local start=$SECONDS
    if "$@"; then
        results+=("✅ ${name} ($((SECONDS - start))s)")
    else
        results+=("❌ ${name} ($((SECONDS - start))s)")
        failed=1
    fi
}

printf '%s\n' "==> Checking changes since ${base:0:12}"
if [[ -z "$changed" ]]; then
    printf '%s\n' "No changes since ${base:0:12}; nothing to check. Use --base <rev> to check earlier work."
    exit 0
fi

# Files that define what "passing" means.
gate_re='^(tools/[^/]+/baseline[^/]*|tools/crap/crap\.py|\.crap\.toml|\.crap/baseline\.json|tools/size/size\.py|tools/mutation/mutate\.py|tools/memsoak/|scripts/(check|coverage)\.sh|Makefile|CLAUDE\.md)'
gate_changes="$(grep -E "$gate_re" <<<"$changed" || true)"
gate_files() {
    [[ -z "$gate_changes" ]] && return 0
    printf '%s\n' "This branch changes files that define the quality gates:"
    printf '  %s\n' $gate_changes
    if [[ "${ACCEPT_GATE_CHANGES:-0}" == "1" ]]; then
        printf '%s\n' "ACCEPT_GATE_CHANGES=1: accepted."
        return 0
    fi
    printf '%s\n' "Only the user may approve these. Re-run with ACCEPT_GATE_CHANGES=1 once they have." >&2
    return 1
}
gate "gate files" gate_files
gate "size" make --no-print-directory size
# crap runs the instrumented test suite, which also leaves fresh coverage for mutation to use.
gate "crap" crap check --recompute
gate "mutation" python3 tools/mutation/mutate.py --base "$base"

if grep -Eq "$audio_re" <<<"$changed"; then
    gate "memsoak" ./tools/memsoak/run.sh --models asr4all-s,asr4all-m --iterations 30 --warmup 6
else
    results+=("➖ memsoak (skipped: no audio or transcription code changed)")
fi

printf '\n==================== summary ====================\n'
printf '%s\n' "${results[@]}"
if [[ "$failed" -ne 0 ]]; then
    printf '\n%s\n' "Fix the failures above: add tests for surviving mutants, split code that grew past a limit." >&2
    printf '%s\n' "Do not edit baselines (tools/*/baseline*) or thresholds to make a gate pass." >&2
    exit 1
fi
printf '\n%s\n' "All gates passed."
