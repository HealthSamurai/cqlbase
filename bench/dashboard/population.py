"""Repeat a prepared reader on one existing dashboard snapshot."""
import argparse
import json
from pathlib import Path
import subprocess
import sys

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent / "resident"))
import compare


def run(args):
    study = json.loads((HERE / f"results/{args.size}.json").read_text())
    args.cases = tuple(study["queries"])
    args.out.mkdir(parents=True)
    sources = []
    for name in args.cases:
        path = args.out / f"{name}.cql"
        path.write_text(study["queries"][name]["cql"])
        sources.append(path)
    if args.engine == "cqlbase":
        exe = args.out / "worker"
        subprocess.run(["sbcl", "--script", HERE / "worker.lisp", exe], check=True)
        command = [exe]
    else:
        command = [sys.executable, HERE.parent / "resident/sql.py", "fhir4ds"]
        sources.insert(0, "--single-thread")
    folder = compare.measure(args, args.engine, args.db, command, sources, threads=1, timeout=7200)
    meta = json.loads((folder / "run.json").read_text())
    stats = json.loads((folder / "samples.jsonl").read_text())
    if (meta["input_sha256"] != {k: v["sha256"] for k, v in study["files"].items()}
            or meta["cpu_ids"] != [study["cpu"]] or meta["memory_mib"] != study["memory_mib"]
            or stats["outcome"] != "ok"):
        raise ValueError("Unexpected workload or worker failure")
    queries = {k: dict(samples_ns=[]) for k in args.cases}
    for _, _, name, _, elapsed, _, digest in compare.collect(folder, study, args.cases):
        queries[name]["samples_ns"].append(elapsed)
        queries[name]["ids_sha256"] = digest
    result = dict(version=args.build, files=study["files"], peak_bytes=stats["max_rss_kib"] * 1024,
                  queries=queries, wall_ns=stats["wall_ns"])
    (args.out / "cohorts.json").write_text(json.dumps(result, indent=2) + "\n")
    print(args.engine, args.size, "verified", flush=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("engine", choices=["cqlbase", "fhir4ds"])
    parser.add_argument("build")
    parser.add_argument("size", type=int)
    parser.add_argument("dataset", type=Path)
    parser.add_argument("db", type=Path)
    parser.add_argument("out", type=Path)
    run(parser.parse_args())
