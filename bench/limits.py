"""Run source CQL in fresh processes on the verified #17 snapshots, sequentially."""
import argparse
import csv
import json
from pathlib import Path
import subprocess
import sys

from verify_samples import verify_ids


def invoke(args, engine, cap, code, library, output):
    database = args.benchmark / engine / "study.db"
    if engine == "fhir4ds":
        cmd = [sys.executable, "bench/fhir4ds/persistent.py", "query", database, library]
    else:
        cmd = ["./cqlbase", "query", database, library, "InInitialPopulation"]
    status = subprocess.run([
        "/usr/bin/python3", "bench/measure.py", "--input", args.dataset / "input",
        "--build", args.build, "--threads", "2" if engine == "fhir4ds" else "1",
        "--memory-mib", str(cap), "--timeout", "60", "--mode", "ids", "--stage", "first",
        "--query", code, "--database", database, "--out", output, "--file-cache", "uncontrolled",
        "--result-cache", "none", "--", *cmd,
    ])
    row = json.loads((output / "samples.jsonl").read_text())
    if status.returncode and row["outcome"] not in {"oom", "timeout", "error"}:
        status.check_returncode()
    return row


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("dataset", type=Path)
    parser.add_argument("benchmark", type=Path, help="directory produced by compare.sh")
    parser.add_argument("out", type=Path)
    parser.add_argument("--build", required=True)
    args = parser.parse_args()
    manifest = json.loads((args.dataset / "manifest.json").read_text())
    hashes = {k: v["sha256"] for k, v in manifest["files"].items()}
    for engine in ("fhir4ds", "cqlbase"):
        meta = json.loads((args.benchmark / engine / "import-none/run.json").read_text())
        if meta["input_sha256"] != hashes:
            parser.error(f"{engine} was imported from a different snapshot")

    args.out.mkdir()
    original = Path("examples/Cohort.cql").read_text()
    with (args.out / "limits.csv").open("x") as f:
        writer = None
        for label in ("original", "rare", "frequent", "absent"):
            oracle = manifest["queries"][label]
            code = oracle["code"]
            library = args.out / f"{label}.cql"
            library.write_text(original.replace("17861-6", code))
            for cap in ([128, 256, 512] if label == "original" else [512]):
                for engine in ("fhir4ds", "cqlbase"):
                    output = args.out / f"{engine}-{label}-{cap}"
                    sample = invoke(args, engine, cap, code, library, output)
                    count = digest = None
                    if sample["outcome"] == "ok":
                        count, digest = verify_ids(output / "run-1.out", oracle)
                    record = dict(engine=engine, code=code, limit_mib=cap, **sample,
                                  patients=count, ids_sha256=digest)
                    if writer is None:
                        writer = csv.DictWriter(f, fieldnames=record.keys(), lineterminator="\n")
                        writer.writeheader()
                    writer.writerow(record)
                    f.flush()
