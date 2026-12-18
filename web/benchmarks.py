"""Check the published cohorts and package aggregate measurements for the read-only UI."""
import csv
import hashlib
import json
from pathlib import Path
from urllib.parse import urlencode

BENCH = Path(__file__).resolve().parents[1] / "bench"
CASES = ("original", "rare", "frequent", "absent", "calcium_date", "calcium_high",
         "weight_date", "weight_high")
ENGINES = {"cqlbase", "duckdb", "fhir4ds", "rocks"}


def validate_times(report, engines):
    for query in report["queries"].values():
        times = query["samples_ns"]
        if set(times) != engines or any(len(row) != 9 or
                any(type(ns) is not int or ns <= 0 for ns in row) for row in times.values()):
            raise ValueError("Missing or invalid timing samples")


def validate(report):
    rounds = ["first", "warmup"] + [f"run-{i}" for i in range(1, 8)]
    engines = set(report["workers"])
    incomplete = report.get("incomplete", {})
    if (report["rounds"] != rounds or "cqlbase" not in engines or len(engines) < 2
            or engines | set(incomplete) != ENGINES or engines.intersection(incomplete)
            or any(v["outcome"] not in ("timeout", "oom") for v in incomplete.values())
            or set(report["queries"]) != set(CASES) or report["memory_mib"] != 3584):
        raise ValueError("Unexpected benchmark protocol")
    validate_times(report, engines)


def search_samples(report):
    size = report["files"]["Patient.ndjson"]["rows"]
    search = json.loads((BENCH / f"dashboard/search-{size}.json").read_text())
    engines = {"cqlbase", "blaze", "aidbox"}
    if (search["files"] != report["files"] or set(search["versions"]) != engines
            or set(search["queries"]) != set(CASES[:4])):
        raise ValueError("Unexpected HTTP benchmark inputs")
    for name, row in search["queries"].items():
        oracle = report["queries"][name]
        token = oracle["system"] + "|" + oracle["code"]
        path = "/Patient?" + urlencode({"_has:Observation:subject:code": token, "_elements": "id", "_count": size})
        if row["path"] != path or any(row[k] != oracle[k] for k in ("patients", "ids_sha256", "system", "code")):
            raise ValueError(f"Different HTTP cohort for {name}")
        if size > 1000 and (set(row["pages"]) != engines or any(
                type(n) is not int or n < 1 for n in row["pages"].values())):
            raise ValueError(f"Invalid HTTP page count for {name}")
    validate_times(search, engines)
    return search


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


def point_peaks():
    with (BENCH / "resident/lookup/overall-memory.csv").open() as source:
        peaks = {row["build"]: int(row["max_rss_kib"]) for row in csv.DictReader(source)}
    return {key: max(peaks[key + "1"], peaks[key + "2"]) for key in ("start", "end")}


def service_samples(report):
    # Blaze includes compilation, loopback HTTP and retrieval of a stored List.
    size = report["files"]["Patient.ndjson"]["rows"]
    blaze = json.loads((BENCH / f"blaze/{size}.json").read_text())
    resources = {name.split(".")[0]: info["rows"] for name, info in report["files"].items()}
    if (blaze["import"]["resources"] != resources or blaze["warmups"] != 2
            or (size != 1000 and blaze["files"] != report["files"])
            or blaze["cpus"] != [2, 3] or blaze["heap"] != "2g"
            or blaze["cql_sha256"] != hashlib.sha256((BENCH.parent / "examples/Cohort.cql").read_bytes()).hexdigest()):
        raise ValueError(f"Unexpected Blaze protocol for {size}")
    rows, peaks = {}, {}
    for case in blaze["queries"]:
        name = case["label"]
        if name not in CASES:
            continue
        oracle = report["queries"][name]
        run = case["modes"]["subject-list"]
        peaks[name] = run["memory_after"]["peak_rss_bytes"]
        samples = [run["first"], *run["samples"]]
        expected = {"ResultIsTrue": oracle["patients"], "ResultIsFalse": size - oracle["patients"],
                    "ResultIsNull": 0}
        if (peaks[name] <= 0 or case["code"] != oracle["code"] or case["ids_sha256"] != oracle["ids_sha256"]
                or case["partition"] != expected or name in rows or len(samples) != 8
                or any(s["count"] != oracle["patients"] or s["total_ms"] <= 0 for s in samples)):
            raise ValueError(f"Blaze cohort mismatch for {name}")
        rows[name] = {key: [sample[key] for sample in samples] for key in
                      ("total_ms", "server_compile_ms", "server_evaluation_ms", "list_request_ms")}
    if set(rows) != set(CASES[:4]):
        raise ValueError("Incomplete Blaze run")
    return dict(version=blaze["blaze"], peak_rss_bytes=peaks,
                rounds=["first", *report["rounds"][2:]], queries=rows)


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
    searches = {size: search_samples(cohorts[size]) for size in ("1000", "100000")}
    measures = {size: service_samples(cohorts[size]) for size in ("1000", "100000")}
    return dict(cohorts=cohorts, point_ns=point_samples(cohorts["5000"]),
                point_peak_kib=point_peaks(), measures=measures, searches=searches)
