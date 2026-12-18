"""Import a fresh local DuckDB file or emit matching IDs from a fresh process."""
import argparse
import json
import sys
from itertools import islice
from pathlib import Path
from time import perf_counter

import fhir4ds

from run import check_runtime, translate


def ingest(conn, directory):
    loader = fhir4ds.FHIRDataLoader(conn)
    kinds = ["Patient", "Observation"]
    if (directory / "Condition.ndjson").is_file():
        kinds.append("Condition")
    for kind in kinds:
        with (directory / f"{kind}.ndjson").open() as source:
            while batch := list(islice(source, 10000)):
                loader.load_resources([json.loads(line) for line in batch])
    return dict(conn.execute("SELECT resourceType, count(*) FROM resources GROUP BY 1").fetchall())


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=["import", "query", "translate", "query-sql"])
    parser.add_argument("database", type=Path)
    parser.add_argument("source", type=Path, help="NDJSON directory, cohort CQL or trusted generated SQL")
    args = parser.parse_args()
    importing = args.action == "import"
    if importing and args.database.exists():
        parser.error("Use a new database path for each import")
    if not importing and not args.database.is_file():
        parser.error("Missing database")
    with fhir4ds.create_connection(database=str(args.database), threads=2) as conn:
        check_runtime(conn)
        start = perf_counter()
        if importing:
            result = ingest(conn, args.source)
            print(json.dumps({"load_s": perf_counter() - start}), file=sys.stderr)
        else:
            sql = args.source.read_text() if args.action == "query-sql" else translate(conn, args.source)
            translated = perf_counter()
            timing = "read_sql_s" if args.action == "query-sql" else "translate_s"
            if args.action == "translate":
                print(json.dumps({timing: translated - start}), file=sys.stderr)
                print(sql)
                return
            rows = conn.execute(sql).fetchall()
            print(json.dumps({timing: translated - start,
                              "execute_fetch_s": perf_counter() - translated}), file=sys.stderr)
            if any(type(value) is not bool for _, value in rows):
                raise ValueError("This benchmark requires a Boolean for every patient")
            result = [patient for patient, value in rows if value]
    print(json.dumps(result))


if __name__ == "__main__":
    main()
