#!/usr/bin/env python3
"""Tests for the size and cohesion tool. Run: python3 tools/size/test_size.py"""

import os
import sys
import unittest

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import size  # noqa: E402


def parse(*sources):
    types, functions = {}, {}
    for i, src in enumerate(sources):
        size.parse_file(f"F{i}.swift", src, types, functions)
    return types, functions


class ParseTests(unittest.TestCase):
    def test_stored_vs_computed_vs_static(self):
        types, _ = parse("""
class A {
    var a = 1
    let b: Int
    var c: Int { a + 1 }
    var d: Int = 0 { didSet { print(d) } }
    static var e = 2
    static func f() {}
    func g() {}
}""")
        a = types["A"]
        self.assertEqual(a.properties, {"a", "b", "d"})
        self.assertEqual(set(a.methods), {"c", "g"})
        self.assertEqual(a.static_members, 2)

    def test_extensions_merge_and_nested_types_are_separate(self):
        types, _ = parse("extension A { func later() {} }",
                         "struct A { var x = 0\n struct Inner { var y = 0 } }")
        self.assertEqual(types["A"].kind, "struct")
        self.assertEqual(types["A"].file, "F1.swift")
        self.assertIn("later", types["A"].methods)
        self.assertEqual(types["A.Inner"].properties, {"y"})
        self.assertNotIn("y", types["A"].properties)

    def test_class_modifier_is_not_a_type(self):
        types, _ = parse("class A { class func make() {} }")
        self.assertEqual(list(types), ["A"])
        self.assertEqual(types["A"].static_members, 1)

    def test_function_lines_and_complexity(self):
        _, functions = parse("struct A {\n func f() {\n  if a {\n   b()\n  }\n }\n}")
        f = functions["F0.swift::A.f"]
        self.assertEqual((f["line"], f["end_line"], f["lines"], f["complexity"]), (2, 6, 3, 2))


class CohesionTests(unittest.TestCase):
    def lcom(self, src, name="A"):
        types, _ = parse(src)
        return size.lcom4(types[name])

    def test_shared_property_joins_methods(self):
        self.assertEqual(self.lcom("class A { var x = 0\n func f() { x += 1 }\n func g() { print(self.x) } }"), 1)

    def test_unrelated_methods_split(self):
        self.assertEqual(self.lcom("class A { var x = 0\n var y = 0\n func f() { x += 1 }\n func g() { y += 1 } }"), 2)

    def test_calls_join_methods(self):
        self.assertEqual(self.lcom("class A { var x = 0\n var y = 0\n func f() { x += 1; g() }\n func g() { y += 1 } }"), 1)

    def test_locks_and_queues_do_not_join(self):
        src = ("class A { let queue = Q()\n let stateLock = L()\n var x = 0\n var y = 0\n"
               " func f() { queue.sync { x += 1 } }\n func g() { stateLock.lock(); y += 1 } }")
        self.assertEqual(self.lcom(src), 2)

    def test_other_objects_members_are_not_ours(self):
        self.assertEqual(self.lcom("class A { var x = 0\n var y = 0\n func f() { x += 1 }\n func g() { other.x = y } }"), 2)


class GateTests(unittest.TestCase):
    def test_only_new_or_worse_items_over_the_limit_fail(self):
        limits = dict(size.LIMITS, function_lines=10)
        empty = {"files": {}, "types": {}}
        base = {**empty, "functions": {"a": {"lines": 20}, "b": {"lines": 20}, "c": {"lines": 20}}}
        now = {**empty, "functions": {"a": {"lines": 20}, "b": {"lines": 25}, "c": {"lines": 15},
                                      "d": {"lines": 30}, "e": {"lines": 5}}}
        states = {r["key"]: r["state"] for r in size.evaluate(now, base, limits)}
        self.assertEqual(states, {"a": "same", "b": "worse", "c": "better", "d": "new"})


if __name__ == "__main__":
    unittest.main()
