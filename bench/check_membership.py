"""Untimed per-patient checks for the four positive code queries on the first snapshot."""
import argparse
import json
from pathlib import Path
import subprocess
import sys
import tempfile

import fhir4ds

sys.path.insert(0, str(Path(__file__).parent / "fhir4ds"))
from run import check_runtime, evaluate
from verify import differences


def patient_ids(dataset):
    with (dataset / "input/Patient.ndjson").open() as f:
        ids = [json.loads(line)["id"] for line in f]
    if len(set(ids)) != len(ids):
        raise ValueError("Duplicate patient in data")
    return ids


def check_case(conn, engine, library, label, ids, matches):
    elm = library.with_suffix(".json")
    with elm.open("wb") as target:
        subprocess.run(["./cqlbase", "translate", library], stdout=target, check=True)
    values = subprocess.check_output(
        ["sbcl", "--script", "bench/patient-values.lisp", engine, elm],
        text=True, input="\n".join(ids) + "\n",
    ).splitlines()
    actual = [(key, json.loads(value)) for key, value in zip(ids, values, strict=True)]
    count = json.loads(subprocess.check_output(
        ["./cqlbase", "query", engine, elm, "InInitialPopulation", "--count"]
    ))
    report = evaluate(conn, library)
    expected = {key: key in matches for key in ids}
    if type(count) is not int or count != len(matches):
        raise ValueError(f"{label}: wrong CQLbase count {count}")
    for name, columns, rows in [
        ("CQLbase", ["patient_id", "InInitialPopulation"], actual),
        ("FHIR4DS", report["columns"], report["rows"]),
    ]:
        errors = differences(columns, rows, expected)
        if errors:
            raise ValueError(f"{label} {name}: {errors[:5]}")
    print(f"{label}: {count}/{len(ids)} matched, all individual answers agree", flush=True)


def check(dataset, benchmark):
    manifest = json.loads((dataset / "manifest.json").read_text())
    ids = patient_ids(dataset)
    engine = benchmark / "cqlbase/study.db"
    db = benchmark / "fhir4ds/study.db"
    if not engine.is_file() or not db.is_file():
        raise FileNotFoundError("Run compare.sh before checking individual answers")
    source = Path("examples/Cohort.cql").read_text()
    with tempfile.TemporaryDirectory() as work, fhir4ds.create_connection(database=str(db), threads=2) as conn:
        check_runtime(conn)
        library = Path(work) / "Cohort.cql"
        for label in ("original", "rare", "frequent", "absent"):
            code = manifest["queries"][label]["code"]
            library.write_text(source.replace("17861-6", code))
            matches = set((dataset / f"{label}.ids").read_text().splitlines())
            check_case(conn, engine, library, label, ids, matches)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("dataset", type=Path)
    parser.add_argument("benchmark", type=Path)
    args = parser.parse_args()
    check(args.dataset, args.benchmark)
