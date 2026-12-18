import json
import unittest

from run import (CODE, DURATION_URL, LOOPBACK, ROOT, CheckFailed, batches, busy_ticks, cases, check,
                 compile_totals, listeners, member_ids, read_report)

HEADER = "  sl  local_address rem_address   st tx_queue rx_queue tr tm->when retrnsmt   uid  timeout inode\n"


def row(address, state="0A"):
    return f"   0: {address}:46A0 00000000:0000 {state} 00000000:00000000 00:00000000 00000000  1001        0 42 1\n"


def listing(*references):
    return {"id": "x", "entry": [{"item": {"reference": reference}} for reference in references]}


def report(**changes):
    return {"status": "complete", "type": "summary",
            "extension": [{"url": DURATION_URL, "valueQuantity": {"code": "s", "value": 0.002}}],
            "group": [{"population": [{"count": 2}]}]} | changes


class Sockets(unittest.TestCase):
    def test_only_listening_rows(self):
        table = HEADER + row("0100007F") + row("0100007F", state="01")
        self.assertEqual(listeners(table), [("0100007F", 18080, "42")])

    def test_wildcard_is_not_loopback(self):
        for wildcard in ("00000000", "0" * 32):
            (address, _, _), = listeners(HEADER + row(wildcard))
            self.assertNotIn(address, LOOPBACK)


class Accounting(unittest.TestCase):
    def test_compile_metric(self):
        prefix = "fhir_evaluate_measure_compile_duration_seconds"
        text = f'# TYPE {prefix} histogram\n{prefix}_bucket{{le="+Inf",}} 3.0\n{prefix}_count 3.0\n{prefix}_sum 0.75\n'
        self.assertEqual(compile_totals(text), (0.75, 3))
        self.assertEqual(compile_totals(""), (0.0, 0))

    def test_busy_ticks_skip_idle_and_other_cpus(self):
        stat = "cpu  9 9 9 9 9 9 9 9 0 0\ncpu0 1 2 3 100 200 4 5 6 0 0\ncpu1 1 1 1 1 1 1 1 1 0 0\n"
        self.assertEqual(busy_ticks(stat, {0}), 21)


class Import(unittest.TestCase):
    def test_batches_keep_ids_and_every_line(self):
        lines = ['{"resourceType":"Patient","id":"%s"}\n' % key for key in "ABCDE"] + ["\n"]
        bundles = [(json.loads(body), count) for body, count in batches(lines, 2)]
        self.assertEqual([count for _, count in bundles], [2, 2, 1])
        urls = [entry["request"]["url"] for body, _ in bundles for entry in body["entry"]]
        self.assertEqual(urls, [f"Patient/{key}" for key in "ABCDE"])


class Answers(unittest.TestCase):
    def test_fixture(self):
        self.assertEqual(cases(None), [("original", CODE, ["A", "D"]), ("alternate", "718-7", ["E"])])
        self.assertEqual((ROOT / "examples/Cohort.cql").read_text().count(CODE), 1)

    def test_duplicates_and_foreign_references_fail(self):
        self.assertEqual(member_ids(listing("Patient/A", "Patient/D")), ["A", "D"])
        self.assertEqual(member_ids({"id": "empty"}), [])
        for bad in (("Patient/A", "Patient/A"), ("Group/A",), ("http://host/fhir/Patient/A",)):
            with self.assertRaises(CheckFailed):
                member_ids(listing(*bad))

    def test_count_and_membership_are_checked_separately(self):
        check({"count": 2}, None, ["A", "D"])
        check({"count": 2}, ["D", "A"], ["A", "D"])
        for count, ids in ((1, None), (2, ["A"]), (2, ["A", "B"])):
            with self.assertRaises(CheckFailed):
                check({"count": count}, ids, ["A", "D"])

    def test_report(self):
        self.assertEqual(read_report(report(), "population"), (2, None, 2.0))
        for bad in (report(status="error"), report(type="subject-list"), report(extension=[]), report(group=[])):
            with self.assertRaises(CheckFailed):
                read_report(bad, "population")


if __name__ == "__main__":
    unittest.main()
