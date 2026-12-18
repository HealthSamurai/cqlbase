"""Check both five-patient queries, keeping expected data out of execution."""
import json
from pathlib import Path

import fhir4ds

from run import OUTPUT, check_runtime, load, run


def differences(columns, rows, expected):
    patient = columns.index("patient_id")
    membership = columns.index("InInitialPopulation")
    actual = {}
    errors = []
    for row in rows:
        key = row[patient].removeprefix("Patient/")
        if key in actual:
            errors.append(f"{key}: duplicate patient")
        else:
            actual[key] = row[membership]
    for key in sorted(actual.keys() | expected.keys()):
        if key not in actual:
            errors.append(f"{key}: missing row")
        elif key not in expected:
            errors.append(f"{key}: unexpected row")
        elif actual[key] is not expected[key]:
            errors.append(f"{key}: expected {json.dumps(expected[key])}, got {json.dumps(actual[key])}")
    return errors


def main():
    dataset = Path("tests/data")
    outputs = Path("results/fhir4ds")
    outputs.mkdir(parents=True, exist_ok=True)
    original = Path("examples/Cohort.cql")
    variant = outputs / "Cohort-718-7.cql"
    variant.write_text(original.read_text().replace("17861-6", "718-7"))
    baseline = json.loads(Path("tests/expected.json").read_text())
    alternate = {key: key == "E" for key in baseline}

    # Also cross-check the public convenience API outside the timed run.
    issues = []
    with fhir4ds.create_connection() as conn:
        check_runtime(conn)
        load(conn, dataset)
        for code, library, expected in [
            ("17861-6", original, baseline),
            ("718-7", variant, alternate),
        ]:
            report = run(dataset, library)
            path = outputs / f"{code}.json"
            path.write_text(json.dumps(report, allow_nan=False) + "\n")
            frame = fhir4ds.evaluate_measure(library, conn=conn, output_columns=OUTPUT)
            api = json.loads(frame.to_json(orient="split", index=False))
            (outputs / f"{code}-api.json").write_text(json.dumps(api) + "\n")
            for name, result, rows in [
                ("population SQL", report, report["rows"]),
                ("evaluate_measure", api, api["data"]),
            ]:
                errors = differences(result["columns"], rows, expected)
                issues.extend(f"{code} {name} {error}" for error in errors)
                print(code, name, rows)
    if issues:
        raise SystemExit("\n".join(issues))
    print("Both APIs matched every patient for both codes.")


if __name__ == "__main__":
    main()
