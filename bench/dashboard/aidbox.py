"""Measure the published cohort predicates over Aidbox's SQL HTTP endpoint."""
import argparse
import hashlib
import json
from pathlib import Path
from http.client import HTTPException
import sys
import threading
import time

from servers import Fhir, HERE
from subject import record, subject

sys.path.insert(0, str(HERE.parent / "resident"))
from filters import CASES


def sql(name, code, patient=None):
    """Match one Observation. The synthetic exports contain resolved Patient references."""
    coding = {"coding": [{"system": "http://loinc.org", "code": code}]}
    text = """SELECT DISTINCT resource #>> '{subject,id}' AS id
              FROM observation
              WHERE resource -> 'code' @> ?::jsonb"""
    args = [json.dumps(coding)]
    if name in CASES:
        _, unit, threshold = CASES[name]
        text += """
              AND (resource #>> '{effective,dateTime}')::timestamptz BETWEEN
                  '2025-01-01T00:00:00.000Z' AND '2025-12-31T23:59:59.999Z'"""
        if unit:
            text += """
              AND resource #>> '{value,Quantity,system}' = 'http://unitsofmeasure.org'
              AND resource #>> '{value,Quantity,code}' = ?
              AND (resource #>> '{value,Quantity,value}')::numeric >= ?"""
            args += [unit, threshold]
    if patient is not None:
        text += " AND resource #>> '{subject,id}' = ?"
        args.append(patient)
    return [text, *args]


def post(client, path, body):
    client.conn.request("POST", path, body, client.headers)
    response = client.conn.getresponse()
    content = response.read()
    if response.status != 200:
        raise RuntimeError(f"HTTP {response.status}: {content[:240]!r}")
    return json.loads(content)


def load(client, root, size, study):
    for kind in ("Patient", "Observation"):
        if client.request(f"/{kind}?_summary=count").get("total") != 0:
            raise ValueError(f"{kind} already loaded")
        name = f"{kind}.ndjson"
        with (root / name).open("rb") as f:
            if hashlib.file_digest(f, "sha256").hexdigest() != study["files"][name]["sha256"]:
                raise ValueError(f"Different {name}")
        path = f"file:///bench/{size}-{name}.gz"
        result = post(client, f"/fhir/{kind}/$load", json.dumps({"source": path}))
        print(kind, str(result)[:170], flush=True)
        if client.request(f"/{kind}?_summary=count").get("total") != study["files"][name]["rows"]:
            raise ValueError(f"Incomplete load of {name}")


def process_pss(pid):
    with Path(f"/proc/{pid}/smaps_rollup").open() as rollup:
        for line in rollup:
            if line.startswith("Pss:"):
                return int(line.split()[1])
    raise ValueError(f"No PSS for {pid}")


def track_peak(java, postgres, done, readings):
    # The postmaster owns the backend processes. Count shared buffers proportionally.
    children = Path(f"/proc/{postgres}/task/{postgres}/children")
    while True:
        try:
            pids = [java, postgres, *children.read_text().split()]
            readings.append(sum(process_pss(pid) for pid in pids))
        except (FileNotFoundError, ProcessLookupError):
            pass  # A backend exited during this sample.
        if done.wait(0.1):
            break


def measure(client, study, version, out, pids, point):
    for kind in ("Patient", "Observation"):
        if client.request(f"/{kind}?_summary=count")["total"] != study["files"][f"{kind}.ndjson"]["rows"]:
            raise ValueError(f"Unexpected count of {kind}")
    patient, answers = subject(point, study) if point else (None, None)
    requests = {k: json.dumps(sql(k, q["code"], patient)).encode() for k, q in study["queries"].items()}
    queries = {}
    report = dict(version=version, files=study["files"], queries=queries)
    done, memory = threading.Event(), []
    thread = threading.Thread(target=track_peak, args=(*pids, done, memory))
    thread.start()
    try:
        for _ in study["rounds"][:3]:
            for name, query in study["queries"].items():
                if "outcome" in queries.get(name, {}):
                    continue
                try:
                    start = time.perf_counter_ns()
                    ids = [r["id"] for r in post(client, "/$sql", requests[name])]
                    elapsed = time.perf_counter_ns() - start
                    record(queries, name, query, elapsed, ids, patient, answers)
                except (HTTPException, OSError, RuntimeError, ValueError) as error:
                    print(name, type(error).__name__, str(error)[:200], flush=True)
                    client.conn.close()
                    queries[name] = {"outcome": "mismatch" if isinstance(error, ValueError) else "error"}
    finally:
        done.set()
        thread.join()
    if not memory:
        raise RuntimeError("No memory samples")
    report.update(peak_pss_kib=max(memory), memory_samples=len(memory))
    out.write_text(json.dumps(report, indent=2) + "\n")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("size", type=int)
    parser.add_argument("--pids", nargs=2, type=int, metavar=("JAVA", "POSTGRES"))
    parser.add_argument("--point", type=Path)
    action = parser.add_mutually_exclusive_group(required=True)
    action.add_argument("--load", type=Path)
    action.add_argument("--measure", type=Path)
    args = parser.parse_args()
    study = json.loads((HERE / f"results/{args.size}.json").read_text())
    client = Fhir("aidbox")
    client.conn.timeout = 3600
    client.headers["Content-Type"] = "application/json"
    meta = client.request("/metadata")
    if meta["fhirVersion"] != "4.0.1":
        raise RuntimeError("Expected FHIR R4")
    if args.load:
        load(client, args.load, args.size, study)
    else:
        if not args.pids:
            parser.error("--measure needs --pids JAVA POSTGRES")
        measure(client, study, meta["software"]["version"], args.measure, args.pids, args.point)
