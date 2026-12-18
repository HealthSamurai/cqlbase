"""Seed disposable Docker services, then time identical reverse-chain Patient searches."""
import argparse
import base64
import hashlib
import http.client
import json
import os
from pathlib import Path
import sys
import time
from urllib.parse import urlencode

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent / "blaze"))
from run import batches
sys.path.insert(0, str(HERE.parent))
from verify_samples import check_ids

PORTS = {"aidbox": 18888, "blaze": 18080, "cqlbase": 18791}
MANIFEST = json.loads((HERE.parent / "synthea/1000.json").read_text())
CASES = ("original", "rare", "frequent", "absent")


class Fhir:
    def __init__(self, engine):
        self.conn = http.client.HTTPConnection("127.0.0.1", PORTS[engine], timeout=180)
        self.headers = {"Accept": "application/fhir+json", "Content-Type": "application/fhir+json"}
        if engine == "aidbox":
            token = base64.b64encode(("bench:" + os.environ["BENCH_PASSWORD"]).encode()).decode()
            self.headers["Authorization"] = "Basic " + token

    def request(self, path, body=None):
        self.conn.request("GET" if body is None else "POST", "/fhir" + path, body, self.headers)
        response = self.conn.getresponse()
        data = response.read()
        if response.status != 200:
            raise RuntimeError(f"HTTP {response.status}: {data[:400]!r}")
        return json.loads(data)


def seed(engine, directory):
    if engine not in ("aidbox", "blaze"):
        raise ValueError("Import CQLbase with the CLI")
    server = Fhir(engine)
    if engine == "aidbox":
        server.headers["aidbox-validation-skip"] = "reference"  # No Encounters in this snapshot.
    meta = server.request("/metadata")
    print(engine, meta["software"]["version"], flush=True)
    if meta["fhirVersion"] != "4.0.1":
        raise RuntimeError("Expected R4")
    for kind in ("Patient", "Observation"):
        if server.request(f"/{kind}?_summary=count").get("total") != 0:
            raise RuntimeError(f"Refusing to seed a nonempty or unknown {kind} search")
        with (directory / f"{kind}.ndjson").open("rb") as src:
            if hashlib.file_digest(src, "sha256").hexdigest() != MANIFEST["files"][f"{kind}.ndjson"]["sha256"]:
                raise ValueError(f"Wrong {kind} input")
    for kind in ("Patient", "Observation"):
        with (directory / f"{kind}.ndjson").open() as source:
            rows = 0
            for body, count in batches(source, 1000):
                result = server.request("", body)
                if (result["type"] != "transaction-response" or len(result["entry"]) != count
                        or any(str(e["response"]["status"]).split()[0] != "201" for e in result["entry"])):
                    raise ValueError("Expected all entries created")
                rows += count
                if rows % 25000 == 0:
                    print(engine, kind, rows, flush=True)
            print(engine, kind, rows, flush=True)
            if server.request(f"/{kind}?_summary=count")["total"] != rows:
                raise RuntimeError(f"{kind} count mismatch")


def search_path(code):
    return "/Patient?" + urlencode({"_has:Observation:subject:code": "http://loinc.org|" + code,
                                    "_elements": "id", "_count": "1000"})


def measure(out, revision):
    clients = {key: Fhir(key) for key in PORTS}
    versions = {"cqlbase": revision}
    for engine in ("aidbox", "blaze"):
        server = clients[engine]
        versions[engine] = server.request("/metadata")["software"]["version"]
        for kind in ("Patient", "Observation"):
            total = server.request(f"/{kind}?_summary=count")["total"]
            if total != MANIFEST["files"][f"{kind}.ndjson"]["rows"]:
                raise ValueError(f"{engine} has {total} {kind} resources")
    queries = {}
    for case in CASES:
        expected = MANIFEST["queries"][case]
        queries[case] = dict(**expected, path=search_path(expected["code"]),
                             samples_ns={key: [] for key in clients})
    order = list(clients)
    for i in range(9):
        for engine in order:
            server = clients[engine]
            for name, query in queries.items():
                start = time.perf_counter_ns()
                bundle = server.request(query["path"])
                resources = [entry["resource"] for entry in bundle.get("entry", [])]
                ids = [row["id"] for row in resources]
                elapsed = time.perf_counter_ns() - start
                if (bundle["resourceType"] != "Bundle" or bundle["type"] != "searchset"
                        or any(row["resourceType"] != "Patient" for row in resources)
                        or bundle.get("total", len(ids)) != len(ids)
                        or any(link["relation"] == "next" for link in bundle.get("link", []))):
                    raise ValueError(f"{engine} {name} did not return one complete Patient page")
                check_ids(ids, query, f"{engine} {name} pass {i + 1}")
                query["samples_ns"][engine].append(elapsed)
            print(i + 1, engine, "verified", flush=True)
        order = order[1:] + order[:1]
    with out.open("x") as target:
        json.dump(dict(files=MANIFEST["files"], versions=versions, queries=queries), target, indent=2)
        target.write("\n")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(required=True, dest="action")
    load = commands.add_parser("seed")
    load.add_argument("engine", choices=("aidbox", "blaze"))
    load.add_argument("directory", type=Path)
    run = commands.add_parser("measure")
    run.add_argument("out", type=Path)
    run.add_argument("--build", required=True, help="CQLbase revision under test")
    args = parser.parse_args()
    if args.action == "seed":
        seed(args.engine, args.directory)
    else:
        measure(args.out, args.build)
