"""Write synthetic variants of the 2026 reference patient that cover what the 64 pinned cases do not.

Each variant changes one thing. The expected raw values were derived by hand from the CQL text and
are kept apart from the input, in the same format as the expected reports.
"""
import argparse
import copy
import json
from pathlib import Path

from prepare import GROUPS, REFERENCE_PATIENT, index, write_input

HERE = Path(__file__).resolve().parent
COLONOSCOPY = "ae1fd459-e0d4-4493-b67d-92084e4cad72"  # During the period, from case NUMERPass ColonoscopyDuringMP


def only(resources, kind):
    return next(r for r in resources if r["resourceType"] == kind)


def drop(kind):
    return lambda resources, _: resources.remove(only(resources, kind))


def patch(kind, **values):
    def change(resources, _):
        target = only(resources, kind)
        for name, value in values.items():
            if value is None:
                del target[name]
            else:
                target[name] = value
    return change


def add_colonoscopy(resources, colonoscopy):
    resources.append(copy.deepcopy(colonoscopy))


def encounter_system(resources, _):
    only(resources, "Encounter")["type"][0]["coding"][0]["system"] = "http://example.org/other-system"


def second_coding(resources, _):
    only(resources, "Encounter")["type"][0]["coding"].insert(0, dict(system="http://example.org/other-system", code="x"))


def period(start, end):
    return patch("Encounter", period=dict(start=start, end=end))


T, F, N = True, False, None
# Raw Initial Population, Denominator, Denominator Exclusions, Numerator, then the reported counts.
VARIANTS = {
    "unchanged": ([], (T, T, T, F), (1, 1, 1, 0)),
    "colonoscopy-excluded": ([add_colonoscopy], (T, T, T, T), (1, 1, 1, 0)),
    "colonoscopy-eligible": ([add_colonoscopy, drop("Observation")], (T, T, F, T), (1, 1, 0, 1)),
    "no-encounter": ([drop("Encounter")], (F, F, T, F), (0, 0, 0, 0)),
    "age-45": ([patch("Patient", birthDate="1981-01-01")], (F, F, T, F), (0, 0, 0, 0)),
    "age-75": ([patch("Patient", birthDate="1951-01-01")], (T, T, T, F), (1, 1, 1, 0)),
    "age-76": ([patch("Patient", birthDate="1950-12-31")], (F, F, T, F), (0, 0, 0, 0)),
    "no-birth-date": ([patch("Patient", birthDate=None)], (N, N, T, F), (0, 0, 0, 0)),
    "no-birth-date-or-encounter": ([patch("Patient", birthDate=None), drop("Encounter")], (F, F, T, F), (0, 0, 0, 0)),
    "encounter-planned": ([patch("Encounter", status="planned")], (F, F, T, F), (0, 0, 0, 0)),
    "encounter-without-period": ([patch("Encounter", period=None)], (F, F, T, F), (0, 0, 0, 0)),
    "encounter-wrong-system": ([encounter_system], (F, F, T, F), (0, 0, 0, 0)),
    "encounter-second-coding": ([second_coding], (T, T, T, F), (1, 1, 1, 0)),
    "encounter-last-instant": ([period("2026-12-31T23:00:00.000+00:00", "2026-12-31T23:59:59.999+00:00")],
                               (T, T, T, F), (1, 1, 1, 0)),
    "encounter-ends-after": ([period("2026-12-31T23:00:00.000+00:00", "2027-01-01T00:00:00.000+00:00")],
                             (F, F, T, F), (0, 0, 0, 0)),
    "encounter-starts-before": ([period("2025-12-31T23:59:59.999+00:00", "2026-01-01T01:00:00.000+00:00")],
                                (F, F, T, F), (0, 0, 0, 0)),
}


def build(clinical):
    """Return input resources and expected records. Every variant gets its own patient and resource IDs."""
    owner = "Patient/" + REFERENCE_PATIENT
    case = [r for r in clinical if r["id"] == REFERENCE_PATIENT or r.get("subject", {}).get("reference") == owner]
    colonoscopy = next(r for r in clinical if r["id"] == COLONOSCOPY)
    resources, expected = [], {}
    for name, (changes, raw, reported) in VARIANTS.items():
        rows = copy.deepcopy(case)
        for change in changes:
            change(rows, colonoscopy)
        for row in rows:
            if row["resourceType"] == "Patient":
                row["id"] = name
            else:
                row["id"] = f'{name}-{row["resourceType"].lower()}'
                row["subject"] = dict(reference="Patient/" + name)
        resources += rows
        expected[name] = dict(case="variant " + name, raw=dict(zip(GROUPS, raw)), groups=dict(zip(GROUPS, reported)))
    return index(resources), expected


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--work", type=Path, default=HERE / "work")
    args = parser.parse_args()
    clinical = [json.loads(line) for path in sorted((args.work / "input/cqframework").glob("*.ndjson"))
                for line in path.read_text().splitlines()]
    resources, expected = build(clinical)
    write_input(resources, args.work / "input/variants")
    (args.work / "expected/variants.json").write_text(json.dumps(expected, indent=2) + "\n")
    print(f"{len(expected)} variants written")


if __name__ == "__main__":
    main()
