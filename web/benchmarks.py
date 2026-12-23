"""Check the published cohorts and package aggregate measurements for the read-only UI."""
import json
from pathlib import Path

BENCH = Path(__file__).resolve().parents[1] / "bench"
CASES = ("original", "rare", "frequent", "absent", "calcium_date", "calcium_high",
         "weight_date", "weight_high")
ENGINES = {"cqlbase", "duckdb", "fhir4ds", "rocks"}
PRODUCTS = ("cqlbase", "blaze", "aidbox", "fhir4ds")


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


def comparison(report, folder):
    """Require a checked result or recorded failure for every product and predicate."""
    pending = json.loads((folder.parent / "pending.json").read_text())
    matrix = {"cohort": {}, "point": {}}
    for mode, runs in matrix.items():
        for key in PRODUCTS:
            path = folder / f"{key}-{mode}.json"
            if (mode == "cohort" and key == "fhir4ds" and key in report["workers"]
                    and not path.exists()):
                worker = report["workers"][key]
                runs[key] = dict(version=worker["version"], peak_bytes=worker["max_rss_kib"] * 1024,
                                 queries={k: dict(samples_ns=q["samples_ns"][key])
                                          for k, q in report["queries"].items()})
                continue
            if not path.exists() and int(folder.name) in pending.get(key, []):
                runs[key] = dict(pending=True, queries={k: dict(outcome="pending") for k in CASES})
                continue
            run = json.loads(path.read_text())
            if (run.pop("files") != report["files"] or set(run["queries"]) != set(CASES)
                    or not run["version"]):
                raise ValueError(f"{path}: different inputs, cases or missing version")
            if key == "aidbox":
                if run["peak_pss_kib"] <= 0 or run["memory_samples"] < 1:
                    raise ValueError(f"{path}: missing service memory samples")
            elif run["peak_bytes"] <= 0:
                raise ValueError(f"{path}: missing peak RSS")
            for name, result in run["queries"].items():
                if result.get("outcome") in ("error", "mismatch", "timeout", "oom"):
                    if "samples_ns" in result:
                        raise ValueError(f"{path}: failed test with ranked timings")
                    continue
                samples = result["samples_ns"]
                if ("outcome" in result or len(samples) not in (3, len(report["rounds"]))
                        or any(type(t) is not int or t <= 0 for t in samples)):
                    raise ValueError(f"{path}: invalid samples for {name}")
                if mode == "cohort":
                    if result["ids_sha256"] != report["queries"][name]["ids_sha256"]:
                        raise ValueError(f"{path}: different patients for {name}")
                elif type(result["answer"]) is not bool:
                    raise ValueError(f"{path}: expected a Boolean for {name}")
            runs[key] = run
    for key in PRODUCTS:
        if any(group[key].get("pending") for group in matrix.values()):
            continue
        if matrix["cohort"][key]["version"] != matrix["point"][key]["version"]:
            raise ValueError(f"{folder}: mixed {key} versions")
    for name in CASES:
        answers = {q["answer"] for run in matrix["point"].values()
                   if "answer" in (q := run["queries"][name])}
        if len(answers) != 1:
            raise ValueError(f"{folder}: inconsistent individual answers for {name}")
    return matrix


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
    if set(cohorts) != {"1000", "5000", "10000", "100000", "1000000"}:
        raise ValueError("Missing or unexpected population size")
    matrix = {size: comparison(report, BENCH / "dashboard/coverage" / size)
              for size, report in cohorts.items()}
    protocol = dict(host="Linux x86-64, AMD EPYC", cpu=3, memory_mib=3584, swap=False,
                    rounds=["first", "warm-1", "warm-2"], subject="first Patient in input order",
                    cold="first execution, uncontrolled OS caches", warm="median of executions 2 and 3",
                    memory="peak per group, RSS except sampled combined PSS for Aidbox + PostgreSQL",
                    interfaces=dict(cqlbase="prepared CQL", fhir4ds="prepared CQL to DuckDB SQL",
                                    aidbox="HTTP /$sql", blaze="HTTP $evaluate-measure"))
    inputs = {size: dict(files=r["files"], queries={name: {k: v for k, v in q.items() if k != "samples_ns"}
                                                   for name, q in r["queries"].items()})
              for size, r in cohorts.items()}
    return dict(protocol=protocol, matrix=matrix, cohorts=inputs)
