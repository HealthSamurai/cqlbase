"""Date and same-event quantity controls for the pinned Synthea export."""
from collections import Counter
from datetime import datetime, timezone
from decimal import Decimal
import hashlib
import json
from pathlib import Path
import sys

# The thresholds exercise the data distribution. They are not clinical guidance.
CASES = {
    "calcium_date": ("17861-6", None, None),
    "calcium_high": ("17861-6", "mg/dL", 10),
    "weight_date": ("29463-7", None, None),
    "weight_high": ("29463-7", "kg", 90),
}


def cql(name):
    code, unit, threshold = CASES[name]
    extra = "" if unit is None else f"""
    and (O.value as FHIR.Quantity).system.value = 'http://unitsofmeasure.org'
    and (O.value as FHIR.Quantity).code.value = '{unit}'
    and (O.value as FHIR.Quantity).value.value >= {threshold}.0"""
    return f"""library Filters version '1.0.0'
using FHIR version '4.0.1'
include FHIRHelpers version '4.0.1' called FHIRHelpers
codesystem LOINC: 'http://loinc.org'
context Patient

define InInitialPopulation:
  exists ([Observation: Code '{code}' from LOINC] O
    where (O.effective as FHIR.dateTime).value during Interval[@2025-01-01T00:00:00.000Z, @2025-12-31T23:59:59.999Z]{extra})
"""


def sql(name):
    code, unit, threshold = CASES[name]
    extra = "" if unit is None else f"""
       AND e.unit_system = 'http://unitsofmeasure.org'
       AND e.unit_code = '{unit}' AND e.amount >= {threshold}"""
    return f"""
        SELECT DISTINCT p.id FROM patients p
        JOIN events e ON e.patient_ref = 'Patient/' || p.id
        WHERE e.system_uri = 'http://loinc.org' AND e.code = '{code}'
          AND e.instant BETWEEN TIMESTAMPTZ '2025-01-01 00:00:00+00'
                            AND TIMESTAMPTZ '2025-12-31 23:59:59.999+00'{extra}
        ORDER BY p.id
    """


def count_events(directory):
    """Count matching Observations directly, once per resource, before projection."""
    people = {json.loads(row)["id"] for row in (directory / "Patient.ndjson").open()}
    counts = {name: Counter() for name in CASES}
    high = {name: set() for name in CASES}
    with (directory / "Observation.ndjson").open("rb") as f:
        for line in f:
            obs = json.loads(line, parse_float=Decimal)
            codes = {c["code"] for c in obs["code"]["coding"] if c["system"] == "http://loinc.org"}
            for name, (code, unit, threshold) in CASES.items():
                if code not in codes:
                    continue
                patient = obs["subject"]["reference"].removeprefix("Patient/")
                if patient not in people:
                    raise ValueError("Unresolved Patient reference")
                if unit:
                    q = obs.get("valueQuantity", {})
                    if not (q.get("system") == "http://unitsofmeasure.org" and q.get("code") == unit
                            and "value" in q and q["value"] >= threshold):
                        continue
                    high[name].add(patient)
                instant = datetime.fromisoformat(obs["effectiveDateTime"])
                if instant.utcoffset() is None:
                    raise ValueError("Expected a time zone")
                if instant.astimezone(timezone.utc).year == 2025:
                    counts[name][patient] += 1
    return people, counts, high


def expected(directory):
    _, counts, high = count_events(directory)
    result = {}
    for name, (code, unit, _) in CASES.items():
        ids = counts[name].keys()
        digest = hashlib.sha256("".join(p + "\n" for p in sorted(ids)).encode()).hexdigest()
        result[name] = dict(code=code, patients=len(ids), ids_sha256=digest, observations=sum(counts[name].values()))
        if unit:
            in_period = counts[name.replace("_high", "_date")].keys()
            result[name]["split_only"] = len((in_period & high[name]) - ids)
    return result


def project(directory, database):
    import duckdb

    if database.exists():
        raise FileExistsError(database)
    with duckdb.connect(str(database), config={"threads": 2}) as conn:
        conn.execute("""
            CREATE TABLE patients AS SELECT id FROM read_ndjson(?, columns = {id: 'VARCHAR'})
        """, [str(directory / "Patient.ndjson")])
        conn.execute("""
            CREATE TABLE events AS
            SELECT subject.reference AS patient_ref, id AS observation_id,
                   item.system AS system_uri, item.code AS code, effectiveDateTime AS instant,
                   valueQuantity.system AS unit_system, valueQuantity.code AS unit_code,
                   valueQuantity.value AS amount
            FROM (
                SELECT id, subject, unnest(code.coding) AS item, effectiveDateTime, valueQuantity
                FROM read_ndjson(?, columns = {
                    id: 'VARCHAR', subject: 'STRUCT(reference VARCHAR)',
                    code: 'STRUCT(coding STRUCT(system VARCHAR, code VARCHAR)[])',
                    effectiveDateTime: 'TIMESTAMPTZ',
                    valueQuantity: 'STRUCT(system VARCHAR, code VARCHAR, value DOUBLE)'
                })
            ) ORDER BY system_uri, code, patient_ref
        """, [str(directory / "Observation.ndjson")])
        print(conn.execute("""
            SELECT (SELECT count(*) FROM patients), count(DISTINCT observation_id), count(*) FROM events
        """).fetchone(), file=sys.stderr)


if __name__ == "__main__":
    directory, database = map(Path, sys.argv[1:])
    answers = expected(directory)
    project(directory, database)
    print(json.dumps(answers, indent=2))
