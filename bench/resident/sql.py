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
threads = 2
if sources[0] == "--single-thread":
    threads = 1
    sources.pop(0)
if engine == "fhir4ds":
    import fhir4ds
    sys.path.insert(0, str(bench / "fhir4ds"))
    from run import check_runtime, translate
    connection = fhir4ds.create_connection(database=database, threads=threads)
else:
    sys.path.insert(0, str(bench.parent / "research" / "duckdb"))
    from control import MATCH_SQL
    connection = duckdb.connect(database, read_only=True, config={"threads": threads})


with connection as conn:
    commands = []
    if engine == "fhir4ds":
        check_runtime(conn)
        for i, path in enumerate(sources):
            sql = translate(conn, Path(path))
            conn.execute(f"PREPARE cohort{i} AS " + sql)
            commands.append(f"EXECUTE cohort{i}")
        patients = {r[0] for r in conn.execute(
            "SELECT id FROM resources WHERE resourceType = 'Patient'").fetchall()}
    else:
        if any(name in filters.CASES for name in sources):
            conn.execute("CREATE TEMP VIEW codes AS SELECT * FROM events")
        conn.execute("PREPARE bycode AS " + MATCH_SQL)
        for i, name in enumerate(sources):
            if name in filters.CASES:
                conn.execute(f"PREPARE cohort{i} AS " + filters.sql(name))
                commands.append(f"EXECUTE cohort{i}")
            elif re.fullmatch("[a-z0-9-]+", name):
                commands.append(f"EXECUTE bycode('http://loinc.org', '{name}')")
            else:
                raise ValueError("Invalid benchmark case")

    for _ in range(int(rounds)):
        for command in commands:
            start = perf_counter_ns()
            rows = conn.execute(command).fetchall()
            if engine == "fhir4ds":
                ids = [patient for patient, value in rows if value]
            else:
                ids = [patient for patient, in rows]
            elapsed = perf_counter_ns() - start
            if engine == "fhir4ds":
                if (len(rows) != len(patients) or {p for p, _ in rows} != patients
                        or any(type(value) is not bool for _, value in rows)):
                    raise ValueError("Expected one Boolean per patient")
            print(json.dumps([elapsed, ids]))
