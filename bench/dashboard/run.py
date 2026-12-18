"""Measure four prepared cohort readers. Publish only verified aggregate data."""
import argparse
import json
import os
from pathlib import Path
import re
import subprocess
import sys
from importlib.metadata import version

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "resident"))
import compare
import filters


def main(args):
    if len(os.sched_getaffinity(0)) != 1:
        raise ValueError("Pin this comparison to one logical CPU")
    manifest = json.loads((args.dataset / "manifest.json").read_text())
    manifest["queries"].update(json.loads((args.stores / "filters.json").read_text()))
    args.cases = (*compare.CASES, *filters.CASES)
    args.out.mkdir()
    template = Path("examples/Cohort.cql").read_text()
    queries, files, sql = {}, [], []
    for name in args.cases:
        oracle = manifest["queries"][name]
        code = oracle["code"]
        if not re.fullmatch("[a-z0-9-]+", code):
            raise ValueError("Unexpected code")
        source = filters.cql(name) if name in filters.CASES else template.replace("17861-6", code)
        path = args.out / f"{name}.cql"
        path.write_text(source)
        files.append(path)
        sql.append(name if name in filters.CASES else code)
        queries[name] = dict(**oracle, cql=source, samples_ns={})

    versions = {"cqlbase": args.build, "duckdb": version("duckdb"),
                "fhir4ds": version("fhir4ds-v2"), "rocks": args.rocks_version}
    workers, incomplete = {}, {}
    hashes = {name: info["sha256"] for name, info in manifest["files"].items()}
    databases = {"cqlbase": args.stores / "study.db", "rocks": args.stores / "kv",
                 "duckdb": args.stores / "typed.db", "fhir4ds": args.fhir4ds}
    for engine, db in databases.items():
        if not db.exists():
            raise FileNotFoundError(db)
        if engine in ("cqlbase", "rocks"):
            exe = args.out / f"{engine}-worker"
            subprocess.run(["sbcl", "--script", "bench/dashboard/worker.lisp", exe,
                            *(["rocks"] if engine == "rocks" else [])], check=True)
            command, sources = [exe], files
        else:
            command = [sys.executable, "bench/resident/sql.py", engine]
            sources = ["--single-thread", *(sql if engine == "duckdb" else files)]
        try:
            folder = compare.measure(args, engine, db, command, sources, threads=1, timeout=900)
        except subprocess.CalledProcessError:
            folder = args.out / engine
            sample = json.loads((folder / "samples.jsonl").read_text())
            if sample["outcome"] not in ("timeout", "oom"):
                raise
            incomplete[engine] = dict(version=versions[engine], outcome=sample["outcome"],
                                      wall_ns=sample["wall_ns"], cgroup_peak_bytes=sample["cgroup_peak_bytes"])
        meta = json.loads((folder / "run.json").read_text())
        if (meta["input_sha256"] != hashes or meta["cpu_ids"] != list(os.sched_getaffinity(0))
                or meta["memory_mib"] != 3584 or meta["timeout"] != 900):
            raise ValueError("Input or CPU changed during comparison")
        if engine in incomplete:
            print(f"{engine} hit a resource limit, excluding the entire run", flush=True)
            continue
        sample = json.loads((folder / "samples.jsonl").read_text())
        if sample["outcome"] != "ok":
            raise ValueError(f"{engine} failed")
        workers[engine] = dict(version=versions[engine], max_rss_kib=sample["max_rss_kib"],
                               database_bytes=sample["database_bytes"])
        for _, _, name, _, ns, _, _ in compare.collect(folder, manifest, args.cases):
            queries[name]["samples_ns"].setdefault(engine, []).append(ns)
        print(f"{engine} verified", flush=True)

    result = dict(files=manifest["files"], cpu=meta["cpu_ids"][0], memory_mib=meta["memory_mib"],
                  rounds=compare.ROUNDS, workers=workers, queries=queries)
    if incomplete:
        result["incomplete"] = incomplete
    (args.out / "report.json").write_text(json.dumps(result, indent=2) + "\n")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ("dataset", "stores", "fhir4ds", "out"):
        parser.add_argument(name, type=Path)
    parser.add_argument("--build", required=True, help="CQLbase revision under test")
    parser.add_argument("--rocks-version", required=True, help="Linked librocksdb version")
    main(parser.parse_args())
