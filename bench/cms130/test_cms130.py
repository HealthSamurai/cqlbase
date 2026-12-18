"""Unit tests for the preparation and comparison code. They need no downloads."""
import unittest

from compare import MAIN, compare, reported_groups
from inventory import Inventory
from prepare import GROUPS, differences, index
from variants import VARIANTS, build


def groups(*values):
    return dict(zip(GROUPS, values))


def row(*values):
    names = ("Initial Population", "Denominator", "Denominator Exclusions", "Numerator")
    return {MAIN + name: value for name, value in zip(names, values)}


class Scoring(unittest.TestCase):
    def test_exclusion_removes_a_true_numerator(self):
        self.assertEqual(reported_groups(groups(True, True, True, True)), groups(1, 1, 1, 0))
        self.assertEqual(reported_groups(groups(True, True, False, True)), groups(1, 1, 0, 1))

    def test_groups_outside_the_initial_population_do_not_count(self):
        self.assertEqual(reported_groups(groups(False, True, True, True)), groups(0, 0, 0, 0))

    def test_null_is_not_a_member(self):
        self.assertEqual(reported_groups(groups(None, None, True, True)), groups(0, 0, 0, 0))
        self.assertEqual(reported_groups(groups(True, True, None, True)), groups(1, 1, 0, 1))

    def test_unknown_values_are_not_zero(self):
        unknown = "unsupported"
        self.assertEqual(reported_groups(groups("missing", "missing", "missing", "missing")), groups(*[unknown] * 4))
        self.assertEqual(reported_groups(groups(True, True, {"unsupported": "Overlaps"}, True)),
                         groups(1, 1, unknown, unknown))
        # The patient is outside the population, or is excluded, whatever the unknown value is.
        self.assertEqual(reported_groups(groups(False, "missing", "missing", "missing")), groups(0, 0, 0, 0))
        self.assertEqual(reported_groups(groups(True, True, True, "missing")), groups(1, 1, 1, 0))

    def test_other_values_are_not_booleans(self):
        self.assertEqual(reported_groups(groups(1, True, False, False))["initial-population"], "unsupported")
        self.assertEqual(reported_groups(groups([], True, False, False))["initial-population"], "unsupported")


class Comparison(unittest.TestCase):
    expected = {"p": dict(case="c", groups=groups(1, 1, 1, 0))}

    def statuses(self, values, expected=None):
        return [r["status"] for r in compare(values, expected or self.expected)]

    def test_statuses(self):
        self.assertEqual(self.statuses({"p": row(True, True, True, True)}), ["match"] * 4)
        self.assertEqual(self.statuses({"p": row(True, True, False, False)}), ["match", "match", "MISMATCH", "match"])

    def test_missing_patient_is_unsupported(self):
        self.assertEqual(self.statuses({}), ["unsupported"] * 4)

    def test_unknown_patient_is_an_error(self):
        with self.assertRaises(ValueError):
            compare({"q": {}}, self.expected)

    def test_raw_null_differs_from_false(self):
        expected = {"p": dict(case="c", raw=groups(None, None, False, False), groups=groups(0, 0, 0, 0))}
        self.assertEqual(self.statuses({"p": row(None, None, False, False)}, expected), ["match"] * 4)
        self.assertEqual(self.statuses({"p": row(False, None, False, False)}, expected)[0], "MISMATCH")


class Preparation(unittest.TestCase):
    def test_reports_cannot_enter_the_input(self):
        with self.assertRaisesRegex(ValueError, "not clinical input"):
            index([dict(resourceType="MeasureReport", id="r")])

    def test_duplicates_are_rejected(self):
        with self.assertRaisesRegex(ValueError, "Duplicate"):
            index([dict(resourceType="Patient", id="p")] * 2)

    def test_differences(self):
        self.assertEqual(list(differences(dict(a=[1, 2], b=1), dict(a=[1, 3], c=True))),
                         [("a[1]", 2, 3), ("b", 1, None), ("c", None, True)])
        self.assertEqual(list(differences(dict(a=1), dict(a=True))), [("a", 1, True)])


class Reachability(unittest.TestCase):
    def test_follows_references_once_and_ignores_unused_definitions(self):
        def named(name):
            return dict(type="NamedTypeSpecifier", name=name)
        library = dict(
            identifier=dict(version="1"), statements={"def": [
                dict(name="A", expression=dict(type="And", operand=[
                    dict(type="ExpressionRef", name="B"), dict(type="ExpressionRef", name="B")])),
                dict(name="B", expression=dict(type="FunctionRef", name="f", signature=[named("Integer")],
                                               operand=[dict(type="Null")])),
                dict(name="Unused", expression=dict(type="Overlaps")),
                dict(type="FunctionDef", name="f", expression=dict(type="Not"),
                     operand=[dict(name="x", operandTypeSpecifier=named("Integer"))]),
                dict(type="FunctionDef", name="f", expression=dict(type="Exists"),
                     operand=[dict(name="x", operandTypeSpecifier=named("String"))])]})
        found = Inventory(dict(L=library)).reach("L", "A")
        self.assertEqual(found["nodes"], {"ExpressionRef": 2, "And": 1, "FunctionRef": 1, "Null": 1, "Not": 1})
        self.assertEqual(found["functions"], ["L.f(Integer)"])


class Variants(unittest.TestCase):
    def test_reported_values_follow_from_the_raw_values(self):
        for name, (_, raw, reported) in VARIANTS.items():
            with self.subTest(name):
                self.assertEqual(reported_groups(groups(*raw)), groups(*reported))

    def test_every_variant_is_separate(self):
        patient = "007ec5f1-08cf-474a-a472-f6a92cca4b79"
        subject = dict(reference="Patient/" + patient)
        clinical = [dict(resourceType="Patient", id=patient, birthDate="1980-12-31"),
                    dict(resourceType="Encounter", id="e", subject=subject, status="finished", period={},
                         type=[dict(coding=[dict(system="s", code="c")])]),
                    dict(resourceType="Observation", id="o", subject=subject),
                    dict(resourceType="Procedure", id="ae1fd459-e0d4-4493-b67d-92084e4cad72", subject={})]
        resources, expected = build(clinical)
        self.assertEqual({r["id"] for r in resources.values() if r["resourceType"] == "Patient"}, set(expected))
        self.assertEqual(clinical[0]["birthDate"], "1980-12-31")


if __name__ == "__main__":
    unittest.main()
