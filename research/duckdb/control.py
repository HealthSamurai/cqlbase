"""Direct SQL control on the verified two-file Synthea export. No CQL evaluation."""
import argparse
import json
from pathlib import Path
import sys
import time

import duckdb


def project(conn, directory):
    conn.execute("""
        CREATE TABLE patients AS
        SELECT id FROM read_ndjson(?, columns = {id: 'VARCHAR'})
    """, [str(directory / "Patient.ndjson")])
    conn.execute("""
        CREATE TABLE codes AS
        SELECT subject.reference AS patient_ref, id AS observation_id,
               item.system AS system_uri, item.code AS code
        FROM (
            SELECT id, subject, unnest(code.coding) AS item
            FROM read_ndjson(?, columns = {
                id: 'VARCHAR', subject: 'STRUCT(reference VARCHAR)',
                code: 'STRUCT(coding STRUCT(system VARCHAR, code VARCHAR)[])'
            })
        ) ORDER BY system_uri, code, patient_ref
    """, [str(directory / "Observation.ndjson")])
    patients, observations, codings = conn.execute("""
        SELECT (SELECT count(*) FROM patients), count(DISTINCT observation_id), count(*) FROM codes
    """).fetchone()
    return dict(patients=patients, observations=observations, codings=codings)


MATCH_SQL = """
    SELECT DISTINCT p.id FROM patients p
    JOIN codes c ON c.patient_ref = 'Patient/' || p.id
    WHERE c.system_uri = ? AND c.code = ?
    ORDER BY p.id
"""


def matches(conn, code):
    rows = conn.execute(MATCH_SQL, ["http://loinc.org", code]).fetchall()
    return [key for key, in rows]


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=["import", "query"])
    parser.add_argument("database", type=Path)
    parser.add_argument("value", help="verified NDJSON directory or LOINC code")
    args = parser.parse_args()
    importing = args.action == "import"
    if importing == args.database.exists():
        parser.error("Import needs a new path and query needs an existing database")
    with duckdb.connect(str(args.database), read_only=not importing, config={"threads": 2}) as conn:
        start = time.perf_counter()
        result = project(conn, Path(args.value)) if importing else matches(conn, args.value)
        print(json.dumps({"duckdb": duckdb.__version__, "sql_fetch_s": time.perf_counter() - start}),
              file=sys.stderr)
    print(json.dumps(result))
