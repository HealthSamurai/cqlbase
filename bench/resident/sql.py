"""One connection, prepared statements, materialized IDs. Emit results after timing."""
import json
from pathlib import Path
import re
import sys
from time import perf_counter_ns

import duckdb
import filters

bench = Path(__file__).resolve().parents[1]
engine, database, rounds, *sources = sys.argv[1:]
if engine == "fhir4ds":
    import fhir4ds
    sys.path.insert(0, str(bench / "fhir4ds"))
    from run import check_runtime, translate
    connection = fhir4ds.create_connection(database=database, threads=2)
else:
    sys.path.insert(0, str(bench / "duckdb"))
    from control import MATCH_SQL
    connection = duckdb.connect(database, read_only=True, config={"threads": 2})


with connection as conn:
    commands = []
    if engine == "fhir4ds":
        check_runtime(conn)
        for i, path in enumerate(sources):
            sql = translate(conn, Path(path))
            conn.execute(f"PREPARE cohort{i} AS " + sql)
            commands.append(f"EXECUTE cohort{i}")
    elif sources == list(filters.CASES):
        for i, name in enumerate(sources):
            conn.execute(f"PREPARE cohort{i} AS " + filters.sql(name))
            commands.append(f"EXECUTE cohort{i}")
    else:
        conn.execute("PREPARE cohort AS " + MATCH_SQL)
        for code in sources:
            if not re.fullmatch("[a-z0-9-]+", code):
                raise ValueError("Expected a LOINC code or the synthetic sentinel")
            commands.append(f"EXECUTE cohort('http://loinc.org', '{code}')")

    for _ in range(int(rounds)):
        for command in commands:
            start = perf_counter_ns()
            rows = conn.execute(command).fetchall()
            if engine == "fhir4ds":
                ids = [patient for patient, value in rows if value]
            else:
                ids = [patient for patient, in rows]
            elapsed = perf_counter_ns() - start
            if engine == "fhir4ds" and any(type(value) is not bool for _, value in rows):
                raise ValueError("Expected one Boolean per patient")
            print(json.dumps([elapsed, ids]))
