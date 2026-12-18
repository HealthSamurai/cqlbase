"""Build a restricted, input-only QI-Core research bundle for the SBCL runner."""
import argparse
import hashlib
import json
from pathlib import Path

parser = argparse.ArgumentParser()
parser.add_argument("work", type=Path)
parser.add_argument("output", type=Path)
parser.add_argument("--source", choices=["cqframework", "aidbox", "variants"], default="cqframework")
args = parser.parse_args()
work = args.work
# The helper adapters have only been verified for these three clinical inputs.
# sha256sum *.ndjson | sha256sum, with LC_ALL=C in each prepared input directory.
digests = {
    "cqframework": "b3a63cc7e44f917fdde1254b9626882ba4dc701a6d11e2634cea14769fc30a59",
    "aidbox": "86b73023964d505a6a1bd1e42cd7b5240560fd3428d54869b20808e7ab8e73e4",
    "variants": "e53dfc7d9e854ca663ac08cb535e21ab146e83e6a8cae3f3237dd94daddbe890",
}
inputs = sorted((work / "input" / args.source).glob("*.ndjson"))
manifest = "".join(f"{hashlib.sha256(p.read_bytes()).hexdigest()}  {p.name}\n" for p in inputs)
if hashlib.sha256(manifest.encode()).hexdigest() != digests[args.source]:
    raise ValueError(f"Unverified {args.source} clinical input. Rerun bench/cms130/check.sh.")

patients = {}
for path in inputs:
    for line in path.read_text().splitlines():
        res = json.loads(line)
        kind = res["resourceType"]
        if kind in {"MeasureReport", "Bundle"}:
            raise ValueError(f"{kind} must not enter clinical inputs")
        if kind == "Practitioner":
            continue
        if kind == "Patient":
            pid = res["id"]
        else:
            reference = (res.get("subject") or res.get("beneficiary") or res.get("patient"))["reference"]
            if not reference.startswith("Patient/"):
                raise ValueError(reference)
            pid = reference[8:]
        patients.setdefault(pid, []).append(res)
if not patients or any(sum(r["resourceType"] == "Patient" for r in group) != 1
                       for group in patients.values()):
    raise ValueError("Expected one Patient per group")

def compact(obj):
    if isinstance(obj, list):
        return [compact(x) for x in obj]
    if isinstance(obj, dict):
        return {k:compact(v) for k,v in obj.items() if k not in
                ("localId", "annotation", "signature", "resultTypeName", "resultTypeSpecifier")}
    return obj

libraries = {}
for file in sorted((work / "elm").glob("*.json")):
    lib = json.loads(file.read_text())["library"]
    if any(a.get("errorSeverity") == "error" for a in lib.get("annotation", [])):
        raise ValueError(f"Translation error in {file}")
    libraries[lib["identifier"]["id"]] = compact(lib)
main = libraries["CMS130FHIRColorectalCancerScrn"]
inventory = json.loads((Path(__file__).resolve().parents[1] / "cms130/inventory.json").read_text())
if {key: lib["identifier"]["version"] for key, lib in libraries.items()} != inventory["libraries"]:
    raise ValueError("Unexpected library versions")
# This CLI omits using.version for QI-Core in the emitted JSON.
source = work / "source/cqframework/input/cql/CMS130FHIRColorectalCancerScrn.cql"
if ("using QICore version '6.0.0'" not in source.read_text()
        or not any(d["localIdentifier"] == "QICore" and d.get("version", "6.0.0") == "6.0.0"
                   for d in main["usings"]["def"])):
    raise ValueError("Expected QI-Core 6.0.0")
for lib in libraries.values():
    for inc in lib.get("includes", {}).get("def", []):
        if libraries[inc["path"]]["identifier"]["version"] != inc["version"]:
            raise ValueError(f"Incompatible include {inc['path']}")
sets = {}
for file in sorted((work / "source/cqframework/input/vocabulary/valueset/external").glob("*.json")):
    vs = json.loads(file.read_text())
    if vs["url"] in sets:
        raise ValueError(f"Multiple versions of {vs['url']}")
    sets[vs["url"]] = [[c["system"], c["code"]] for c in vs["expansion"]["contains"]]
if len(sets) != 31:
    raise ValueError("Expected all 31 pinned terminology expansions")
args.output.write_text(json.dumps(dict(libraries=libraries, patients=patients, terminology=sets),
                                  separators=(",", ":"), ensure_ascii=False))
