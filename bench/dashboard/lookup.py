"""Measure eight prepared single-patient queries on an existing, verified database."""
import argparse
import json
from pathlib import Path
import re
import resource
import subprocess
import sys
import time

from subject import subject

HERE = Path(__file__).resolve().parent


def embedded(patient, database, rounds, files):
    output = subprocess.run(["sbcl", "--script", HERE / "lookup.lisp", database, str(rounds), *files],
                            input=patient + "\n", text=True, stdout=subprocess.PIPE, check=True)
    for line in output.stdout.splitlines():
        yield json.loads(line)


def fhir4ds_lookup(patient, database, rounds, files):
    from fhir4ds.cql import CQLToSQLTranslator, parse_cql
    import fhir4ds
    sys.path.insert(0, str(HERE.parent / "fhir4ds"))
    from run import OUTPUT, check_runtime
    with fhir4ds.create_connection(database=database, threads=1) as conn:
        check_runtime(conn)
        # patient_ids restricts the Patient CTE. Constrain the Observation
        # input too. This view reads the stored rows on every execution.
        catalog = conn.execute("SELECT current_database()").fetchone()[0].replace('"', '""')
        if not re.fullmatch(r"[a-zA-Z0-9.-]{1,64}", patient):
            raise ValueError("Invalid FHIR id")
        conn.execute(f"""CREATE TEMP VIEW resources AS
            SELECT * FROM "{catalog}".main.resources
            WHERE patient_ref = '{patient}'""")
        commands = []
        for i, path in enumerate(files):
            query = CQLToSQLTranslator(connection=conn).translate_library_to_population_sql(
                library=parse_cql(path.read_text()), output_columns=OUTPUT, patient_ids=[patient])
            conn.execute(f"PREPARE one{i} AS " + query)
            commands.append(f"EXECUTE one{i}")
        for _ in range(rounds):
            for command in commands:
                start = time.perf_counter_ns()
                rows = conn.execute(command).fetchall()
                elapsed = time.perf_counter_ns() - start
                if len(rows) != 1 or rows[0][0] != patient:
                    raise ValueError("Expected the requested patient")
                yield elapsed, rows[0][1]


def run(args):
    study = json.loads((HERE / f"results/{args.size}.json").read_text())
    patient, answers = subject(args.input, study)
    rounds, tests = len(study["rounds"]), list(study["queries"])
    files = [args.out.parent / f"{name}.cql" for name in tests]
    for path, name in zip(files, tests):
        path.write_text(study["queries"][name]["cql"])
    execute = embedded if args.engine == "cqlbase" else fhir4ds_lookup
    queries = {k: dict(samples_ns=[], answer=answers[k]) for k in tests}
    for name, (ns, result) in zip(tests * rounds, execute(patient, args.db, rounds, files), strict=True):
        if result is not answers[name] or ns <= 0:
            raise ValueError(f"{name}: wrong single-patient result or timer")
        queries[name]["samples_ns"].append(ns)
        if name == tests[-1]:
            print("Verified round", len(queries[name]["samples_ns"]), flush=True)
    whose = resource.RUSAGE_CHILDREN if args.engine == "cqlbase" else resource.RUSAGE_SELF
    report = dict(queries=queries, files=study["files"], peak_bytes=resource.getrusage(whose).ru_maxrss * 1024,
                  version=args.build)
    args.out.write_text(json.dumps(report, indent=2) + "\n")
    print(args.engine, args.size, len(tests) * rounds, "verified", flush=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("engine", choices=["cqlbase", "fhir4ds"])
    parser.add_argument("build")
    parser.add_argument("size", type=int)
    parser.add_argument("input", type=Path)
    parser.add_argument("db", type=Path)
    parser.add_argument("out", type=Path)
    run(parser.parse_args())
