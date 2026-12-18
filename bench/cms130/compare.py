"""Compare computed CMS130 groups with the expected reports, patient by patient."""
import argparse
import csv
import json
import sys
from collections import Counter
from pathlib import Path

HERE = Path(__file__).resolve().parent
DEFINITIONS = {"initial-population": "Initial Population", "denominator": "Denominator",
               "denominator-exclusion": "Denominator Exclusions", "numerator": "Numerator"}
MAIN = "CMS130FHIRColorectalCancerScrn."
MISSING = "missing"


def raw_groups(row):
    """Pick the four measure definitions. An absent definition is 'missing', never false."""
    return {group: row.get(MAIN + name, MISSING) for group, name in DEFINITIONS.items()}


def reported_groups(raw):
    """Apply proportion scoring: each group counts only if the patient reaches it.

    A true, false or null value is resolved. null means the patient is not a member. Any other value
    ('missing' or {"unsupported": reason}) leaves the group and everything that depends on it unresolved.
    """
    def member(group):
        value = raw[group]
        return bool(value) if value is None or isinstance(value, bool) else None

    def both(one, other):
        if one is False or other is False:
            return False
        return None if one is None or other is None else True

    population = member("initial-population")
    denominator = both(population, member("denominator"))
    exclusion = both(denominator, member("denominator-exclusion"))
    eligible = both(denominator, None if exclusion is None else not exclusion)
    numerator = both(eligible, member("numerator"))
    values = zip(DEFINITIONS, (population, denominator, exclusion, numerator))
    return {group: "unsupported" if value is None else int(value) for group, value in values}


def compare(values, expected):
    rows = []
    for patient in sorted(expected.keys() | values.keys()):
        if patient not in expected:
            raise ValueError(f"{patient} has a result but no expected report")
        raw = raw_groups(values.get(patient, {}))
        actual = reported_groups(raw)
        for group, want in expected[patient]["groups"].items():
            got = actual[group]
            status = "unsupported" if got == "unsupported" else "match" if got == want else "MISMATCH"
            # The variants also state the raw value, which separates null from false.
            if status == "match" and "raw" in expected[patient] and expected[patient]["raw"][group] is not raw[group]:
                status = "MISMATCH"
            rows.append(dict(patient=patient, case=expected[patient]["case"], group=group, expected=want,
                             raw=json.dumps(raw[group]), actual=got, status=status))
    return rows


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("results", type=Path,
                        help='JSON with {"evaluator": ..., "values": {patient: {"Library.Definition": value}}}')
    parser.add_argument("--expected", type=Path, default=HERE / "work/expected/reports.json")
    parser.add_argument("--csv", type=Path, help="write every patient and group")
    args = parser.parse_args()
    results = json.loads(args.results.read_text())
    rows = compare(results["values"], json.loads(args.expected.read_text()))
    if args.csv:
        with args.csv.open("w", newline="") as output:
            writer = csv.DictWriter(output, rows[0].keys())
            writer.writeheader()
            writer.writerows(rows)
    print(f'{results["evaluator"]}: {len(rows)} patient-group values')
    for group in DEFINITIONS:
        print(f"  {group}: {dict(Counter(r['status'] for r in rows if r['group'] == group))}")
    for row in rows:
        if row["status"] == "MISMATCH":
            print(f'  MISMATCH {row["patient"]} {row["group"]}: expected {row["expected"]}, '
                  f'actual {row["actual"]} (raw {row["raw"]}) {row["case"]}')
    sys.exit(any(row["status"] != "match" for row in rows))


if __name__ == "__main__":
    main()
