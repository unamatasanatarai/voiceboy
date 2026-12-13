#!/usr/bin/env python3
"""Tests for the hotspot tool. Run: python3 tools/hotspots/test_hotspots.py"""

import os
import sys
import unittest

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import hotspots  # noqa: E402


class NumstatTests(unittest.TestCase):
    def test_counts_commits_and_lines_per_file(self):
        out = "@c1\n\n3\t1\tSources/App/A.swift\n10\t0\tSources/App/B.swift\n@c2\n\n2\t2\tSources/App/A.swift\n"
        self.assertEqual(hotspots.parse_numstat(out), {
            "Sources/App/A.swift": {"commits": 2, "lines": 8},
            "Sources/App/B.swift": {"commits": 1, "lines": 10},
        })

    def test_renames_count_under_the_new_name(self):
        out = "@c1\n1\t1\tSources/App/{Old.swift => New.swift}\n@c2\n2\t0\tSources/App/New.swift\n"
        self.assertEqual(hotspots.parse_numstat(out), {"Sources/App/New.swift": {"commits": 2, "lines": 4}})
        self.assertEqual(hotspots._rename_target("a/{b => }/c.swift"), "a/c.swift")
        self.assertEqual(hotspots._rename_target("Old.swift => New.swift"), "New.swift")

    def test_binary_files_count_commits_not_lines(self):
        self.assertEqual(hotspots.parse_numstat("@c\n-\t-\timg.png\n"), {"img.png": {"commits": 1, "lines": 0}})


if __name__ == "__main__":
    unittest.main()
