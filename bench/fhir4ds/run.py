"""Run a synthetic Patient/Observation cohort through native FHIR4DS."""
import argparse
import json
import platform
import sys
from importlib.metadata import version
from pathlib import Path
from time import perf_counter

import fhir4ds
from fhir4ds.cql import CQLToSQLTranslator, parse_cql

OUTPUT = {"InInitialPopulation": "InInitialPopulation"}


def check_runtime(conn):
    loaded = dict(conn.execute("""
        SELECT extension_name, loaded FROM duckdb_extensions()
        WHERE extension_name IN ('cql', 'fhirpath')
    """).fetchall())
    extensions = {name: bool(loaded.get(name)) for name in ("cql", "fhirpath")}
    runtime = {
        "python": platform.python_version(),
        "platform": platform.platform(),
        "fhir4ds-v2": version("fhir4ds-v2"),
        "duckdb": conn.execute("SELECT version()").fetchone()[0],
        "native_loaded": extensions,
    }
    print(json.dumps(runtime), file=sys.stderr)
    if not all(extensions.values()):
        raise SystemExit("Native extension missing (Python fallback). Check TMPDIR and the pinned versions.")


def load(conn, dataset):
    loader = fhir4ds.FHIRDataLoader(conn)
    for name in ("Patient", "Observation"):
        loader.load_ndjson(dataset / f"{name}.ndjson")
    return dict(conn.execute("SELECT resourceType, count(*) FROM resources GROUP BY 1").fetchall())


def translate(conn, library):
    parsed = parse_cql(library.read_text(encoding="utf-8"))
    return CQLToSQLTranslator(connection=conn).translate_library_to_population_sql(
        library=parsed, output_columns=OUTPUT
    )


def evaluate(conn, library):
    start = perf_counter()
    sql = translate(conn, library)
    translated = perf_counter()
    result = conn.execute(sql)
    rows = result.fetchall()
    finished = perf_counter()
    return {
        "columns": [column[0] for column in result.description],
        "rows": rows,
        "translate_s": translated - start,
        "execute_fetch_s": finished - translated,
    }


def run(dataset, library):
    start = perf_counter()
    with fhir4ds.create_connection() as conn:
        opened = perf_counter()
        check_runtime(conn)
        before_load = perf_counter()
        counts = load(conn, dataset)
        loaded = perf_counter()
        report = evaluate(conn, library)
        report.update(resources=counts, connect_s=opened - start, load_s=loaded - before_load)
        return report


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("dataset", type=Path)
    parser.add_argument("library", type=Path)
    args = parser.parse_args()
    print(json.dumps(run(args.dataset, args.library), allow_nan=False))
