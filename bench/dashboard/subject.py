"""One fixed subject per verified input. Compute expectations directly from FHIR."""
from datetime import datetime, timezone
from decimal import Decimal
import json
from pathlib import Path
import sys

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "resident"))
from filters import CASES

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from verify_samples import check_ids


def subject(root, study):
    with (root / "Patient.ndjson").open("rb") as f:
        patient = json.loads(next(f))["id"]
    expected = dict.fromkeys(study["queries"], False)
    ref = "Patient/" + patient
    with (root / "Observation.ndjson").open("rb") as stream:
        needle = patient.encode()
        for line in stream:
            if needle not in line:
                continue
            obs = json.loads(line, parse_float=Decimal)
            if obs["subject"]["reference"] != ref:
                continue
            codes = {c["code"] for c in obs["code"]["coding"] if c.get("system") == "http://loinc.org"}
            for name, query in study["queries"].items():
                if query["code"] not in codes:
                    continue
                if name in CASES:
                    if datetime.fromisoformat(obs["effectiveDateTime"]).astimezone(timezone.utc).year != 2025:
                        continue
                    _, unit, cut = CASES[name]
                    q = obs.get("valueQuantity", {})
                    if unit and not (q.get("system") == "http://unitsofmeasure.org"
                                     and q.get("code") == unit and q.get("value", -1) >= cut):
                        continue
                expected[name] = True
    return patient, expected


def record(queries, name, query, ns, ids, patient, answers):
    if patient is None:
        _, digest = check_ids(ids, query, name)
        expected = dict(ids_sha256=digest)
    else:
        if ids != ([patient] if answers[name] else []):
            raise ValueError("Wrong single-patient result")
        expected = dict(answer=answers[name])
    samples = queries.setdefault(name, dict(samples_ns=[], **expected))["samples_ns"]
    samples.append(ns)
    if len(samples) == 9:
        print(name, "verified", samples[0], sorted(samples[2:])[3], flush=True)
