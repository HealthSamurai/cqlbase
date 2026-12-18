"""Seed synthetic data into the isolated Aidbox R4 example on this computer."""
import argparse
import hashlib
import json
import os
from pathlib import Path
from urllib.request import build_opener, HTTPRedirectHandler, ProxyHandler, Request

BASE = "http://127.0.0.1:18888/fhir"
DATA = Path(__file__).resolve().parents[2] / "tests" / "data"


class NoRedirect(HTTPRedirectHandler):
    def redirect_request(self, *args, **kwargs):
        return None


client = build_opener(ProxyHandler({}), NoRedirect())


def call(path, body=None, *, operation=False, create_only=False, method=None):
    url = BASE.removesuffix("/fhir") if operation else BASE
    req = Request(f"{url}/{path}" if path else url, method=method or ("GET" if body is None else "PUT"),
                  headers={"Authorization": os.environ["CQLBASE_FHIR_AUTHORIZATION"],
                           "Content-Type": "application/fhir+json", "Accept": "application/fhir+json"},
                  data=None if body is None else json.dumps(body).encode())
    if create_only:
        req.add_header("If-None-Match", "*")
    with client.open(req, timeout=120) as reply:
        return json.load(reply)


def seed_cases():
    data = DATA.parents[1] / "bench/cms130/work/source/aidbox/data/cms130-clinical-data.json"
    if hashlib.sha256(data.read_bytes()).hexdigest() != "c938542639bb61f7dec62bdcae1a3b4235d0325d292b39e6a72f76dabaa481d6":
        raise ValueError("Unexpected clinical bundle")
    bundle = json.loads(data.read_text())
    for kind in {item["resource"]["resourceType"] for item in bundle["entry"]}:
        page = call(f"{kind}?_count=50&_total=accurate")
        allowed = set()
        if kind in {"Patient", "Observation"}:
            allowed = {json.loads(line)["id"] for line in (DATA / f"{kind}.ndjson").read_text().splitlines()}
        present = {item["resource"]["id"] for item in page.get("entry", [])}
        if page.get("total") != len(allowed) or present != allowed:
            raise ValueError(f"Expected only the five-patient fixture before loading {kind}")
        if present & {item["resource"]["id"] for item in bundle["entry"]}:
            raise ValueError("Refusing to overwrite an existing resource")
    result = call("", bundle, method="POST")
    if (result.get("type") != "transaction-response" or len(result["entry"]) != 201
            or any(str(entry["response"]["status"]).split()[0] != "201" for entry in result["entry"])):
        raise ValueError("Expected 201 resources created")
    print("201 resources created, 64 additional patients")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--cms130", action="store_true", help="add CMS130 after the five-patient test")
    args = parser.parse_args()
    info = call("metadata")
    if info.get("fhirVersion") != "4.0.1":
        raise RuntimeError("Expected Aidbox FHIR R4")
    print(info["software"]["version"])
    if args.cms130:
        return seed_cases()
    kinds = ("Patient", "Observation")
    for kind in kinds:
        if call(f"{kind}?_count=1&_total=accurate").get("total") != 0:
            raise RuntimeError(f"Refusing to seed a nonempty or unknown {kind} search")
    for kind in kinds:
        ids = []
        for line in (DATA / f"{kind}.ndjson").read_text().splitlines():
            resource = json.loads(line)
            path = kind + "/" + resource["id"]
            stored = call(path, resource)
            if stored.get("id") != resource["id"] or stored.get("resourceType") != kind:
                raise RuntimeError(f"Unexpected ID mapping at {path}")
            ids.append(stored["id"])
        print(kind, ids)


if __name__ == "__main__":
    main()
