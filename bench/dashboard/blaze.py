"""Run each published cohort through Blaze. Keep the import for repeatable reads."""
import argparse
import hashlib
import json
from http.client import HTTPException
from pathlib import Path
import resource
import sys
import time

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent / "blaze"))
from run import DEFINITION, Server, import_data, register, evaluate, CheckFailed
from subject import record, subject


def individual(server, mid, patient):
    path = (f"/fhir/Measure/{mid}/$evaluate-measure?periodStart=2000&periodEnd=2030"
            f"&reportType=subject&subject=Patient/{patient}")
    start = time.perf_counter_ns()
    status, content = server.call("GET", path)
    if status != 200:
        raise CheckFailed(f"Individual report returned HTTP {status}")
    report = json.loads(content)
    group, = report["group"]
    population, = group["population"]
    count = population["count"]
    elapsed = time.perf_counter_ns() - start
    if (report["type"] != "individual" or report["status"] != "complete"
            or report["subject"]["reference"] != f"Patient/{patient}" or type(count) is not int or count not in (0, 1)):
        raise ValueError("Wrong individual MeasureReport")
    return elapsed, [patient] if count else []


def load(args, study):
    marker = args.out / "loaded.json"
    if marker.exists():
        if json.loads(marker.read_text()) != study["files"]:
            raise ValueError("Different input already loaded")
        return
    if (args.out / "db").exists():
        raise ValueError("Incomplete import. Use a fresh directory.")
    for name, info in study["files"].items():
        with (args.input / name).open("rb") as f:
            if hashlib.file_digest(f, "sha256").hexdigest() != info["sha256"]:
                raise ValueError(f"Different {name}")
    server = Server(args, args.out)
    try:
        server.start()
        report = import_data(server, args.input, 1000)
        print("Imported", report["resources"], round(report["total_ms"]), "ms", flush=True)
    finally:
        server.stop()
    marker.write_text(json.dumps(study["files"]))


def oom_kills():
    """Only call a failure OOM when the kernel recorded a kill in this cgroup."""
    try:
        group = Path("/proc/self/cgroup").read_text().removeprefix("0::/").strip()
        scope = Path("/sys/fs/cgroup") / group
        if scope.name == "runner":
            scope = scope.parent  # The delegated systemd service owns the memory limit.
        events = (scope / "memory.events").read_text()
        return int(dict(line.split() for line in events.splitlines())["oom_kill"])
    except FileNotFoundError:
        return 0


def measure(args, study, point=False):
    patient, answers = subject(args.input, study) if point else (None, None)
    path = args.out / ("lookup.json" if point else "cohorts.json")
    results, measures = {}, {}
    server = Server(args, args.out)
    try:
        server.start()
        peak = server.memory()["peak_rss_bytes"]
        for iteration in study["rounds"][:3]:
            for name, query in study["queries"].items():
                if "outcome" in results.get(name, {}):
                    continue
                print(iteration, name, "started", flush=True)
                before = oom_kills()
                try:
                    if name not in measures:
                        # Blaze needs FHIRHelpers to convert an OffsetDateTime to an ELM DateTime.
                        cql = query["cql"].replace("(O.effective as FHIR.dateTime).value",
                                                   "FHIRHelpers.ToDateTime(O.effective as FHIR.dateTime)")
                        measures[name] = register(server, cql, DEFINITION, name + str(time.time_ns()))
                    mid = measures[name]
                    if point:
                        elapsed, ids = individual(server, mid, patient)
                    else:
                        timing, ids = evaluate(server, mid, "subject-list")
                        if timing["count"] != len(ids):
                            raise ValueError("Wrong MeasureReport count")
                        elapsed = round(timing["total_ms"] * 1e6)
                    peak = max(peak, server.memory()["peak_rss_bytes"])
                    record(results, name, query, elapsed, ids, patient, answers)
                    del ids
                except (CheckFailed, OSError, HTTPException, ValueError, KeyError) as error:
                    print(name, type(error).__name__, str(error)[:250], flush=True)
                    outcome = "mismatch" if isinstance(error, ValueError) else "error"
                    killed = oom_kills() > before
                    results[name] = {"outcome": "oom" if killed else outcome}
                    server.connection.close()
                    if killed or server.process.poll() is not None:
                        # An exited JVM has no VmRSS or VmHWM in /proc. Reap it
                        # before reading the Linux child high-water mark.
                        server.stop()
                        peak = max(peak, resource.getrusage(resource.RUSAGE_CHILDREN).ru_maxrss * 1024)
                        server = Server(args, args.out)
                        server.start()
            print(iteration, "finished", flush=True)
            path.write_text(json.dumps(dict(version="1.14.0", files=study["files"], queries=results,
                                            peak_bytes=peak), indent=2) + "\n")
        server.check_sockets()
    finally:
        server.stop()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("blaze", type=Path)
    parser.add_argument("size", type=int)
    parser.add_argument("input", type=Path)
    parser.add_argument("out", type=Path)
    parser.add_argument("--port", type=int, default=19654)
    args = parser.parse_args()
    args.heap = "2g"
    args.out = args.out.resolve()
    args.out.mkdir(exist_ok=True, parents=True)
    study = json.loads((HERE / f"results/{args.size}.json").read_text())
    load(args, study)
    measure(args, study)
    measure(args, study, point=True)
