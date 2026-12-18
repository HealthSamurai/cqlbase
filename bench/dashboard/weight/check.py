"""Verify every response before publishing aggregate times. Never emit patient IDs."""
import hashlib
import json
from pathlib import Path
from statistics import median
import sys

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parents[1]))
from verify_samples import check_ids

study = json.loads((HERE.parent / "results/1000000.json").read_text())
expected = study["queries"]["weight_high"]
# Independent counts from the raw NDJSON. The last bin includes five or more.
chart = [expected["patients"], expected["observations"], [379740, 344900, 179433, 69992, 20307, 5628]]


def samples(path, sql):
    result = {"ids": [], "chart": []}
    if sql:
        result["tsv"] = []
    with path.open() as stream:
        for _ in range(3):
            elapsed, ids, *buffer = json.loads(stream.readline())
            check_ids(ids, expected, path)
            if sql:
                fetched, = buffer
                if not 0 < fetched <= elapsed:
                    raise ValueError(f"{path}: invalid TSV time")
                result["tsv"].append(fetched)
            duration, values = json.loads(stream.readline())
            if values != chart or min(elapsed, duration) <= 0:
                raise ValueError(f"{path}: unexpected distribution or timing")
            result["ids"].append(elapsed)
            result["chart"].append(duration)
        if stream.read().strip():
            raise ValueError(f"{path}: unexpected extra rows")
    return result


if __name__ == "__main__":
    source, runs = map(Path, sys.argv[1:])
    for name, info in study["files"].items():
        with (source / name).open("rb") as stream:
            if hashlib.file_digest(stream, "sha256").hexdigest() != info["sha256"]:
                raise ValueError(f"{name}: wrong input")
    report = dict(ids_sha256=expected["ids_sha256"], patients=chart[0], observations=chart[1], bins=chart[2])
    for name, prefix in [("chdb", "sql"), ("cqlbase", "cql")]:
        trials = [samples(runs / f"{prefix}{i}.jsonl", prefix == "sql") for i in (1, 2)]
        warm = {k: median(trials[0][k][1:] + trials[1][k][1:]) for k in trials[0]}
        report[name] = dict(samples_ns=trials, warm_median_ns=warm)
    print(json.dumps(report, indent=2))
