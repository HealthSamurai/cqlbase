"""Check the published cohorts and package aggregate measurements for the read-only UI."""
import csv
import json
from pathlib import Path

BENCH = Path(__file__).resolve().parents[1] / "bench"
CASES = ("original", "rare", "frequent", "absent", "calcium_date", "calcium_high",
         "weight_date", "weight_high")
ENGINES = {"cqlbase", "duckdb", "fhir4ds", "rocks"}


def validate(report):
    rounds = ["first", "warmup"] + [f"run-{i}" for i in range(1, 8)]
    if (report["rounds"] != rounds or set(report["workers"]) != ENGINES
            or set(report["queries"]) != set(CASES) or report["memory_mib"] != 3584):
        raise ValueError("Unexpected benchmark protocol")
    for query in report["queries"].values():
        times = query["samples_ns"]
        if set(times) != ENGINES or any(len(row) != len(rounds) or
                any(type(ns) is not int or ns <= 0 for ns in row) for row in times.values()):
            raise ValueError("Missing or invalid timing samples")


def point_samples(report):
    # The two file versions and the adapter share the same 5k permutations.
    data = {}
    folder = BENCH / "resident/lookup"
    with (folder / "overall.csv").open() as source:
        for row in csv.DictReader(source):
            name = row["case"]
            if name == "calcium_count":
                continue  # The adapter has no integer operation.
            if (int(row["patients"]) != 5000 or
                    int(row["positives"]) != report["queries"][name]["patients"]):
                raise ValueError(f"Different population for {name}")
            key = row["backend"]
            samples = data.setdefault(name, {}).setdefault(key, [])
            if int(row["round"]) != len(samples):
                raise ValueError("Incomplete point run")
            samples.append(int(row["wall_ns"]))
    expected = {f"{key}{n}" for key in ("start", "end", "rocks") for n in (1, 2)}
    if set(data) != set(CASES) or any(set(runs) != expected or any(len(s) != 8 for s in runs.values())
                                     for runs in data.values()):
        raise ValueError("Incomplete point comparison")
    return data


def service_samples(report):
    # Blaze includes compilation, loopback HTTP and retrieval of a stored List.
    blaze = json.loads((BENCH / "blaze/1000.json").read_text())
    rows = {}
    for case in blaze["queries"]:
        name = case["label"]
        if name not in CASES:
            continue
        oracle = report["queries"][name]
        samples = case["modes"]["subject-list"]["samples"]
        if (case["code"] != oracle["code"] or case["ids_sha256"] != oracle["ids_sha256"]
                or len(samples) != 7 or any(s["count"] != oracle["patients"] for s in samples)):
            raise ValueError(f"Blaze cohort mismatch for {name}")
        rows[name] = {key: [sample[key] for sample in samples] for key in
                      ("total_ms", "server_compile_ms", "server_evaluation_ms", "list_request_ms")}
    if set(rows) != set(CASES[:4]):
        raise ValueError("Incomplete Blaze run")
    return dict(version=blaze["blaze"], queries=rows)


def bundle():
    cohorts = {}
    for path in sorted((BENCH / "dashboard/results").glob("*.json")):
        report = json.loads(path.read_text())
        validate(report)
        size = path.stem
        if report["files"]["Patient.ndjson"]["rows"] != int(size):
            raise ValueError(f"Wrong population for {size}")
        if size in ("1000", "5000", "10000"):
            manifest = json.loads((BENCH / f"synthea/{size}.json").read_text())
            if report["files"] != manifest["files"]:
                raise ValueError(f"Unexpected Synthea files for {size}")
            for name in CASES[:4]:
                for key, expected in manifest["queries"][name].items():
                    if report["queries"][name][key] != expected:
                        raise ValueError(f"Different {name} cohort for {size}")
        cohorts[size] = report
    if len({r["cpu"] for r in cohorts.values()}) != 1:
        raise ValueError("Population runs used different CPUs")
    return dict(cohorts=cohorts, point_ns=point_samples(cohorts["5000"]),
                blaze=service_samples(cohorts["1000"]))
