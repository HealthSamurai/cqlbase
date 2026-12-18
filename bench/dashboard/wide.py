"""Generate a broad, short-history stress case. These values have no clinical meaning."""
import argparse
import json
from pathlib import Path
import random
import sys
import tempfile

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "synthea"))
import snapshot


def generate(folder, size):
    rng = random.Random(20261218)
    with (folder / "Patient.ndjson").open("x") as people, (folder / "Observation.ndjson").open("x") as events:
        for i in range(size):
            patient = f"p{i:06d}"
            print(json.dumps({"resourceType": "Patient", "id": patient}), file=people)
            # Every patient has weight, one in five has calcium, one in a hundred has the rare code.
            tests = [("29463-7", "kg", 900)] * rng.randint(2, 14)
            if i % 5 == 0:
                tests += [("17861-6", "mg/dL", 100)] * rng.randint(1, 8)
            if i % 100 == 1:
                tests.append(("2857-1", "ng/mL", 50))
            for j, (code, unit, center) in enumerate(tests):
                resource = {
                    "resourceType": "Observation", "id": f"{patient}-{j}", "status": "final",
                    "subject": {"reference": "Patient/" + patient},
                    "code": {"coding": [{"system": snapshot.LOINC, "code": code}]},
                    "effectiveDateTime": f"{rng.randint(2022, 2025)}-{rng.randint(1, 12):02d}-15T12:00:00Z",
                    "valueQuantity": {"system": "http://unitsofmeasure.org", "code": unit,
                                      "value": (center + rng.randint(-20, 20)) / 10},
                }
                print(json.dumps(resource, separators=(",", ":")), file=events)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("destination", type=Path)
    parser.add_argument("--patients", type=int, default=100_000)
    args = parser.parse_args()
    if args.patients < 2:
        parser.error("Use at least two patients to include the rare code")
    dest = args.destination
    dest.mkdir()
    with tempfile.TemporaryDirectory(dir=dest) as tmp:
        generate(Path(tmp), args.patients)
        snapshot.build(Path(tmp), args.patients, dest)
