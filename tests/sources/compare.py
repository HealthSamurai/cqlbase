"""Import one fixture from every source, compare snapshots and report the cost."""
import gzip
import json
import os
import pathlib
import statistics
import subprocess
import sys
import tempfile
import time

from support import ANSWERS, DATA, DEFINITION, ROOT, Endpoint, write_elm, write_parquet

RUNS = 5


def run(*arguments):
    """Return (JSON answer, seconds, MiB of the largest process)."""
    # GNU time starts the command from a small process. Linux carries the peak of the
    # starting process across exec, so measuring from this Python would report pyarrow.
    with tempfile.NamedTemporaryFile("r") as peak:
        start = time.perf_counter()
        result = subprocess.run(
            ["/usr/bin/time", "-f", "%M", "-o", peak.name, ROOT / "cqlbase",
             *map(str, arguments)], stdout=subprocess.PIPE,
            env={**os.environ, "CQLBASE_PYTHON": sys.executable})
        seconds = time.perf_counter() - start
        if result.returncode:
            sys.exit(f"cqlbase {arguments[0]} failed")
        return json.loads(result.stdout), seconds, int(peak.read()) / 1024


def patients(db, work):
    """Ask for every fixture patient. An unknown ID fails, so this covers the whole set."""
    elm = write_elm("17861-6", work / "query.json")
    ids = [json.loads(line)["id"] for line in
           (DATA / "Patient.ndjson").read_text("utf-8").splitlines()]
    return {name: run("query", db, elm, DEFINITION, "--patient", f"Patient/{name}")[0]
            for name in ids}


def main():
    with tempfile.TemporaryDirectory(prefix="cqlbase-compare-") as work:
        work = pathlib.Path(work)
        inputs = work / "inputs"
        (inputs / "plain").mkdir(parents=True)
        (inputs / "gzip").mkdir()
        for name in ("Patient.ndjson", "Observation.ndjson"):
            data = (DATA / name).read_bytes()
            (inputs / "plain" / name).write_bytes(data)
            (inputs / "gzip" / f"{name}.gz").write_bytes(gzip.compress(data))
        write_parquet(inputs / "sample.parquet")
        server = Endpoint()
        sources = {
            "NDJSON": ["import", inputs / "plain"],
            "gzip NDJSON": ["import", inputs / "gzip"],
            "FHIR search (local)": ["import-fhir", server.base, "--page-size", 2],
            "Parquet": ["import-parquet", inputs / "sample.parquet", "--batch-rows", 2],
        }
        imports = {name: [] for name in sources}
        databases = {name: work / f"{index}.db" for index, name in enumerate(sources)}
        for _ in range(RUNS):  # Interleave the sources so that drift affects all of them.
            for name, (command, *rest) in sources.items():
                imports[name].append(run(command, databases[name], *rest))
        server.close()
        for path in sorted(inputs.rglob("*"), reverse=True):
            path.rmdir() if path.is_dir() else path.unlink()
        inputs.rmdir()

        elm = {code: write_elm(code, work / f"{code}.json") for code in ANSWERS}
        reference, problems, rows = None, [], []
        for name, db in databases.items():
            counts = run("inspect", db)[0]
            if any(result[0] != counts for result in imports[name]):
                problems.append(f"{name}: import and inspect counts differ")
            queries = {code: [run("query", db, elm[code], DEFINITION) for _ in range(RUNS)]
                       for code in elm}
            answers = {code: sorted(results[0][0]) for code, results in queries.items()}
            if answers != ANSWERS:
                problems.append(f"{name}: expected {ANSWERS}, got {answers}")
            facts = {"counts": counts, "patients": patients(db, work), "answers": answers,
                     "snapshot bytes": db.read_bytes()}
            reference = reference or facts
            problems += [f"{name}: {key} differ from NDJSON"
                         for key in facts if facts[key] != reference[key]]
            timed = [result for results in queries.values() for result in results]
            rows.append([name, *(f"{statistics.median(column):.3f}" if index == 0
                                 else f"{max(column):.1f}"
                                 for results in (imports[name], timed)
                                 for index, column in enumerate(list(zip(*results))[1:]))])
        print("Counts:", json.dumps(reference["counts"]))
        print("Answers:", json.dumps(reference["answers"]))
        print("\n| Source | Import, median s | Import, peak MiB | Query, median s "
              "| Query, peak MiB |\n| --- | ---: | ---: | ---: | ---: |")
        for row in rows:
            print("|", " | ".join(row), "|")
        print("| Live Aidbox | separate run in bench/aidbox/README.md | | | |")
        if problems:
            sys.exit("\n".join(problems))
        print("\nAll snapshots are identical. Queries ran with the inputs deleted "
              "and the server stopped.")


main()
