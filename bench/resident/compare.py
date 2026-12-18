"""Measure prepared queries in three long-lived workers on a verified snapshot."""
import argparse
import csv
import json
from pathlib import Path
import re
import subprocess
import sys

import filters

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from verify_samples import check_ids

CASES = ("original", "rare", "frequent", "absent")
ROUNDS = ("first", "warmup", *(f"run-{i}" for i in range(1, 8)))


def measure(args, engine, database, cmd, sources, *, threads=None, timeout=300):
    dest = args.out / engine
    subprocess.run([
        sys.executable, "bench/measure.py", "--input", args.dataset / "input",
        "--build", args.build, "--threads", str(threads or (1 if engine == "cqlbase" else 2)),
        "--memory-mib", "3584", "--timeout", str(timeout), "--mode", "ids", "--stage", "resident",
        "--query", ",".join(args.cases), "--database", database, "--out", dest,
        "--file-cache", "uncontrolled", "--result-cache", "none", "--",
        *cmd, database, str(len(ROUNDS)), *sources,
    ], check=True)
    return dest


def collect(folder, manifest, cases):
    expected = [(sample, name) for sample in ROUNDS for name in cases]
    with (folder / "run-1.out").open() as f:
        for (sample, name), line in zip(expected, f, strict=True):
            ns, values = json.loads(line)
            if type(ns) is not int or ns <= 0:
                raise ValueError(f"{folder} {sample} {name}: invalid duration")
            oracle = manifest["queries"][name]
            count, digest = check_ids(values, oracle, f"{folder} {sample} {name}")
            yield folder.name, sample, name, oracle["code"], ns, count, digest


def main(args):
    manifest = json.loads((args.dataset / "manifest.json").read_text())
    args.cases = tuple(filters.CASES) if args.filters else CASES
    if args.filters:
        manifest["queries"] = json.loads(args.filters.read_text())
    hashes = {k: v["sha256"] for k, v in manifest["files"].items()}
    databases = {"cqlbase": args.cqlbase, "duckdb": args.duckdb, "fhir4ds": args.fhir4ds}
    if not all(path.is_file() for path in databases.values()):
        raise FileNotFoundError("Import all three databases first")
    args.out.mkdir()
    worker = args.out / "worker"
    subprocess.run(["sbcl", "--script", "bench/resident/worker.lisp", worker], check=True)
    source = Path("examples/Cohort.cql").read_text()
    sources = {name: [] for name in databases}
    for name in args.cases:
        code = manifest["queries"][name]["code"]
        if not re.fullmatch("[a-z0-9-]+", code):
            raise ValueError(f"Bad code in {name}")
        cql, elm = args.out / f"{name}.cql", args.out / f"{name}.json"
        cql.write_text(filters.cql(name) if args.filters else source.replace("17861-6", code))
        with elm.open("wb") as target:
            subprocess.run(["./cqlbase", "translate", cql], stdout=target, check=True)
        sources["cqlbase"].append(elm)
        sources["duckdb"].append(name if args.filters else code)
        sources["fhir4ds"].append(cql)

    samples, processes = [], []
    limits = set()
    for engine, database in databases.items():
        cmd = [worker] if engine == "cqlbase" else [".venv/bin/python", "bench/resident/sql.py", engine]
        folder = measure(args, engine, database, cmd, sources[engine])
        meta = json.loads((folder / "run.json").read_text())
        if meta["input_sha256"] != hashes:
            raise ValueError("Input no longer matches the manifest")
        limits.add((meta["host"], tuple(meta["cpu_ids"]), meta["memory_mib"], meta["parent_limit"]))
        if len(limits) != 1:
            raise ValueError("Inconsistent host, CPU set or memory limits")
        samples.extend(collect(folder, manifest, args.cases))
        process = json.loads((folder / "samples.jsonl").read_text())
        processes.append(dict(engine=engine, build=args.build, **process))
    with (args.out / "queries.csv").open("x") as f:
        writer = csv.writer(f, lineterminator="\n")
        writer.writerow(["engine", "sample", "case", "code", "execution_ns", "patients", "ids_sha256"])
        writer.writerows(samples)
    with (args.out / "workers.csv").open("x") as f:
        writer = csv.DictWriter(f, fieldnames=processes[0], lineterminator="\n")
        writer.writeheader()
        writer.writerows(processes)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ("dataset", "cqlbase", "fhir4ds", "duckdb", "out"):
        parser.add_argument(name, type=Path)
    parser.add_argument("--build", required=True)
    parser.add_argument("--filters", type=Path, help="Expected cohorts from filters.py")
    main(parser.parse_args())
