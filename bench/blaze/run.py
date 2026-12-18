"""Import a Patient/Observation snapshot into an isolated Blaze and measure one CQL cohort.

Linux x86-64, Python 3.12, standard library only. Run fetch.sh first.
"""
import argparse
import base64
import hashlib
import http.client
import json
import os
import platform
import re
import shutil
import signal
import socket
import statistics
import subprocess
import sys
import tempfile
import time
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
HERE = Path(__file__).resolve().parent
CODE = "17861-6"
DEFINITION = "InInitialPopulation"
LOOPBACK = {"0100007F", "0000000000000000FFFF00000100007F", "00000000000000000000000001000000"}
# The image's own flags, see the Dockerfile of the pinned release.
IMAGE_FLAGS = ["-XX:+UseCompactObjectHeaders", "--enable-native-access=ALL-UNNAMED",
               "--sun-misc-unsafe-memory-access=allow"]
DURATION_URL = "https://blaze-server.org/fhir/StructureDefinition/eval-duration"
COMPILE_METRIC = re.compile(r"^fhir_evaluate_measure_compile_duration_seconds_(sum|count) (\S+)$", re.M)
MODES = ("population", "subject-list")


class CheckFailed(Exception):
    pass


# --- Pure helpers -----------------------------------------------------------

def listeners(table):
    """Return (address, port, inode) for every listening row of /proc/net/tcp{,6}."""
    rows = [line.split() for line in table.splitlines()[1:]]
    return [(address, int(port, 16), row[9]) for row in rows if row[3] == "0A"
            for address, port in [row[1].split(":")]]


def compile_totals(metrics):
    """Return (seconds, count) from the Prometheus text. The metric appears after first use."""
    values = {key: float(value) for key, value in COMPILE_METRIC.findall(metrics)}
    return values.get("sum", 0.0), int(values.get("count", 0))


def busy_ticks(stat, cpus):
    """Sum the non-idle ticks of the selected CPUs in /proc/stat."""
    total = 0
    for line in stat.splitlines():
        name, *fields = line.split()
        if name in {f"cpu{cpu}" for cpu in cpus}:
            user, nice, system, _idle, _iowait, irq, softirq, steal = map(int, fields[:8])
            total += user + nice + system + irq + softirq + steal
    return total


def batches(lines, size):
    """Turn NDJSON lines into transaction Bundles that keep the original IDs."""
    entries = []
    for line in lines:
        if not line.strip():
            continue
        resource = json.loads(line)
        url = f"{resource['resourceType']}/{resource['id']}"
        # The original line is embedded verbatim.
        entries.append('{"resource":%s,"request":{"method":"PUT","url":%s}}'
                       % (line.strip(), json.dumps(url)))
        if len(entries) == size:
            yield bundle(entries), len(entries)
            entries = []
    if entries:
        yield bundle(entries), len(entries)


def bundle(entries):
    return ('{"resourceType":"Bundle","type":"transaction","entry":[%s]}' % ",".join(entries)).encode()


def library(cql, url):
    return {"resourceType": "Library", "url": url, "status": "active",
            "type": {"coding": [{"system": "http://terminology.hl7.org/CodeSystem/library-type",
                                 "code": "logic-library"}]},
            "content": [{"contentType": "text/cql", "data": base64.b64encode(cql.encode()).decode()}]}


def measure(url, library_url, expression):
    def concept(system, code):
        return {"coding": [{"system": system, "code": code}]}
    terminology = "http://terminology.hl7.org/CodeSystem/"
    return {"resourceType": "Measure", "url": url, "status": "active", "library": [library_url],
            "subjectCodeableConcept": concept("http://hl7.org/fhir/resource-types", "Patient"),
            "scoring": concept(terminology + "measure-scoring", "cohort"),
            "group": [{"population": [{
                "code": concept(terminology + "measure-population", "initial-population"),
                "criteria": {"language": "text/cql-identifier", "expression": expression}}]}]}


def read_report(report, mode):
    """Return (count, List reference or None, server evaluation milliseconds)."""
    expected_type = {"population": "summary", "subject-list": "subject-list"}[mode]
    if report.get("status") != "complete" or report.get("type") != expected_type:
        raise CheckFailed(f"Unexpected MeasureReport status or type: {json.dumps(report)[:500]}")
    if len(report["group"]) != 1 or len(report["group"][0]["population"]) != 1:
        raise CheckFailed("Expected one group with one population")
    population = report["group"][0]["population"][0]
    durations = [e["valueQuantity"] for e in report.get("extension", []) if e["url"] == DURATION_URL]
    if len(durations) != 1 or durations[0].get("code") != "s":
        raise CheckFailed("Missing evaluation duration in seconds")
    return (population["count"], population.get("subjectResults", {}).get("reference"),
            durations[0]["value"] * 1000)


def member_ids(resource):
    """Map Patient references to bare IDs, rejecting duplicates before any set conversion."""
    ids = []
    for entry in resource.get("entry", []):
        reference = entry["item"]["reference"]
        if not reference.startswith("Patient/") or reference.count("/") != 1:
            raise CheckFailed(f"Unexpected subject reference: {reference}")
        ids.append(reference.removeprefix("Patient/"))
    duplicates = len(ids) - len(set(ids))
    if duplicates:
        raise CheckFailed(f"{duplicates} duplicate patients in {resource.get('id')}")
    return ids


def compare(actual, expected):
    missing, extra = sorted(set(expected) - set(actual)), sorted(set(actual) - set(expected))
    if missing or extra:
        raise CheckFailed(f"{len(missing)} missing {missing[:5]}, {len(extra)} unexpected {extra[:5]}")


def cases(snapshot):
    """Return [(label, code, expected IDs)]. Never passed to the timed functions."""
    if snapshot is None:
        answers = json.loads((ROOT / "tests/expected.json").read_text())
        return [("original", CODE, [key for key, value in answers.items() if value]),
                ("alternate", "718-7", ["E"])]
    manifest = json.loads((snapshot / "manifest.json").read_text())
    for name, info in manifest["files"].items():
        with (snapshot / "input" / name).open("rb") as source:
            if hashlib.file_digest(source, "sha256").hexdigest() != info["sha256"]:
                raise CheckFailed(f"{name} differs from the manifest")
    found = []
    for label, query in manifest["queries"].items():
        content = (snapshot / f"{label}.ids").read_bytes()
        if hashlib.sha256(content).hexdigest() != query["ids_sha256"]:
            raise CheckFailed(f"{label}.ids differs from the manifest")
        found.append((label, query["code"], content.decode().split()))
    return found


# --- Server -----------------------------------------------------------------

class Server:
    """One Blaze process that is stopped unless every listening socket is on loopback."""

    def __init__(self, args, work):
        self.args, self.work, self.process, self.connection = args, work, None, None
        self.ports = (args.port, args.port + 1)

    def start(self):
        for port in self.ports:
            with socket.socket() as probe:
                probe.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
                probe.bind(("127.0.0.1", port))  # fails if the port is taken
        home = self.args.blaze.resolve()
        environment = {
            "PATH": "/usr/bin:/bin", "HOME": str(self.work), "LANG": "C.UTF-8",
            "LD_PRELOAD": str(next(home.glob("usr/lib/*/libjemalloc.so.2"))),
            "STORAGE": "standalone",
            "SERVER_PORT": str(self.ports[0]), "METRICS_SERVER_PORT": str(self.ports[1]),
            "BASE_URL": f"http://127.0.0.1:{self.ports[0]}",
            # The shared snapshot omits Encounters that its Observations reference.
            "ENFORCE_REFERENTIAL_INTEGRITY": "false",
            # Keep repeated requests from storing reports. Subject Lists are always stored.
            "FHIR_OPERATION_EVALUATE_MEASURE_REPORT_PERSISTENCE": "false",
        }
        for name in ("INDEX", "TRANSACTION", "RESOURCE", "ADMIN_INDEX", "ADMIN_TRANSACTION"):
            environment[f"{name}_DB_DIR"] = str(self.work / "db" / name.lower())
        (self.work / "db").mkdir(exist_ok=True)
        self.command = [str(home / "opt/java/openjdk/bin/java"),
                        *IMAGE_FLAGS, f"-Xmx{self.args.heap}", "-cp",
                        str(home / "app/blaze-standalone.jar"), "clojure.main",
                        str(HERE / "launcher.clj")]
        self.environment = environment
        begin = time.perf_counter()
        with (self.work / "server.log").open("ab") as log:
            self.process = subprocess.Popen(self.command, env=environment, cwd=self.work,
                                            stdin=subprocess.DEVNULL, stdout=log, stderr=log)
        while True:
            if self.process.poll() is not None:
                raise CheckFailed(f"Blaze exited with {self.process.returncode}:\n{self.log_tail()}")
            if time.perf_counter() - begin > 180:
                raise CheckFailed(f"Blaze did not become healthy:\n{self.log_tail()}")
            if {port for _, port in self.check_sockets()} == set(self.ports):
                break
            time.sleep(0.05)
        self.connection = http.client.HTTPConnection("127.0.0.1", self.ports[0], timeout=3600)
        status, body = self.call("GET", "/health")
        if (status, body) != (200, b"OK"):
            raise CheckFailed(f"Health check returned {status} {body[:200]!r}")
        return (time.perf_counter() - begin) * 1000

    def log_tail(self):
        return (self.work / "server.log").read_text(errors="replace")[-3000:]

    def check_sockets(self):
        owned = set()
        for descriptor in Path(f"/proc/{self.process.pid}/fd").iterdir():
            try:
                owned.add(os.readlink(descriptor))
            except FileNotFoundError:
                pass
        found = []
        for table in ("tcp", "tcp6"):
            for address, port, inode in listeners(Path(f"/proc/net/{table}").read_text()):
                if f"socket:[{inode}]" in owned:
                    if address not in LOOPBACK:
                        raise CheckFailed(f"Blaze listens on non-loopback address {address}:{port}")
                    found.append((address, port))
        return found

    def stop(self):
        if self.connection:
            self.connection.close()
        if self.process and self.process.poll() is None:
            self.process.terminate()
            try:
                self.process.wait(60)
            except subprocess.TimeoutExpired:
                self.process.kill()
                self.process.wait()

    def memory(self):
        """Current and peak resident bytes of this process since it started."""
        status = Path(f"/proc/{self.process.pid}/status").read_text()
        fields = dict(line.split(":", 1) for line in status.splitlines())
        return {name: int(fields[key].split()[0]) * 1024
                for name, key in (("rss_bytes", "VmRSS"), ("peak_rss_bytes", "VmHWM"))}

    def cpu(self):
        """CPU seconds used on the benchmark CPUs: by everyone, and by this server and client."""
        tick = os.sysconf("SC_CLK_TCK")
        stat = Path(f"/proc/{self.process.pid}/stat").read_text().rpartition(")")[2].split()
        return (busy_ticks(Path("/proc/stat").read_text(), self.args.cpus) / tick,
                (int(stat[11]) + int(stat[12])) / tick + time.process_time())

    def compile_totals(self):
        with urllib.request.urlopen(f"http://127.0.0.1:{self.ports[1]}/metrics", timeout=60) as response:
            return compile_totals(response.read().decode())

    def call(self, method, path, body=None):
        headers = {"Accept": "application/fhir+json"}
        if body is not None:
            headers["Content-Type"] = "application/fhir+json"
        self.connection.request(method, path, body, headers)
        response = self.connection.getresponse()
        return response.status, response.read()

    def json(self, method, path, body=None, accept=(200,)):
        status, content = self.call(method, "/fhir" + path, body)
        if status not in accept:
            raise CheckFailed(f"{method} {path[:80]} returned {status}: {content[:1000]!r}")
        return json.loads(content)


# --- Workflow ---------------------------------------------------------------

def import_data(server, inputs, batch_size):
    """Sequential transactions. Patients first. Timing includes client reading and encoding."""
    result = {"resources": {}, "bundles": 0, "request_bytes": 0}
    request_ns = 0
    begin = time.perf_counter_ns()
    for kind in ("Patient", "Observation"):
        rows = 0
        with (inputs / f"{kind}.ndjson").open(encoding="utf-8") as source:
            for body, count in batches(source, batch_size):
                sent = time.perf_counter_ns()
                status, content = server.call("POST", "/fhir", body)
                request_ns += time.perf_counter_ns() - sent
                if status != 200:
                    raise CheckFailed(f"Import returned {status}: {content[:1000]!r}")
                rows += count
                result["bundles"] += 1
                result["request_bytes"] += len(body)
        result["resources"][kind] = rows
    result["total_ms"] = (time.perf_counter_ns() - begin) / 1e6
    result["request_ms"] = request_ns / 1e6
    for kind, rows in result["resources"].items():
        stored = server.json("GET", f"/{kind}?_summary=count")["total"]
        if stored != rows:
            raise CheckFailed(f"Imported {rows} {kind} lines but Blaze stores {stored}")
    return result


def register(server, cql, expression, name):
    url = f"urn:cqlbase:blaze:{name}"
    server.json("POST", "/Library", json.dumps(library(cql, url + ":library")).encode(), (201,))
    created = server.json("POST", "/Measure",
                          json.dumps(measure(url, url + ":library", expression)).encode(), (201,))
    return created["id"]


def evaluate(server, measure_id, mode):
    """One population operation. A subject list needs a second request to read its members."""
    times = [time.perf_counter_ns()]
    path = f"/Measure/{measure_id}/$evaluate-measure"
    if mode == "population":
        body = None
        status, content = server.call("GET", f"/fhir{path}?periodStart=2000&periodEnd=2030")
    else:
        body = json.dumps({"resourceType": "Parameters", "parameter": [
            {"name": "periodStart", "valueDate": "2000"}, {"name": "periodEnd", "valueDate": "2030"},
            {"name": "reportType", "valueCode": "subject-list"}]}).encode()
        status, content = server.call("POST", "/fhir" + path, body)
    times.append(time.perf_counter_ns())
    if status != 200:
        raise CheckFailed(f"{mode} returned {status}: {content[:1000]!r}")
    count, reference, engine_ms = read_report(json.loads(content), mode)
    times.append(time.perf_counter_ns())
    sample = {"count": count, "evaluate_request_ms": (times[1] - times[0]) / 1e6,
              "server_evaluation_ms": engine_ms, "report_parse_ms": (times[2] - times[1]) / 1e6,
              "request_bytes": len(body or b""), "response_bytes": len(content)}
    ids = None
    if mode == "subject-list":
        if not reference or not reference.startswith("List/"):
            raise CheckFailed(f"No List reference in the subject-list report: {reference}")
        status, listing = server.call("GET", "/fhir/" + reference)
        times.append(time.perf_counter_ns())
        if status != 200:
            raise CheckFailed(f"{reference} returned {status}")
        ids = member_ids(json.loads(listing))
        times.append(time.perf_counter_ns())
        sample |= {"list_request_ms": (times[3] - times[2]) / 1e6,
                   "list_parse_and_map_ms": (times[4] - times[3]) / 1e6,
                   "list_bytes": len(listing)}
    sample["total_ms"] = (times[-1] - times[0]) / 1e6
    return sample, ids


def timed(server, measure_id, mode):
    """Evaluate once. Read Blaze's CQL compile metric before and after, outside the timers."""
    seconds, count = server.compile_totals()
    sample, ids = evaluate(server, measure_id, mode)
    after_seconds, after_count = server.compile_totals()
    if after_count != count + 1:
        raise CheckFailed(f"Expected one CQL compilation per request, saw {after_count - count}")
    sample["server_compile_ms"] = (after_seconds - seconds) * 1000
    # HTTP, report construction and, for subject lists, the transaction that stores the List.
    sample["request_remainder_ms"] = (sample["evaluate_request_ms"] - sample["server_compile_ms"]
                                      - sample["server_evaluation_ms"])
    return sample, ids


def check(sample, ids, expected):
    if sample["count"] != len(expected):
        raise CheckFailed(f"Expected count {len(expected)}, got {sample['count']}")
    if ids is not None:
        if sample["count"] != len(ids):
            raise CheckFailed(f"Report count {sample['count']} but {len(ids)} List entries")
        compare(ids, expected)


def check_partition(server, cql, name, expected, patients):
    """Untimed. A list holds only true members, so locate false and null explicitly."""
    expressions = {"ResultIsTrue": f"{DEFINITION} is true", "ResultIsFalse": f"{DEFINITION} is false",
                   "ResultIsNull": f"{DEFINITION} is null"}
    probe = cql + "".join(f"\ndefine {key}:\n  {value}\n" for key, value in expressions.items())
    result = {}
    for key in expressions:
        measure_id = register(server, probe, key, f"{name}:{key}")
        sample, ids = evaluate(server, measure_id, "subject-list")
        wanted = {"ResultIsTrue": set(expected), "ResultIsFalse": patients - set(expected),
                  "ResultIsNull": set()}[key]
        try:
            check(sample, ids, wanted)
        except CheckFailed as error:
            raise CheckFailed(f"{name} {key}: {error}") from error
        result[key] = len(ids)
    return result


def summary(samples):
    keys = [key for key in samples[0] if key.endswith("_ms")]
    return {key: {"median": statistics.median(values), "min": min(values), "max": max(values)}
            for key in keys for values in [[sample[key] for sample in samples]]}


def baseline(server, repeats=20):
    """HTTP round trips without CQL on the same connection."""
    values = []
    for _ in range(repeats):
        begin = time.perf_counter_ns()
        status, _ = server.call("GET", "/health")
        values.append((time.perf_counter_ns() - begin) / 1e6)
        if status != 200:
            raise CheckFailed(f"Health check returned {status}")
    return values


def directory_bytes(path):
    return sum(item.stat().st_blocks * 512 for item in path.rglob("*") if item.is_file())


def measure_mode(server, measure_id, mode, expected):
    """A new process per query and mode, so neither mode warms up the other."""
    args = server.args
    try:
        startup = server.start()
        health = baseline(server)
        before = server.memory()
        (all_cpu, own_cpu), wall = server.cpu(), time.perf_counter()
        outcomes = [timed(server, measure_id, mode) for _ in range(1 + args.warmups + args.samples)]
        wall = time.perf_counter() - wall
        all_cpu, own_cpu = (end - begin for begin, end in zip((all_cpu, own_cpu), server.cpu()))
        after = server.memory()
        server.check_sockets()
    finally:
        server.stop()
    for sample, ids in outcomes:
        check(sample, ids, expected)
    samples = [sample for sample, _ in outcomes]
    measured = samples[1 + args.warmups:]
    return {"startup_ms": startup, "health_ms": health, "memory_before": before, "memory_after": after,
            "wall_s": wall, "own_cpu_s": own_cpu,
            # Work by other processes on the same CPUs.
            "other_cpu_share": max(0.0, all_cpu - own_cpu) / (wall * len(args.cpus)),
            "loadavg": os.getloadavg(), "first": samples[0], "warmups": samples[1:1 + args.warmups],
            "samples": measured, "summary": summary(measured)}, outcomes[-1][1]


def run(args, work):
    inputs = args.snapshot / "input" if args.snapshot else ROOT / "tests/data"
    selected = [case for case in cases(args.snapshot) if not args.only or case[0] in args.only]
    if not selected:
        raise CheckFailed("No query selected")
    source = args.cql.read_text()
    if source.count(CODE) != 1:
        raise CheckFailed(f"{args.cql} must contain {CODE} exactly once")
    patients = set()
    with (inputs / "Patient.ndjson").open(encoding="utf-8") as lines:
        patients.update(json.loads(line)["id"] for line in lines if line.strip())

    report = {"blaze": "1.14.0", "input": str(inputs), "cql_sha256": hashlib.sha256(source.encode()).hexdigest(),
              "heap": args.heap, "cpus": sorted(args.cpus), "batch_size": args.batch, "warmups": args.warmups,
              "kernel": platform.release(), "python": platform.python_version(), "queries": []}
    server = Server(args, work)
    measures = {}
    try:
        first_start = server.start()
        report["command"] = server.command
        report["environment"] = server.environment
        report["sockets"] = server.check_sockets()
        report["empty_server"] = {"startup_ms": first_start, "health_ms": baseline(server), **server.memory()}
        report["import"] = import_data(server, inputs, args.batch) | server.memory()
        for label, code, expected in selected:
            cql = source.replace(CODE, code)
            measures[label] = register(server, cql, DEFINITION, label)
            partition = check_partition(server, cql, label, expected, patients)
            print(f"{label} {code}: {partition}", file=sys.stderr)
            report["queries"].append({"label": label, "code": code, "partition": partition, "modes": {}})
        server.stop()
        report["import"]["database_allocated_bytes_after_checks"] = directory_bytes(work / "db")

        for query, (label, code, expected) in zip(report["queries"], selected):
            for mode in MODES:
                contended = []
                while True:
                    server = Server(args, work)
                    result, ids = measure_mode(server, measures[label], mode, expected)
                    timing = result["summary"]["total_ms"]
                    print(f"{label} {mode}: count {result['first']['count']}, "
                          f"first {result['first']['total_ms']:.1f} ms, median {timing['median']:.2f} ms, "
                          f"other CPU {result['other_cpu_share']:.1%}", file=sys.stderr)
                    clean = result["other_cpu_share"] <= args.max_other_cpu
                    if clean or len(contended) + 1 == args.attempts:
                        break
                    contended.append(result)
                query["modes"][mode] = result | {"contended": not clean, "rejected_attempts": contended}
                if ids is not None:
                    query["raw_ids"] = ids
    finally:
        server.stop()
        if (work / "server.log").exists():
            shutil.copyfile(work / "server.log", args.out / "server.log")
    return report


def positive(value):
    number = int(value)
    if number < 1:
        raise argparse.ArgumentTypeError("must be at least 1")
    return number


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("blaze", type=Path, help="directory created by fetch.sh")
    parser.add_argument("out", type=Path, help="new directory for report.json and server.log")
    parser.add_argument("--snapshot", type=Path, help="bench/synthea/snapshot.py output; default is the five-patient fixture")
    parser.add_argument("--only", action="append", help="query label, for example original or rare; repeatable")
    parser.add_argument("--cql", type=Path, default=ROOT / "examples/Cohort.cql")
    parser.add_argument("--cpus", type=lambda text: {int(cpu) for cpu in text.split(",")}, default={0, 1},
                        help="comma-separated, for both the server and this client; default 0,1")
    parser.add_argument("--heap", default="1g")
    parser.add_argument("--port", type=int, default=18080, help="FHIR port; metrics use the next one")
    parser.add_argument("--batch", type=positive, default=1000)
    parser.add_argument("--warmups", type=int, default=2)
    parser.add_argument("--samples", type=positive, default=7)
    parser.add_argument("--max-other-cpu", type=float, default=0.05,
                        help="repeat a mode if other processes used more than this share of the CPUs")
    parser.add_argument("--attempts", type=positive, default=5)
    args = parser.parse_args()
    for number in (signal.SIGTERM, signal.SIGHUP):
        signal.signal(number, lambda received, _: sys.exit(128 + received))
    os.sched_setaffinity(0, args.cpus)  # inherited by the server
    args.out.mkdir(parents=True)
    try:
        # The database lives beside the results and is removed at the end.
        with tempfile.TemporaryDirectory(prefix="blaze-", dir=args.out) as work:
            report = run(args, Path(work).resolve())
    except CheckFailed as error:
        raise SystemExit(f"FAILED: {error}")
    (args.out / "report.json").write_text(json.dumps(report, indent=1, allow_nan=False) + "\n")
    contended = [f"{query['label']} {mode}" for query in report["queries"]
                 for mode, result in query["modes"].items() if result["contended"]]
    if contended:
        print(f"WARNING: answers are correct, but timings stayed contended: {', '.join(contended)}", file=sys.stderr)
    print(f"All checks passed. Raw samples: {args.out / 'report.json'}")


if __name__ == "__main__":
    main()
