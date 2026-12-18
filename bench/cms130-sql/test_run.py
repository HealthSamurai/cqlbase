"""Check the parts that replace Aidbox. The projection tests start their own disposable container."""
import copy
import re
import subprocess
import unittest
from pathlib import Path

import run

HERE = Path(__file__).resolve().parent
SOURCE = run.Source(HERE / "work/source")
LOINC, SNOMED = "http://loinc.org", "http://snomed.info/sct"
SUBJECT = {"reference": "Patient/p1"}


def code(system, *codes):
    return {"coding": [{"system": system, "code": value} for value in codes]}


class Composition(unittest.TestCase):
    def test_library_matches_the_pinned_measure_sql(self):
        """The per-patient Library must be the published measure, apart from the documented transport changes."""
        def lines(sql):
            return [line.strip() for line in sql.splitlines() if line.strip() and not line.strip().startswith("--")]
        measure = SOURCE.text("sql/measures/cms130/02-cms130-measure.sql")
        for name, date in (("start", "2026-01-01T00:00:00Z"), ("end", "2026-12-31T23:59:59Z")):
            measure = measure.replace(f"'{date}'", f"((:period_{name})::text || '{date[10:]}')")
        expected = [line for line in lines(measure) if "LATERAL shared_" not in line]
        expected[0] = expected[0].replace("WITH ", ", ")
        actual = lines(run.library_sql(SOURCE.resources[run.CANONICAL + "Library/cms130-per-patient"]))

        def ctes(sql_lines):
            return sql_lines[:len(sql_lines) - 1 - sql_lines[::-1].index("SELECT")]
        self.assertGreater(len(ctes(expected)), 100)
        self.assertEqual(ctes(actual), ctes(expected))

    def test_bind_changes_only_parameters(self):
        sql = "-- a :period_start comment\nSELECT ':period_end', x::text, :period_end"
        self.assertEqual(run.bind(sql), "-- a :period_start comment\nSELECT ':period_end', x::text, DATE '2026-12-31'")
        with self.assertRaises(KeyError):
            run.bind("SELECT :other")

    def test_every_dependency_is_included(self):
        sql = SOURCE.library("cms130-per-patient")
        for label in ("hospice", "palliative", "nursing_home", "advanced_illness_frailty"):
            self.assertIn(f'"{label}" AS (', sql)
        self.assertNotRegex(re.sub(r"--[^\n]*|'[^']*'", "", sql), r"(?<!:):[a-z]")

    def test_unsupported_view_fails(self):
        view = SOURCE.resources[run.CANONICAL + "ViewDefinition/condition-flat"]
        for change in ({"where": []}, {"select": [{"unionAll": []}]},
                       {"select": [{"column": [{"name": "x", "path": "code.where(a = 'b')"}]}]},
                       {"select": [{"column": [{"name": "x", "path": "code.last()"}]}]}):
            with self.subTest(change), self.assertRaises(ValueError):
                run.compile_view(copy.deepcopy(view) | change)


class Projection(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.database = cls.enterClassContext(run.Database())
        cls.database.run(run.SETUP)

    def load(self, *resources):
        run.load_resources(self.database, SOURCE, resources)

    def rows(self, sql):
        return self.database.rows(sql)

    def wrapper(self, name, columns):
        sql = run.compose(SOURCE.resources[f"{run.CANONICAL}Library/view-{name}-flat"], SOURCE.resources)
        return self.rows(f"SELECT {columns} FROM (\n{sql}\n) w ORDER BY 1, 2, 3")

    def test_observation_choices_and_codings(self):
        period = {"start": "2026-01-01T00:00:00+02:00", "end": "2026-01-02T00:00:00.500Z"}
        self.load(
            {"resourceType": "Observation", "id": "a", "subject": SUBJECT, "code": code(LOINC, "1", "2"),
             "effectivePeriod": period, "valueCodeableConcept": code(SNOMED, "x", "y")},
            {"resourceType": "Observation", "id": "b", "subject": {"reference": "Group/p1"}, "code": {"text": "none"},
             "effectiveDateTime": "2026-03-01T00:00:00Z", "valueString": "text"},
            {"resourceType": "Observation", "id": "c", "subject": SUBJECT, "code": code(LOINC, "3")})
        columns = ("id", "code", "value_code", "patient_id", "has_value", "effective_start", "effective_end")
        rows = [tuple(row.values()) for row in self.wrapper("observation", ", ".join(columns))]
        start, end = "2025-12-31T22:00:00+00:00", "2026-01-02T00:00:00.5+00:00"
        march = "2026-03-01T00:00:00+00:00"
        self.assertEqual(rows, [("a", c, v, "p1", True, start, end) for c in "12" for v in "xy"]
                         + [("b", None, None, None, True, march, march), ("c", "3", None, "p1", False, None, None)])

    def test_other_wrappers(self):
        instant = "2026-05-01T00:00:00+00:00"
        self.load(
            {"resourceType": "Encounter", "id": "e", "subject": SUBJECT, "type": [code(SNOMED, "1"), code(SNOMED, "2")],
             "class": {"code": "AMB"}, "period": {"start": instant},
             "hospitalization": {"dischargeDisposition": code(SNOMED, "d1", "d2")}},
            {"resourceType": "DeviceRequest", "id": "d", "subject": SUBJECT, "codeCodeableConcept": code(SNOMED, "w")},
            {"resourceType": "MedicationRequest", "id": "m", "subject": SUBJECT, "authoredOn": instant,
             "medicationCodeableConcept": code("rx", "9"), "dispenseRequest": {"validityPeriod": {"end": instant}}},
            {"resourceType": "Procedure", "id": "pr", "subject": SUBJECT, "performedDateTime": instant})

        def values(name, columns):
            return [tuple(row.values()) for row in self.wrapper(name, columns)]
        self.assertEqual(values("encounter", "type_code, discharge_code, class_code, period_start, period_end"),
                         [("1", "d1", "AMB", instant, None), ("2", "d1", "AMB", instant, None)])
        self.assertEqual(values("devicerequest", "id, code, patient_id"), [("d", "w", "p1")])
        self.assertEqual(values("medicationrequest", "med_system, med_code, validity_start, validity_end, authored_on"),
                         [("rx", "9", None, instant, instant)])
        self.assertEqual(values("procedure", "id, code, has_outcome, performed_start, performed_end"),
                         [("pr", None, "false", instant, instant)])

    def test_partial_date_fails(self):
        self.load({"resourceType": "Condition", "id": "c", "subject": SUBJECT, "onsetDateTime": "2026"})
        with self.assertRaisesRegex(RuntimeError, "does not support"):
            self.wrapper("condition", "id, code, onset_date")

    def test_two_values_in_one_column_fail(self):
        with self.assertRaisesRegex(RuntimeError, "More than one value"):
            self.rows("SELECT bench.single('[1, 2]')")


class Cleanup(unittest.TestCase):
    def test_container_is_removed_after_an_error(self):
        database = run.Database()
        with self.assertRaises(RuntimeError), database:
            database.run("SELECT broken")
        names = subprocess.run(["docker", "ps", "--all", "--format", "{{.Names}}"], capture_output=True, text=True)
        self.assertNotIn(database.name, names.stdout)


if __name__ == "__main__":
    unittest.main()
