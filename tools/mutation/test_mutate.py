#!/usr/bin/env python3
"""Tests for the mutation tool's pure parts. Run: python3 tools/mutation/test_mutate.py"""

import os
import sys
import unittest

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import mutate  # noqa: E402


def muts(src, operators=mutate.OPERATORS):
    return [(m.operator, m.original, m.replacement) for m in mutate.generate_mutants("X.swift", src, operators)]


class GenerationTests(unittest.TestCase):
    def test_binary_operators_are_swapped(self):
        self.assertEqual(muts("let a = b == c"), [("relational", "==", "!=")])
        self.assertEqual(muts("let a = b < c"), [("boundary", "<", "<=")])
        self.assertEqual(muts("let a = b && c"), [("logical", "&&", "||")])
        self.assertEqual(muts("x += 2"), [("arithmetic", "+=", "-=")])

    def test_generics_unary_minus_and_force_unwrap_are_left_alone(self):
        self.assertEqual(muts("let s: Set<Int> = []"), [])
        self.assertEqual(muts("x = -y"), [])
        self.assertEqual(muts("z = foo!"), [])

    def test_prefix_not_is_removed(self):
        self.assertEqual(muts("guard !a else { return }"), [("negation", "!", "")])
        self.assertEqual(muts("f(!a)"), [("negation", "!", "")])

    def test_booleans_and_zero_one(self):
        self.assertEqual(muts("x = true"), [("boolean", "true", "false")])
        self.assertEqual(muts("x = 0"), [("number", "0", "1")])
        self.assertEqual(muts("x = 7"), [])
        self.assertEqual(muts("x = .true"), [])

    def test_strings_comments_and_log_lines_are_skipped(self):
        self.assertEqual(muts('let s = "a < b"'), [])
        self.assertEqual(muts('let s = "\\(a == b)"'), [])
        self.assertEqual(muts("// a == b"), [])
        self.assertEqual(muts('print("x", a == b)'), [])
        self.assertEqual(muts("let c = a == b // mutation:ignore"), [])

    def test_operator_filter(self):
        self.assertEqual(muts("x = a == b && true", operators=("boolean",)), [("boolean", "true", "false")])

    def test_apply_replaces_exactly_one_token(self):
        src = "if a == b && c == d {}"
        ms = mutate.generate_mutants("X.swift", src)
        self.assertEqual([m.apply(src) for m in ms],
                         ["if a != b && c == d {}", "if a == b || c == d {}", "if a == b && c != d {}"])

    def test_multiline_offsets(self):
        src = "let x = 1\nfunc f() {\n    return a >= b\n}\n"
        (m,) = [m for m in mutate.generate_mutants("X.swift", src) if m.operator == "boundary"]
        self.assertEqual((m.line, m.col), (3, 14))
        self.assertIn("a > b", m.apply(src))


class DiffTests(unittest.TestCase):
    def test_changed_lines_from_unified_zero_diff(self):
        diff = ("diff --git a/Sources/App/A.swift b/Sources/App/A.swift\n"
                "--- a/Sources/App/A.swift\n+++ b/Sources/App/A.swift\n"
                "@@ -3 +3 @@\n-x\n+y\n@@ -10,0 +11,2 @@\n+a\n+b\n@@ -20,2 +22,0 @@\n-c\n-d\n"
                "diff --git a/Sources/App/B.swift b/Sources/App/B.swift\n"
                "--- a/Sources/App/B.swift\n+++ /dev/null\n@@ -1 +0,0 @@\n-gone\n")
        self.assertEqual(mutate.parse_changed_lines(diff), {"Sources/App/A.swift": {3, 11, 12}})


class SummaryTests(unittest.TestCase):
    def test_score_counts_uncovered_as_not_killed_and_ignores_invalid(self):
        ms = mutate.generate_mutants("X.swift", "a == b; c == d; e == f; g == h; i == j")
        for m, s in zip(ms, ["killed", "killed", "survived", "uncovered", "invalid"]):
            m.status = s
        summary = mutate.summarize(ms)
        self.assertEqual(summary["score"], 50.0)
        self.assertEqual(summary["invalid"], 1)


class CoverageTests(unittest.TestCase):
    def test_executed_uses_last_counted_segment(self):
        cov = mutate.Coverage("")
        cov.files["A.swift"] = [(1, 1, 5, True), (3, 5, 0, True), (3, 20, 2, True), (4, 1, 0, False)]
        self.assertTrue(cov.executed("A.swift", 2, 1))
        self.assertFalse(cov.executed("A.swift", 3, 10))
        self.assertTrue(cov.executed("A.swift", 5, 1))
        self.assertIsNone(cov.executed("B.swift", 1, 1))


if __name__ == "__main__":
    unittest.main()
