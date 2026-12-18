"""Build the shared Patient/Observation prefix and an engine-independent oracle."""
import argparse
import csv
import hashlib
import json
from collections import defaultdict
from pathlib import Path

LOINC = "http://loinc.org"


def digest(ids):
    return hashlib.sha256("".join(key + "\n" for key in sorted(ids)).encode()).hexdigest()


def build(source, size, dest):
    inputs = dest / "input"
    inputs.mkdir(parents=True)
    patients = set()
    members = defaultdict(set)
    files = {}

    for kind in ("Patient", "Observation"):
        path = inputs / f"{kind}.ndjson"
        seen = set()
        checksum = hashlib.sha256()
        count = 0
        with (source / path.name).open("rb") as src, path.open("xb") as out:
            for number, line in enumerate(src, 1):
                resource = json.loads(line)
                key = resource["id"]
                if resource["resourceType"] != kind or not key or key in seen:
                    raise ValueError(f"{path.name}:{number}: wrong type, empty or duplicate id")
                seen.add(key)
                if kind == "Patient":
                    if len(patients) == size:
                        continue
                    patients.add(key)
                else:
                    ref = resource["subject"]["reference"]
                    patient = ref.removeprefix("Patient/")
                    if ref != "Patient/" + patient or patient not in all_patients:
                        raise ValueError(f"{path.name}:{number}: unresolved or non-relative subject")
                    if patient not in patients:
                        continue
                    for coding in resource["code"].get("coding", []):
                        if coding.get("system") and coding.get("code"):
                            members[coding["system"], coding["code"]].add(patient)
                out.write(line)
                checksum.update(line)
                count += 1
        if kind == "Patient":
            all_patients = seen
            if count != size or size < 1:
                raise ValueError(f"Requested {size} patients, found {count}")
        files[path.name] = dict(rows=count, bytes=path.stat().st_size, sha256=checksum.hexdigest())

    with (dest / "distribution.csv").open("w", newline="") as output:
        writer = csv.writer(output)
        writer.writerow(["system", "code", "patients"])
        for (system, code), ids in sorted(members.items()):
            writer.writerow([system, code, len(ids)])

    codes = sorted(code for system, code in members if system == LOINC)
    rare = min(codes, key=lambda code: abs(100 * len(members[LOINC, code]) - size))
    frequent = max(codes, key=lambda code: len(members[LOINC, code]))
    absent = "absent-synthetic-control"
    if (LOINC, absent) in members:
        raise ValueError("Negative control unexpectedly occurs in the data")
    queries = {}
    for label, code in [("rare", rare), ("frequent", frequent), ("absent", absent),
                        ("original", "17861-6"), ("alternate", "718-7")]:
        ids = members.get((LOINC, code), set())
        queries[label] = dict(system=LOINC, code=code, patients=len(ids), ids_sha256=digest(ids))
        (dest / f"{label}.ids").write_text("".join(key + "\n" for key in sorted(ids)))
    manifest = dict(files=files, patients_sha256=digest(patients), queries=queries)
    (dest / "manifest.json").write_text(json.dumps(manifest, indent=2) + "\n")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("source", type=Path)
    parser.add_argument("size", type=int)
    parser.add_argument("dest", type=Path)
    args = parser.parse_args()
    build(args.source, args.size, args.dest)
