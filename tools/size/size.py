#!/usr/bin/env python3
"""
Size and cohesion metrics for VoiceBoy's Swift sources.

Measured (code lines = lines holding at least one token; comments and blank lines do not count):
  file      code lines
  type      code lines (its own, extensions merged, nested types excluded), stored instance properties,
            LCOM4
  function  code lines of the body (functions, initializers, computed properties)

LCOM4 (lack of cohesion): the instance methods of a type form a graph; two methods are connected when one
calls the other or both use the same stored property. LCOM4 is the number of connected parts. 1 means the
type does one job; 3 means it is three unrelated jobs sharing a name and should probably be split. Static
members are left out: they share no instance state by definition.

Gate: each metric has a limit. Compared against tools/size/baseline.json, the run fails (exit 1) when an
item over its limit is new or got worse. Existing items over the limit are reported, not failed, so the
gate can be adopted today and only stops things getting worse.
"""

import argparse
import datetime
import json
import os
import re
import sys

TOOLS_DIR = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(TOOLS_DIR, "crap"))
import crap  # noqa: E402  (shared Swift lexer)

PROJECT_DIR = os.path.dirname(TOOLS_DIR)
SOURCES_DIR = "Sources/App"

LIMITS = {
    "file_lines": 400,
    "type_lines": 300,
    "type_properties": 12,
    "type_lcom4": 2,
    "function_lines": 50,
}

TYPE_KEYWORDS = {"class", "struct", "enum", "actor", "extension", "protocol"}
MEMBER_FUNCS = {"func", "init", "deinit", "subscript"}
STATIC_MODIFIERS = {"static", "class"}
# Synchronisation members (a serial queue, a lock) are touched by every method of a thread-safe type. They
# link methods by plumbing, not by shared purpose, so LCOM4 ignores them.
INFRASTRUCTURE = re.compile(r"(queue|lock|mutex|semaphore)$", re.IGNORECASE)


# ---------------------------------------------------------------------------------------------------
# Parsing
# ---------------------------------------------------------------------------------------------------

def _matching_brace(tokens, i):
    """Index of the `}` closing the `{` at tokens[i]."""
    depth = 0
    for j in range(i, len(tokens)):
        if tokens[j].kind == "punct":
            if tokens[j].text == "{":
                depth += 1
            elif tokens[j].text == "}":
                depth -= 1
                if depth == 0:
                    return j
    return len(tokens) - 1


def _next_brace(tokens, i, stop_texts=()):
    """Index of the next `{` from i, or None when a token in stop_texts comes first."""
    paren = 0
    for j in range(i, len(tokens)):
        t = tokens[j]
        if t.kind == "punct" and t.text in "([":
            paren += 1
        elif t.kind == "punct" and t.text in ")]":
            paren -= 1
        elif paren == 0 and t.kind == "punct" and t.text == "{":
            return j
        elif paren == 0 and (t.text in stop_texts or (t.kind == "punct" and t.text == "}")):
            return None
    return None


def _is_type_decl(tokens, i):
    t = tokens[i]
    if t.kind != "id" or t.text not in TYPE_KEYWORDS:
        return False
    prev = tokens[i - 1] if i > 0 else None
    if prev is not None and prev.text == ".":
        return False
    nxt = tokens[i + 1] if i + 1 < len(tokens) else None
    return nxt is not None and nxt.kind == "id"


def _type_name(tokens, i):
    """Name after a type keyword; dotted names (`extension A.B`) are joined."""
    parts = [tokens[i + 1].text]
    j = i + 2
    while j + 1 < len(tokens) and tokens[j].text == "." and tokens[j + 1].kind == "id" and not tokens[j].space_before:
        parts.append(tokens[j + 1].text)
        j += 2
    return ".".join(parts)


def _has_static_modifier(tokens, i):
    """`static` / `class` modifier on the same line before tokens[i]."""
    j = i - 1
    while j >= 0 and tokens[j].line == tokens[i].line and not (tokens[j].kind == "punct" and tokens[j].text in "{};"):
        if tokens[j].text in STATIC_MODIFIERS:
            return True
        j -= 1
    return False


class TypeInfo:
    def __init__(self, name, kind, file, line):
        self.name = name
        self.kind = kind
        self.file = file
        self.line = line
        self.code_lines = set()  # (file, line)
        self.properties = set()  # stored instance properties
        self.methods = {}  # name -> list of body token lists (instance methods and computed properties)
        self.static_members = 0

    def add_method(self, name, body):
        self.methods.setdefault(name, []).append(body)


def parse_file(rel, text, types, functions):
    """Fill `types` (name -> TypeInfo, shared across files so extensions merge) and `functions`."""
    tokens = crap.lex_swift(text)
    # scope stack entries: (kind, closing index, owner TypeInfo or None)
    stack = []
    owner_at = [None] * len(tokens)  # innermost type owning each token
    i = 0
    while i < len(tokens):
        while stack and i > stack[-1][1]:
            stack.pop()
        current = stack[-1][2] if stack else None
        owner_at[i] = current
        t = tokens[i]

        if _is_type_decl(tokens, i):
            name = _type_name(tokens, i)
            if t.text != "extension" and current is not None:
                name = f"{current.name}.{name}"
            brace = _next_brace(tokens, i + 2)
            if brace is not None:
                info = types.get(name)
                if info is None:
                    info = types[name] = TypeInfo(name, t.text, rel, t.line)
                elif info.kind == "extension" and t.text != "extension":
                    # The extension was read first (file order); the declaration names the type.
                    info.kind, info.file, info.line = t.text, rel, t.line
                close = _matching_brace(tokens, brace)
                stack.append(("type", close, info))
                for k in range(i, brace + 1):
                    owner_at[k] = current
                i = brace + 1
                continue

        in_type_body = current is not None and stack and stack[-1][0] == "type"
        if in_type_body and current.kind != "protocol" and t.kind in ("kw", "id") and (
                t.text in MEMBER_FUNCS or t.text in ("var", "let")):
            prev = tokens[i - 1] if i > 0 else None
            if prev is not None and prev.text == ".":
                i += 1
                continue
            is_static = _has_static_modifier(tokens, i)
            if t.text in MEMBER_FUNCS:
                name = t.text if t.text != "func" else (tokens[i + 1].text if i + 1 < len(tokens) else "?")
                brace = _next_brace(tokens, i + 1)
                if brace is not None:
                    close = _matching_brace(tokens, brace)
                    body = tokens[brace + 1:close]
                    _record_function(rel, current, name, tokens, i, brace, close, functions)
                    if is_static:
                        current.static_members += 1
                    else:
                        current.add_method(name, body)
                    for k in range(i, close + 1):
                        owner_at[k] = current
                    stack.append(("func", close, current))
                    i = close + 1
                    continue
            else:
                name = tokens[i + 1].text if i + 1 < len(tokens) else "?"
                brace = _next_brace(tokens, i + 1, stop_texts=("=",))
                same_decl = brace is not None and _declaration_continues(tokens, i, brace)
                if same_decl and t.text == "var":
                    close = _matching_brace(tokens, brace)
                    body = tokens[brace + 1:close]
                    _record_function(rel, current, name, tokens, i, brace, close, functions)
                    if is_static:
                        current.static_members += 1
                    else:
                        current.add_method(name, body)
                    for k in range(i, close + 1):
                        owner_at[k] = current
                    stack.append(("func", close, current))
                    i = close + 1
                    continue
                if is_static:
                    current.static_members += 1
                else:
                    current.properties.add(name)

        if t.kind == "punct" and t.text == "{":
            stack.append(("block", _matching_brace(tokens, i), current))
        i += 1

    for t, owner in zip(tokens, owner_at):
        if owner is not None:
            owner.code_lines.add((rel, t.line))
    return len({t.line for t in tokens})


def _declaration_continues(tokens, start, brace):
    """True when the `{` belongs to this property (computed), not to a later statement."""
    for k in range(start + 1, brace):
        if tokens[k].kind == "kw" and tokens[k].text in ("var", "let", "func"):
            return False
    return True


def _record_function(rel, owner, name, tokens, start, brace, close, functions):
    lines = {t.line for t in tokens[brace + 1:close]}
    key = f"{rel}::{owner.name}.{name}"
    # Overloads share a key; keep the largest so the ratchet tracks the worst.
    prev = functions.get(key)
    if prev is None or len(lines) > prev["lines"]:
        functions[key] = {"file": rel, "line": tokens[start].line, "end_line": tokens[close].line,
                          "name": f"{owner.name}.{name}", "lines": len(lines),
                          "complexity": crap.complexity_of_tokens(tokens[brace + 1:close])}


# ---------------------------------------------------------------------------------------------------
# Cohesion
# ---------------------------------------------------------------------------------------------------

def _references(body, names):
    found = set()
    for k, t in enumerate(body):
        if t.kind != "id" or t.text not in names:
            continue
        prev = body[k - 1] if k > 0 else None
        if prev is not None and prev.text == ".":
            before = body[k - 2] if k > 1 else None
            if before is None or before.text != "self":
                continue
        found.add(t.text)
    return found


def lcom4(info):
    methods = list(info.methods)
    if not methods:
        return 0
    parent = {m: m for m in methods}

    def find(x):
        while parent[x] != x:
            parent[x] = parent[parent[x]]
            x = parent[x]
        return x

    def union(a, b):
        parent[find(a)] = find(b)

    users = {}
    method_set = set(methods)
    state = {p for p in info.properties if not INFRASTRUCTURE.search(p)}
    for m, bodies in info.methods.items():
        for body in bodies:
            for ref in _references(body, state | method_set):
                if ref in method_set and ref != m:
                    union(m, ref)
                elif ref in state:
                    users.setdefault(ref, []).append(m)
    for ms in users.values():
        for other in ms[1:]:
            union(ms[0], other)
    return len({find(m) for m in methods})


# ---------------------------------------------------------------------------------------------------
# Measurement, baseline and gate
# ---------------------------------------------------------------------------------------------------

def measure(project_dir=PROJECT_DIR, files=None):
    if files is None:
        src = os.path.join(project_dir, SOURCES_DIR)
        files = [f"{SOURCES_DIR}/{n}" for n in sorted(os.listdir(src)) if n.endswith(".swift")]
    types, functions, file_rows = {}, {}, {}
    for rel in files:
        with open(os.path.join(project_dir, rel), encoding="utf-8") as f:
            text = f.read()
        file_rows[rel] = {"file": rel, "lines": parse_file(rel, text, types, functions)}
    type_rows = {}
    for name, info in types.items():
        if info.kind == "protocol":
            continue
        type_rows[name] = {
            "name": name, "kind": info.kind, "file": info.file, "line": info.line,
            "lines": len(info.code_lines), "properties": len(info.properties),
            "methods": len(info.methods), "static_members": info.static_members, "lcom4": lcom4(info),
        }
    return {"files": file_rows, "types": type_rows, "functions": functions}


CHECKS = (
    # (metric id, section, field)
    ("file_lines", "files", "lines"),
    ("type_lines", "types", "lines"),
    ("type_properties", "types", "properties"),
    ("type_lcom4", "types", "lcom4"),
    ("function_lines", "functions", "lines"),
)


def evaluate(data, baseline, limits):
    """Rows over a limit, each flagged new / worse / same / better against the baseline."""
    rows = []
    for metric, section, field in CHECKS:
        limit = limits[metric]
        old_section = (baseline or {}).get(section, {})
        for key, row in data[section].items():
            value = row[field]
            if value <= limit:
                continue
            old = old_section.get(key, {}).get(field)
            if old is None:
                state = "new"
            elif value > old:
                state = "worse"
            elif value < old:
                state = "better"
            else:
                state = "same"
            rows.append({"metric": metric, "key": key, "value": value, "limit": limit, "baseline": old,
                         "state": state, "file": row.get("file"), "line": row.get("line")})
    rows.sort(key=lambda r: (r["state"] not in ("new", "worse"), r["metric"], -r["value"]))
    return rows


def print_report(rows, data, has_baseline):
    labels = {"file_lines": "file lines", "type_lines": "type lines", "type_properties": "stored properties",
              "type_lcom4": "LCOM4", "function_lines": "function lines"}
    failing = [r for r in rows if r["state"] in ("new", "worse")]
    print(f"Size & cohesion: {len(data['files'])} files, {len(data['types'])} types, "
          f"{len(data['functions'])} functions")
    if rows:
        print()
        for r in rows:
            where = f"{r['file']}:{r['line']}" if r.get("line") else r["file"]
            was = "" if r["baseline"] is None else f" (baseline {r['baseline']})"
            flag = {"new": "NEW  ", "worse": "WORSE", "same": "     ", "better": "less "}[r["state"]]
            name = r["key"].split("::")[-1]
            suffix = "" if name == where else f"  {where}"
            print(f"  {flag} {labels[r['metric']]:<17} {r['value']:>5} > {r['limit']:<4} {name}{was}{suffix}")
    print()
    if not has_baseline:
        print("No baseline yet: run `make size-baseline` to record the current state.")
    return failing


def main(argv=None):
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--baseline", action="store_true", help="write tools/size/baseline.json from the current code")
    p.add_argument("--baseline-json", default=os.path.join(TOOLS_DIR, "size", "baseline.json"))
    p.add_argument("--out-json", default=os.path.join(PROJECT_DIR, "build", "size", "report.json"))
    for metric, default in LIMITS.items():
        p.add_argument(f"--{metric.replace('_', '-')}", type=int, default=default, dest=metric,
                       help=f"limit (default {default})")
    args = p.parse_args(argv)
    limits = {m: getattr(args, m) for m in LIMITS}

    data = measure()
    data["limits"] = limits
    data["generated_at"] = datetime.datetime.now().isoformat(timespec="seconds")

    if args.baseline:
        with open(args.baseline_json, "w") as f:
            json.dump(data, f, indent=2, sort_keys=True)
            f.write("\n")
        print_report(evaluate(data, data, limits), data, True)
        print(f"✅ Baseline written: {os.path.relpath(args.baseline_json, PROJECT_DIR)}")
        return 0

    baseline = None
    if os.path.isfile(args.baseline_json):
        with open(args.baseline_json) as f:
            baseline = json.load(f)
    rows = evaluate(data, baseline, limits)
    os.makedirs(os.path.dirname(args.out_json), exist_ok=True)
    with open(args.out_json, "w") as f:
        json.dump({**data, "violations": rows}, f, indent=2)
    failing = print_report(rows, data, baseline is not None)
    if baseline is not None and failing:
        print(f"❌ {len(failing)} item(s) over a limit are new or bigger than in the baseline. Split them, "
              f"or (only with a human's approval) accept them with `make size-baseline`.", file=sys.stderr)
        return 1
    print("✅ Size gate passed: nothing over a limit is new or worse.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
