#!/usr/bin/env python3
"""
Churn × complexity hotspots for VoiceBoy's Swift sources.

Bugs collect where complicated code keeps changing. Complexity alone flags code that may be stable and
fine; churn alone flags simple config that changes a lot. Their product points at the code where the next
change is most likely to break something, which is where tests and mutation testing pay off most.

  file hotspot      = commits touching the file × its cyclomatic complexity (all decision points + 1)
  function hotspot  = commits touching the function (`git log -L`) × its cyclomatic complexity

Churn counts commits in the window given by --since (default: the whole history). Uncommitted changes
are not counted. This is a ranking for deciding where to look and what to mutation-test first, not a
pass/fail gate, so it always exits 0.

`--files-only N` prints just the top N file paths, one per line, for feeding other tools:
  python3 tools/mutation/mutate.py --files $(python3 tools/hotspots/hotspots.py --files-only 3)
"""

import argparse
import datetime
import json
import os
import subprocess
import sys

TOOLS_DIR = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(TOOLS_DIR, "crap"))
sys.path.insert(0, os.path.join(TOOLS_DIR, "size"))
import crap  # noqa: E402
import size  # noqa: E402

PROJECT_DIR = os.path.dirname(TOOLS_DIR)
SOURCES_DIR = size.SOURCES_DIR


def _git(*args):
    return subprocess.run(["git", *args], cwd=PROJECT_DIR, capture_output=True, text=True, check=True).stdout


def file_churn(since=None):
    """{file: {"commits": n, "lines": added+deleted}} following renames."""
    args = ["log", "--no-merges", "--numstat", "--format=@%H", "-M"]
    if since:
        args.append(f"--since={since}")
    out = _git(*args, "--", SOURCES_DIR)
    return parse_numstat(out)


def parse_numstat(out):
    churn = {}
    for line in out.splitlines():
        if not line or line.startswith("@"):
            continue
        parts = line.split("\t")
        if len(parts) != 3:
            continue
        added, deleted, path = parts
        if " => " in path:  # rename: count under the new name
            path = _rename_target(path)
        row = churn.setdefault(path, {"commits": 0, "lines": 0})
        row["commits"] += 1
        row["lines"] += (int(added) if added.isdigit() else 0) + (int(deleted) if deleted.isdigit() else 0)
    return churn


def _rename_target(path):
    """'a/{old => new}/b' or 'old => new' to the new path."""
    if "{" in path:
        pre, rest = path.split("{", 1)
        inner, post = rest.split("}", 1)
        return (pre + inner.split(" => ")[1] + post).replace("//", "/")
    return path.split(" => ")[1]


def function_commits(rel, start, end, since=None):
    args = ["log", "--no-merges", "--format=@%H", "-s", f"-L{start},{end}:{rel}"]
    if since:
        args.append(f"--since={since}")
    try:
        out = _git(*args)
    except subprocess.CalledProcessError:
        return 0
    return sum(1 for line in out.splitlines() if line.startswith("@"))


def committed_text(rel):
    try:
        return _git("show", f"HEAD:{rel}")
    except subprocess.CalledProcessError:
        return None


def analyze(since=None, top_files=10, top_functions=15):
    churn = file_churn(since)
    files = []
    for name in sorted(os.listdir(os.path.join(PROJECT_DIR, SOURCES_DIR))):
        rel = f"{SOURCES_DIR}/{name}"
        if not name.endswith(".swift"):
            continue
        with open(os.path.join(PROJECT_DIR, rel), encoding="utf-8") as f:
            complexity = crap.complexity_of_tokens(crap.lex_swift(f.read()))
        c = churn.get(rel, {"commits": 0, "lines": 0})
        files.append({"file": rel, "commits": c["commits"], "churned_lines": c["lines"],
                      "complexity": complexity, "score": c["commits"] * complexity})
    files.sort(key=lambda r: -r["score"])

    # Functions: measured on the committed version so `git log -L` line ranges match.
    candidates = []
    for row in files[:top_files]:
        text = committed_text(row["file"])
        if text is None:
            continue
        types, functions = {}, {}
        size.parse_file(row["file"], text, types, functions)
        candidates.extend(f for f in functions.values() if f["complexity"] > 1)
    candidates.sort(key=lambda f: -f["complexity"])
    funcs = []
    for f in candidates[:top_functions * 3]:  # git log -L is slow; only the most complex are worth it
        commits = function_commits(f["file"], f["line"], f["end_line"], since)
        funcs.append({**f, "commits": commits, "score": commits * f["complexity"]})
    funcs.sort(key=lambda r: -r["score"])
    return files, funcs[:top_functions]


def main(argv=None):
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--since", help="only count commits after this date (e.g. '6 months ago', 2026-01-01)")
    p.add_argument("--top", type=int, default=10, help="rows to show per table (default 10)")
    p.add_argument("--files-only", type=int, metavar="N", help="print only the top N file paths")
    p.add_argument("--out-json", default=os.path.join(PROJECT_DIR, "build", "hotspots", "report.json"))
    args = p.parse_args(argv)

    if args.files_only:
        churn = file_churn(args.since)
        rows = []
        for name in os.listdir(os.path.join(PROJECT_DIR, SOURCES_DIR)):
            rel = f"{SOURCES_DIR}/{name}"
            if name.endswith(".swift") and rel != "Sources/App/Main.swift":
                with open(os.path.join(PROJECT_DIR, rel), encoding="utf-8") as f:
                    cx = crap.complexity_of_tokens(crap.lex_swift(f.read()))
                rows.append((churn.get(rel, {"commits": 0})["commits"] * cx, rel))
        print("\n".join(rel for _, rel in sorted(rows, reverse=True)[:args.files_only]))
        return 0

    files, funcs = analyze(args.since, top_files=args.top, top_functions=args.top)
    os.makedirs(os.path.dirname(args.out_json), exist_ok=True)
    with open(args.out_json, "w") as f:
        json.dump({"generated_at": datetime.datetime.now().isoformat(timespec="seconds"), "since": args.since,
                   "files": files, "functions": funcs}, f, indent=2)

    window = f"since {args.since}" if args.since else "whole history"
    print(f"Hotspots (churn × complexity, {window})\n")
    print(f"  {'score':>6}  {'commits':>7}  {'complexity':>10}  file")
    for r in files[:args.top]:
        print(f"  {r['score']:>6}  {r['commits']:>7}  {r['complexity']:>10}  {r['file']}")
    print(f"\n  {'score':>6}  {'commits':>7}  {'complexity':>10}  function")
    for r in funcs:
        print(f"  {r['score']:>6}  {r['commits']:>7}  {r['complexity']:>10}  {r['name']}  {r['file']}:{r['line']}")
    print(f"\nReport: {os.path.relpath(args.out_json, PROJECT_DIR)}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
