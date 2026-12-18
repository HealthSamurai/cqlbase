"""Check both sets of ID lists against the independent snapshot, then export portable rows."""
import argparse
import csv
import hashlib
import json
from pathlib import Path
import sys


def verify_ids(path, oracle):
    return check_ids(json.loads(path.read_text()), oracle, path)


def check_ids(values, oracle, path):
    if not isinstance(values, list) or not all(isinstance(value, str) for value in values):
        raise ValueError(f"{path}: expected an array of patient IDs")
    ids = [value.removeprefix("Patient/") for value in values]
    if len(set(ids)) != len(ids):
        raise ValueError(f"{path}: duplicate patient")
    digest = hashlib.sha256("".join(key + "\n" for key in sorted(ids)).encode()).hexdigest()
    if digest != oracle["ids_sha256"] or len(ids) != oracle["patients"]:
        raise ValueError(f"{path}: wrong cohort, got {len(ids)} patients, digest {digest}")
    return len(ids), digest


def collect(manifest, roots, reuse_import):
    hashes = {name: info["sha256"] for name, info in manifest["files"].items()}
    environments = set()
    for engine, root, fmt in roots:
        changed = "changed-" + manifest["queries"]["rare"]["code"]
        stages = ["import-none", "first-17861-6", changed, "repeat-17861-6",
                  "translate-17861-6", f"repeat-{fmt}-17861-6"]
        if not reuse_import:
            stages.append("total-17861-6")
        for stage in stages:
            folder = root / stage
            meta = json.loads((folder / "run.json").read_text())
            if meta["input_sha256"] != hashes:
                raise ValueError(f"{folder}: input hash mismatch")
            environments.add((meta["host"], tuple(meta["cpu_ids"]), meta["memory_mib"], meta["parent_limit"]))
            if len(environments) > 1:
                raise ValueError(f"{folder}: inconsistent host, CPU set or memory limits")
            samples = [json.loads(line) for line in (folder / "samples.jsonl").read_text().splitlines()]
            expected = ["run-1"]
            if stage.startswith("repeat-"):
                expected = ["warmup-1", "warmup-2"] + [f"run-{i}" for i in range(1, 8)]
            if [s["sample"] for s in samples] != expected:
                raise ValueError(f"{folder}: incomplete run")
            for sample in samples:
                if sample["outcome"] != "ok":
                    raise ValueError(f"{folder}: {sample}")
                count = digest = None
                if stage != "import-none" and not stage.startswith("translate-"):
                    if meta["mode"] != "ids":
                        raise ValueError(f"{folder}: expected ID lists")
                    key = "rare" if stage == changed else "original"
                    count, digest = verify_ids(folder / (sample["sample"] + ".out"), manifest["queries"][key])
                yield dict(engine=engine, build=meta["build"], stage=stage, **sample,
                           patients=count, ids_sha256=digest)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("manifest", type=Path)
    parser.add_argument("fhir", type=Path)
    parser.add_argument("engine", type=Path)
    parser.add_argument("--reuse-import", action="store_true")
    args = parser.parse_args()
    roots = [("FHIR4DS", args.fhir, "sql"), ("CQLbase", args.engine, "elm")]
    rows = list(collect(json.loads(args.manifest.read_text()), roots, args.reuse_import))
    writer = csv.DictWriter(sys.stdout, fieldnames=rows[0].keys(), lineterminator="\n")
    writer.writeheader()
    writer.writerows(rows)
