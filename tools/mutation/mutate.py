#!/usr/bin/env python3
"""
Mutation testing for VoiceBoy's Swift sources.

A mutant is a copy of the app with one small deliberate bug: `<` becomes `<=`, `&&` becomes `||`, a `!` is
dropped, `true` becomes `false`. The test suite is run against each mutant. If a test fails, the mutant is
"killed": the tests noticed the bug. If every test still passes, the mutant "survived": that line can be
broken without any test noticing, so its coverage proves nothing.

  mutation score = killed / (killed + survived + uncovered)

Mutants on lines that no test executes (per build/coverage/export.json) are counted as "uncovered" without
being run. Mutants that do not compile are "invalid" and not counted.

Scope: by default only the Swift lines changed against a base revision (see `--base`), so the gate stays
fast enough to run on every change. `--all` mutates everything (hours), `--files` picks files.

Speed: each worker keeps its own copy of the sources and builds incrementally, so a mutant costs one file
recompile plus a link (seconds), and the test run is stopped at the first failing assertion.

Reported per surviving mutant: file:line:col, the operator, the change and the source line. Each survivor
is a missing assertion: add a test that fails on the mutated code.
"""

import argparse
import concurrent.futures
import datetime
import json
import os
import random
import re
import shutil
import subprocess
import sys
import tempfile
import threading
import time

TOOLS_DIR = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(TOOLS_DIR, "crap"))
import crap  # noqa: E402  (shared Swift lexer)

PROJECT_DIR = os.path.dirname(TOOLS_DIR)
SOURCES_DIR = "Sources/App"
EXCLUDED_SOURCES = {"Sources/App/Main.swift"}  # the app's @main; the test runner has its own
TESTS_DIR = "Tests"
DEFAULT_THRESHOLD = 80.0

# ---------------------------------------------------------------------------------------------------
# Mutant generation
# ---------------------------------------------------------------------------------------------------

BINARY_SWAPS = {
    "==": ("relational", "!="), "!=": ("relational", "=="),
    "<": ("boundary", "<="), "<=": ("boundary", "<"),
    ">": ("boundary", ">="), ">=": ("boundary", ">"),
    "&&": ("logical", "||"), "||": ("logical", "&&"),
    "+": ("arithmetic", "-"), "-": ("arithmetic", "+"),
    "*": ("arithmetic", "/"), "/": ("arithmetic", "*"),
    "+=": ("arithmetic", "-="), "-=": ("arithmetic", "+="),
}
LITERAL_SWAPS = {"true": "false", "false": "true"}
NUMBER_SWAPS = {"0": "1", "1": "0"}
OPERATORS = ("relational", "boundary", "logical", "arithmetic", "negation", "boolean", "number")

# Lines that only log or assert: mutating them produces noise, not missing tests.
SKIP_LINE = re.compile(
    r"^\s*(print|debugPrint|NSLog|os_log|logger\.|Self\.log|log\(|assert|precondition|fatalError|dispatchPrecondition)\b"
)
IGNORE_MARKER = "mutation:ignore"


class Mutant:
    __slots__ = ("file", "line", "col", "offset", "original", "replacement", "operator", "source_line",
                 "status", "detail", "seconds")

    def __init__(self, file, line, col, offset, original, replacement, operator, source_line):
        self.file = file
        self.line = line
        self.col = col
        self.offset = offset
        self.original = original
        self.replacement = replacement
        self.operator = operator
        self.source_line = source_line
        self.status = "pending"
        self.detail = ""
        self.seconds = 0.0

    @property
    def id(self):
        return f"{self.file}:{self.line}:{self.col}:{self.original}->{self.replacement}"

    def apply(self, text):
        end = self.offset + len(self.original)
        assert text[self.offset:end] == self.original, f"{self.id}: source does not match"
        return text[:self.offset] + self.replacement + text[end:]

    def to_dict(self):
        return {
            "id": self.id, "file": self.file, "line": self.line, "col": self.col,
            "operator": self.operator, "original": self.original, "replacement": self.replacement,
            "source_line": self.source_line.strip(), "status": self.status, "detail": self.detail,
            "seconds": round(self.seconds, 1),
        }


def _line_starts(text):
    starts = [0]
    for i, c in enumerate(text):
        if c == "\n":
            starts.append(i + 1)
    return starts


def _inside_string(line_text, col):
    """True when 1-based `col` sits inside a "..." literal on this line (string interpolation code)."""
    quotes = 0
    i = 0
    limit = col - 1
    while i < limit and i < len(line_text):
        c = line_text[i]
        if c == "\\":
            i += 2
            continue
        if c == '"':
            quotes += 1
        i += 1
    return quotes % 2 == 1


def _is_binary(tokens, i):
    """Swift binary operators have whitespace on both sides or on neither; we only take `a op b`."""
    t = tokens[i]
    nxt = tokens[i + 1] if i + 1 < len(tokens) else None
    return t.space_before and nxt is not None and nxt.space_before


def _is_prefix_not(tokens, i):
    t = tokens[i]
    if t.text != "!" or t.kind != "op":
        return False
    nxt = tokens[i + 1] if i + 1 < len(tokens) else None
    if nxt is None or nxt.space_before:
        return False
    prev = tokens[i - 1] if i > 0 else None
    return t.space_before or prev is None or prev.kind in ("punct", "op", "kw")


def generate_mutants(rel_path, text, operators=OPERATORS):
    """Every mutant of one Swift file, in source order."""
    tokens = crap.lex_swift(text)
    lines = text.split("\n")
    starts = _line_starts(text)
    mutants = []

    for i, t in enumerate(tokens):
        line_text = lines[t.line - 1] if t.line - 1 < len(lines) else ""
        if IGNORE_MARKER in line_text or SKIP_LINE.match(line_text) or _inside_string(line_text, t.col):
            continue
        prev = tokens[i - 1] if i > 0 else None
        member = prev is not None and prev.text == "."
        candidates = []
        if t.kind == "op" and t.text in BINARY_SWAPS and _is_binary(tokens, i):
            op, repl = BINARY_SWAPS[t.text]
            candidates.append((op, t.text, repl))
        elif _is_prefix_not(tokens, i):
            candidates.append(("negation", "!", ""))
        elif t.text in LITERAL_SWAPS and t.kind in ("id", "kw", "lit") and not member:
            candidates.append(("boolean", t.text, LITERAL_SWAPS[t.text]))
        elif t.kind == "lit" and t.text in NUMBER_SWAPS and not member:
            candidates.append(("number", t.text, NUMBER_SWAPS[t.text]))
        for op, orig, repl in candidates:
            if op not in operators:
                continue
            offset = starts[t.line - 1] + t.col - 1
            if text[offset:offset + len(orig)] != orig:
                continue  # lexer column disagrees with the text (e.g. unusual unicode); skip, never guess
            mutants.append(Mutant(rel_path, t.line, t.col, offset, orig, repl, op, line_text))
    return mutants


# ---------------------------------------------------------------------------------------------------
# Scope: which files and lines to mutate
# ---------------------------------------------------------------------------------------------------

def _git(*args):
    return subprocess.run(["git", *args], cwd=PROJECT_DIR, capture_output=True, text=True, check=True).stdout


def source_files():
    out = []
    for name in sorted(os.listdir(os.path.join(PROJECT_DIR, SOURCES_DIR))):
        rel = f"{SOURCES_DIR}/{name}"
        if name.endswith(".swift") and rel not in EXCLUDED_SOURCES:
            out.append(rel)
    return out


def default_base():
    """On a branch: where it forked from master. On master: HEAD (the uncommitted changes)."""
    branch = _git("rev-parse", "--abbrev-ref", "HEAD").strip()
    if branch not in ("master", "HEAD"):
        try:
            return _git("merge-base", "HEAD", "master").strip()
        except subprocess.CalledProcessError:
            pass
    return "HEAD"


ANSI = re.compile(r"\x1b\[[0-9;]*m")
MOVED_COLOR = "36"  # cyan, configured in changed_lines(): lines git recognises as moved, not written


def parse_changed_lines(diff_text):
    """{file: set(new line numbers)} from `git diff -U0` output.

    With `--color-moved`, added lines that git recognises as moved from elsewhere in the diff (same text,
    indentation may differ) are left out: moving code does not change what the tests must catch, so a
    refactor that moves 700 lines should not cost hours of mutation testing.
    """
    changed = {}
    current = None
    line_no = 0
    for raw in diff_text.splitlines():
        line = ANSI.sub("", raw)
        if line.startswith("+++ "):
            path = line[4:]
            current = path[2:] if path.startswith("b/") else None
            if current:
                changed.setdefault(current, set())
        elif line.startswith("@@") and current:
            m = re.match(r"@@ -\S+ \+(\d+)(?:,(\d+))? @@", line)
            line_no = int(m.group(1)) if m else 0
        elif line.startswith("+") and current:
            lead = re.match(r"\x1b\[([0-9;]*)m", raw)
            if not (lead and lead.group(1) == MOVED_COLOR):
                changed[current].add(line_no)
            line_no += 1
    return {f: lines for f, lines in changed.items() if lines}


def changed_lines(base):
    moved = [f"color.diff.{k}=cyan" for k in
             ("newMoved", "newMovedAlternative", "newMovedDimmed", "newMovedAlternativeDimmed")]
    config = [arg for kv in ["color.diff.new=green", *moved] for arg in ("-c", kv)]
    diff = _git(*config, "diff", "-U0", "--color=always", "--color-moved=blocks",
                "--color-moved-ws=allow-indentation-change", base, "--", SOURCES_DIR)
    changed = parse_changed_lines(diff)
    for rel in _git("ls-files", "--others", "--exclude-standard", "--", SOURCES_DIR).split():
        if rel.endswith(".swift"):
            with open(os.path.join(PROJECT_DIR, rel), encoding="utf-8") as f:
                changed[rel] = set(range(1, f.read().count("\n") + 2))
    return {f: lines for f, lines in changed.items() if f.endswith(".swift") and f not in EXCLUDED_SOURCES}


# ---------------------------------------------------------------------------------------------------
# Coverage: skip mutants that no test executes
# ---------------------------------------------------------------------------------------------------

class Coverage:
    """Region execution counts from `llvm-cov export` (build/coverage/export.json)."""

    def __init__(self, export_path):
        self.files = {}
        self.stale = set()
        if not os.path.isfile(export_path):
            return
        export_mtime = os.path.getmtime(export_path)
        with open(export_path) as f:
            data = json.load(f)
        root = PROJECT_DIR.rstrip("/") + "/"
        for entry in data["data"][0]["files"]:
            rel = entry["filename"].replace(root, "")
            segs = [(s[0], s[1], s[2], s[3]) for s in entry["segments"]]
            self.files[rel] = segs
            full = os.path.join(PROJECT_DIR, rel)
            if os.path.isfile(full) and os.path.getmtime(full) > export_mtime:
                self.stale.add(rel)

    def available(self, rel):
        return rel in self.files and rel not in self.stale

    def executed(self, rel, line, col):
        """True/False when known; None when the file has no fresh coverage."""
        if not self.available(rel):
            return None
        last = None
        for seg in self.files[rel]:
            if (seg[0], seg[1]) > (line, col):
                break
            if seg[3]:  # has_count
                last = seg
        if last is None:
            return None
        return last[2] > 0


# ---------------------------------------------------------------------------------------------------
# Building and running
# ---------------------------------------------------------------------------------------------------

def swiftc_command(src_files, output, output_file_map):
    sdk = subprocess.run(["xcrun", "--show-sdk-path"], capture_output=True, text=True, check=True).stdout.strip()
    arch = os.uname().machine
    min_macos = os.environ.get("MIN_MACOS_VERSION", "12.0")
    ort = os.path.join(PROJECT_DIR, "deps/onnxruntime")
    return [
        "swiftc", "-incremental", "-output-file-map", output_file_map,
        "-sdk", sdk, "-target", f"{arch}-apple-macos{min_macos}", "-Onone", "-suppress-warnings",
        "-import-objc-header", os.path.join(PROJECT_DIR, "Sources/BridgingHeader.h"),
        "-I", os.path.join(PROJECT_DIR, "Sources/Engine"), "-I", f"{ort}/include",
        "-I", os.path.join(PROJECT_DIR, "deps/whisper.cpp/include"),
        "-I", os.path.join(PROJECT_DIR, "deps/whisper.cpp/ggml/include"),
        "-Xlinker", os.path.join(PROJECT_DIR, "build/asr4all_engine.o"),
        "-Xlinker", os.path.join(PROJECT_DIR, "deps/whisper.cpp/build-static/libwhisper_all.a"),
        "-L", f"{ort}/lib", "-lonnxruntime", "-Xlinker", "-rpath", "-Xlinker", f"{ort}/lib", "-lc++",
        "-framework", "Accelerate", "-framework", "Metal", "-framework", "MetalKit", "-framework", "Foundation",
        "-framework", "AVFoundation", "-framework", "Cocoa", "-framework", "Carbon",
        *src_files, "-o", output,
    ]


def ensure_engine_object():
    obj = os.path.join(PROJECT_DIR, "build/asr4all_engine.o")
    cpp = os.path.join(PROJECT_DIR, "Sources/Engine/asr4all_engine.cpp")
    hdr = os.path.join(PROJECT_DIR, "Sources/Engine/asr4all_engine.h")
    if os.path.isfile(obj) and os.path.getmtime(obj) >= max(os.path.getmtime(cpp), os.path.getmtime(hdr)):
        return
    os.makedirs(os.path.dirname(obj), exist_ok=True)
    min_macos = os.environ.get("MIN_MACOS_VERSION", "12.0")
    subprocess.run([
        "clang++", "-std=c++17", "-O3", f"-mmacosx-version-min={min_macos}",
        "-I", os.path.join(PROJECT_DIR, "deps/onnxruntime/include"), "-I", os.path.join(PROJECT_DIR, "Sources/Engine"),
        "-c", cpp, "-o", obj,
    ], check=True)


class Worker:
    """A private copy of the sources with its own incremental build state."""

    def __init__(self, index, root):
        self.dir = os.path.join(root, f"worker{index}")
        self.src = os.path.join(self.dir, "src")
        self.obj = os.path.join(self.dir, "obj")
        self.binary = os.path.join(self.dir, "VoiceBoyTests")
        self.files = {}  # rel path -> path in worker
        self._clock = time.time()

    def setup(self):
        shutil.rmtree(self.dir, ignore_errors=True)
        os.makedirs(self.src)
        os.makedirs(self.obj)
        rels = source_files() + sorted(
            f"{TESTS_DIR}/{n}" for n in os.listdir(os.path.join(PROJECT_DIR, TESTS_DIR)) if n.endswith(".swift"))
        file_map = {"": {"swift-dependencies": os.path.join(self.obj, "master.swiftdeps")}}
        for rel in rels:
            # Sources and tests may share a basename; prefix keeps both.
            name = rel.replace("/", "__")
            dst = os.path.join(self.src, name)
            shutil.copyfile(os.path.join(PROJECT_DIR, rel), dst)
            self.files[rel] = dst
            stem = name[:-len(".swift")]
            file_map[dst] = {"object": os.path.join(self.obj, f"{stem}.o"),
                             "swift-dependencies": os.path.join(self.obj, f"{stem}.swiftdeps")}
        self.map_path = os.path.join(self.dir, "output-file-map.json")
        with open(self.map_path, "w") as f:
            json.dump(file_map, f)
        ok, log = self.build()
        if not ok:
            raise RuntimeError(f"initial build failed:\n{log[-4000:]}")

    def build(self):
        cmd = swiftc_command(list(self.files.values()), self.binary, self.map_path)
        proc = subprocess.run(cmd, cwd=self.dir, capture_output=True, text=True)
        return proc.returncode == 0, proc.stdout + proc.stderr

    def write(self, rel, text):
        path = self.files[rel]
        with open(path, "w", encoding="utf-8") as f:
            f.write(text)
        # The incremental driver keys on mtime; make every write strictly newer than the last.
        self._clock = max(self._clock + 1, time.time())
        os.utime(path, (self._clock, self._clock))

    def run_tests(self, timeout):
        """('passed'|'failed'|'crashed'|'timeout', detail)."""
        proc = subprocess.Popen([self.binary], cwd=PROJECT_DIR, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                                text=True, errors="replace")
        result = {}

        def reader():
            for line in proc.stdout:
                if "❌ [FAIL]" in line:
                    result["fail"] = line.strip()
                    proc.kill()
                    break
            proc.stdout.close()

        t = threading.Thread(target=reader, daemon=True)
        t.start()
        try:
            code = proc.wait(timeout=timeout)
        except subprocess.TimeoutExpired:
            proc.kill()
            proc.wait()
            t.join(1)
            return "timeout", f"no result after {timeout:.0f}s"
        t.join(5)
        if "fail" in result:
            return "failed", result["fail"]
        if code != 0:
            return "crashed", f"exit code {code}"
        return "passed", ""


def run_mutant(worker, mutant, originals, timeout):
    start = time.time()
    rel = mutant.file
    try:
        worker.write(rel, mutant.apply(originals[rel]))
        ok, log = worker.build()
        if not ok:
            mutant.status, mutant.detail = "invalid", "does not compile"
        else:
            outcome, detail = worker.run_tests(timeout)
            mutant.status = "survived" if outcome == "passed" else "killed"
            mutant.detail = detail if outcome != "passed" else "all tests passed"
            if outcome in ("timeout", "crashed"):
                mutant.detail = f"{outcome}: {detail}"
    finally:
        worker.write(rel, originals[rel])
        mutant.seconds = time.time() - start
    return mutant


# ---------------------------------------------------------------------------------------------------
# Reporting
# ---------------------------------------------------------------------------------------------------

def summarize(mutants):
    counts = {s: 0 for s in ("killed", "survived", "uncovered", "invalid")}
    for m in mutants:
        if m.status in counts:
            counts[m.status] += 1
    scored = counts["killed"] + counts["survived"] + counts["uncovered"]
    counts["total"] = len(mutants)
    counts["score"] = round(100.0 * counts["killed"] / scored, 1) if scored else None
    return counts


def text_report(mutants, summary, scope, threshold):
    out = [f"Mutation testing — {scope}", ""]
    for status, title in (("survived", "SURVIVED (tests pass with this bug; add an assertion)"),
                          ("uncovered", "UNCOVERED (no test executes this line)")):
        rows = [m for m in mutants if m.status == status]
        if not rows:
            continue
        out.append(f"{title}: {len(rows)}")
        for m in rows:
            change = f"`{m.original}` → `{m.replacement}`" if m.replacement else f"remove `{m.original}`"
            out.append(f"  {m.file}:{m.line}:{m.col}  [{m.operator}] {change}")
            out.append(f"      {m.source_line.strip()}")
        out.append("")
    score = "n/a" if summary["score"] is None else f"{summary['score']}%"
    out.append(f"killed {summary['killed']} · survived {summary['survived']} · uncovered {summary['uncovered']}"
               f" · invalid {summary['invalid']} · score {score} (threshold {threshold}%)")
    return "\n".join(out)


# ---------------------------------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------------------------------

def main(argv=None):
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    scope = p.add_mutually_exclusive_group()
    scope.add_argument("--all", action="store_true", help="mutate every Swift source line (slow)")
    scope.add_argument("--files", nargs="+", metavar="PATH", help="mutate these files entirely")
    scope.add_argument("--base", help="mutate lines changed since this git revision "
                                      "(default: merge-base with master, or HEAD when on master)")
    p.add_argument("--operators", default=",".join(OPERATORS), help=f"comma list from {','.join(OPERATORS)}")
    p.add_argument("--max", type=int, help="run at most N mutants (deterministic sample)")
    p.add_argument("--seed", type=int, default=1, help="sampling seed for --max")
    p.add_argument("--jobs", type=int, default=1,
                   help="parallel workers (default 1: tests share UserDefaults and pasteboard state)")
    p.add_argument("--threshold", type=float, default=float(os.environ.get("MUTATION_THRESHOLD", DEFAULT_THRESHOLD)),
                   help=f"minimum mutation score in percent (default {DEFAULT_THRESHOLD}, env MUTATION_THRESHOLD)")
    p.add_argument("--coverage", default=os.path.join(PROJECT_DIR, "build/coverage/export.json"),
                   help="llvm-cov export used to skip unexecuted lines")
    p.add_argument("--no-coverage", action="store_true", help="run every mutant, even on unexecuted lines")
    p.add_argument("--list", action="store_true", help="only list the mutants that would run")
    p.add_argument("--out-dir", default=os.path.join(PROJECT_DIR, "build/mutation"))
    args = p.parse_args(argv)

    operators = tuple(o.strip() for o in args.operators.split(",") if o.strip())
    unknown = set(operators) - set(OPERATORS)
    if unknown:
        p.error(f"unknown operators: {', '.join(sorted(unknown))}")

    if args.all:
        targets, scope_text = {f: None for f in source_files()}, "all sources"
    elif args.files:
        targets = {}
        for f in args.files:
            rel = os.path.relpath(os.path.abspath(f), PROJECT_DIR)
            if not os.path.isfile(os.path.join(PROJECT_DIR, rel)):
                p.error(f"no such file: {f}")
            targets[rel] = None
        scope_text = ", ".join(targets)
    else:
        base = args.base or default_base()
        targets = changed_lines(base)
        scope_text = f"lines changed since {base[:12]}"
        if not targets:
            print(f"No changed Swift lines in {SOURCES_DIR} since {base[:12]}; nothing to mutate.")
            print("Use --base <rev>, --files <path> or --all.")
            return 0

    originals = {}
    mutants = []
    for rel, lines in sorted(targets.items()):
        with open(os.path.join(PROJECT_DIR, rel), encoding="utf-8") as f:
            originals[rel] = f.read()
        for m in generate_mutants(rel, originals[rel], operators):
            if lines is None or m.line in lines:
                mutants.append(m)

    if args.max and len(mutants) > args.max:
        mutants = random.Random(args.seed).sample(mutants, args.max)
        mutants.sort(key=lambda m: (m.file, m.offset))

    coverage = Coverage(args.coverage) if not args.no_coverage else Coverage("")
    stale = sorted(rel for rel in originals if rel in coverage.stale)
    missing = sorted(rel for rel in originals if rel not in coverage.files) if not args.no_coverage else []
    if stale or (missing and coverage.files):
        print(f"⚠️  coverage is stale or missing for {', '.join(stale + missing)}: those mutants all run "
              f"(run `make coverage` to refresh)", file=sys.stderr)
    elif not coverage.files and not args.no_coverage:
        print("⚠️  no build/coverage/export.json: every mutant runs (run `make coverage` to skip unexecuted lines)",
              file=sys.stderr)
    for m in mutants:
        if coverage.executed(m.file, m.line, m.col) is False:
            m.status, m.detail = "uncovered", "no test executes this line"

    to_run = [m for m in mutants if m.status == "pending"]
    print(f"==> {len(mutants)} mutants in {len(originals)} file(s) ({scope_text}); "
          f"{len(mutants) - len(to_run)} on unexecuted lines, {len(to_run)} to run")
    if args.list:
        for m in mutants:
            print(f"  {m.file}:{m.line}:{m.col}  [{m.operator}] {m.original!r} -> {m.replacement!r}"
                  f"{'  (uncovered)' if m.status == 'uncovered' else ''}")
        return 0

    if to_run:
        ensure_engine_object()
        root = tempfile.mkdtemp(prefix="voiceboy-mutation-")
        try:
            jobs = max(1, min(args.jobs, len(to_run)))
            print(f"==> Building {jobs} worker(s) (one full build each, ~1 min)...")
            workers = [Worker(i, root) for i in range(jobs)]
            with concurrent.futures.ThreadPoolExecutor(jobs) as pool:
                list(pool.map(lambda w: w.setup(), workers))

            print("==> Checking the unmutated suite passes...")
            t0 = time.time()
            outcome, detail = workers[0].run_tests(timeout=600)
            clean_seconds = time.time() - t0
            if outcome != "passed":
                print(f"❌ The test suite fails without any mutation ({outcome}: {detail}); fix the tests first.",
                      file=sys.stderr)
                return 2
            timeout = clean_seconds * 3 + 15
            eta = len(to_run) * (clean_seconds + 5) / jobs / 60
            print(f"    clean run {clean_seconds:.0f}s; per-mutant timeout {timeout:.0f}s; worst case ~{eta:.0f} min")

            queue = list(to_run)
            lock = threading.Lock()
            done = [0]

            def drain(worker):
                while True:
                    with lock:
                        if not queue:
                            return
                        m = queue.pop(0)
                    run_mutant(worker, m, originals, timeout)
                    with lock:
                        done[0] += 1
                        mark = {"killed": "✓", "survived": "✗", "invalid": "·"}.get(m.status, "?")
                        print(f"  [{done[0]}/{len(to_run)}] {mark} {m.status:<8} {m.file}:{m.line}:{m.col} "
                              f"{m.original!r}->{m.replacement!r} ({m.seconds:.0f}s)", flush=True)

            with concurrent.futures.ThreadPoolExecutor(jobs) as pool:
                list(pool.map(drain, workers))
        finally:
            shutil.rmtree(root, ignore_errors=True)

    summary = summarize(mutants)
    report = text_report(mutants, summary, scope_text, args.threshold)
    os.makedirs(args.out_dir, exist_ok=True)
    with open(os.path.join(args.out_dir, "report.json"), "w") as f:
        json.dump({"generated_at": datetime.datetime.now().isoformat(timespec="seconds"), "scope": scope_text,
                   "threshold": args.threshold, "summary": summary,
                   "mutants": [m.to_dict() for m in mutants]}, f, indent=2)
    with open(os.path.join(args.out_dir, "report.txt"), "w") as f:
        f.write(report + "\n")
    print()
    print(report)
    print(f"\nReport: {os.path.relpath(args.out_dir, PROJECT_DIR)}/report.txt")

    if summary["score"] is not None and summary["score"] < args.threshold:
        print(f"❌ Mutation score {summary['score']}% is below {args.threshold}%.", file=sys.stderr)
        return 1
    print("✅ Mutation gate passed.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
