import unittest

from verify import differences


class ComparisonTests(unittest.TestCase):
    def compare(self, rows):
        return differences(["patient_id", "InInitialPopulation"], rows, {"A": True, "B": False})

    def test_swapped_ids_keep_the_same_count(self):
        self.assertEqual(self.compare([("A", False), ("B", True)]), [
            "A: expected true, got false", "B: expected false, got true",
        ])

    def test_relative_id_collides_with_bare_id(self):
        self.assertEqual(self.compare([("A", True), ("Patient/A", True), ("B", False)]),
                         ["A: duplicate patient"])

    def test_missing_null_and_false(self):
        self.assertEqual(self.compare([("A", True)]), ["B: missing row"])
        self.assertEqual(self.compare([("A", True), ("B", None)]), ["B: expected false, got null"])
        self.assertEqual(self.compare([("Patient/A", True), ("B", False)]), [])
