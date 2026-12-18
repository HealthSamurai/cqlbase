"""Split the pinned CMS130 sources into clinical input and expected reports, and reconcile both copies."""
import argparse
import hashlib
import json
import sys
from collections import Counter, defaultdict
from pathlib import Path

HERE = Path(__file__).resolve().parent
CASES = "cqframework/input/tests/measure/CMS130FHIRColorectalCancerScrn"
VALUESETS = "cqframework/input/vocabulary/valueset/external"
GROUPS = ["initial-population", "denominator", "denominator-exclusion", "numerator"]
REFERENCE_PATIENT = "007ec5f1-08cf-474a-a472-f6a92cca4b79"
# Anything else in the clinical input is an error. MeasureReport holds the expected answer.
CLINICAL_TYPES = {"Patient", "Encounter", "Condition", "Observation", "Procedure", "MedicationRequest",
                  "DeviceRequest", "ServiceRequest", "Coverage", "Practitioner"}


def key(resource):
    return resource["resourceType"] + "/" + resource["id"]


def index(resources):
    result = {}
    for resource in resources:
        if resource["resourceType"] not in CLINICAL_TYPES:
            raise ValueError(f"{key(resource)} is not clinical input")
        if key(resource) in result:
            raise ValueError(f"Duplicate {key(resource)}")
        result[key(resource)] = resource
    return result


def references(value, path=""):
    if isinstance(value, dict):
        for name, child in value.items():
            if name == "reference" and isinstance(child, str):
                yield path, child
            else:
                yield from references(child, f"{path}.{name}" if path else name)
    elif isinstance(value, list):
        for child in value:
            yield from references(child, path)


def differences(left, right, path=""):
    """Yield (path, left, right) for each value that differs. None marks an absent property."""
    if isinstance(left, dict) and isinstance(right, dict):
        for name in sorted(left.keys() | right.keys()):
            yield from differences(left.get(name), right.get(name), f"{path}.{name}" if path else name)
    elif isinstance(left, list) and isinstance(right, list) and len(left) == len(right):
        for number, (one, other) in enumerate(zip(left, right)):
            yield from differences(one, other, f"{path}[{number}]")
    elif type(left) is not type(right) or left != right:
        yield path, left, right


def read_cases(root):
    """Return the clinical resources and one expected record per patient directory."""
    clinical, expected = [], {}
    titles = {case["patientId"]: f'{case["series"]} {case["title"]}'
              for case in json.loads((root / ".madie").read_text())}
    for directory in sorted(path for path in root.iterdir() if path.is_dir()):
        patient = directory.name
        resources = [json.loads(path.read_text()) for path in sorted(directory.glob("*.json"))]
        reports = [r for r in resources if r["resourceType"] == "MeasureReport"]
        resources = [r for r in resources if r["resourceType"] != "MeasureReport"]
        if [r["id"] for r in resources if r["resourceType"] == "Patient"] != [patient] or len(reports) != 1:
            raise ValueError(f"{patient}: expected one matching Patient and one MeasureReport")
        for resource in resources:
            owners = {ref for path, ref in references(resource) if ref.startswith("Patient/")}
            if resource["resourceType"] != "Patient" and owners != {"Patient/" + patient}:
                raise ValueError(f"{key(resource)} in {patient} refers to {owners}")
        report = reports[0]
        subject = [p["valueString"] for c in report["contained"] for p in c["parameter"] if p["name"] == "subject"]
        if subject != [patient] or len(report["group"]) != 1:
            raise ValueError(f"{patient}: report subject or group does not match")
        populations = {p["code"]["coding"][0]["code"]: p["count"] for p in report["group"][0]["population"]}
        if sorted(populations) != sorted(GROUPS):
            raise ValueError(f"{patient}: unexpected populations {sorted(populations)}")
        present = {key(r) for r in resources}
        expected[patient] = dict(
            case=titles[patient], report=report["id"], measure=report["measure"], period=report["period"],
            groups={name: populations[name] for name in GROUPS},
            # Resources that the report cites but the case does not contain.
            missingEvaluated=sorted({r["reference"] for r in report.get("evaluatedResource", [])} - present))
        clinical += resources
    return index(clinical), expected, sorted(titles.keys() - expected.keys())


def expansion(valueset):
    return {(c["system"], c["code"]) for c in valueset["expansion"]["contains"]}


def compare_valuesets(source):
    ours = {}
    for path in (source / VALUESETS).glob("*.json"):
        valueset = json.loads(path.read_text())
        ours[valueset["url"]] = valueset
    bundle = json.loads((source / "aidbox/data/cms130-valuesets.json").read_text())
    theirs = {e["resource"]["url"]: e["resource"] for e in bundle["entry"]}
    return dict(
        cqframework=len(ours), aidbox=len(theirs),
        onlyCqframework=sorted(ours.keys() - theirs.keys()), onlyAidbox=sorted(theirs.keys() - ours.keys()),
        differentVersion=sorted(u for u in ours.keys() & theirs.keys() if ours[u]["version"] != theirs[u]["version"]),
        differentExpansion=sorted(u for u in ours.keys() & theirs.keys() if expansion(ours[u]) != expansion(theirs[u])),
        incompleteExpansion=sorted(u for u, v in ours.items()
                                   if v["expansion"].get("total", len(expansion(v))) != len(v["expansion"]["contains"])),
        versions={u.rsplit("/", 1)[1]: dict(version=v["version"], codes=len(expansion(v))) for u, v in sorted(ours.items())})


def write_input(resources, dest):
    """Write one NDJSON file per type in ID order and return its row count, size and checksum."""
    dest.mkdir(parents=True, exist_ok=True)
    for stale in dest.glob("*.ndjson"):
        stale.unlink()
    by_type = defaultdict(list)
    for resource in resources.values():
        by_type[resource["resourceType"]].append(resource)
    files = {}
    for kind, rows in sorted(by_type.items()):
        rows.sort(key=lambda r: r["id"])
        data = "".join(json.dumps(r, ensure_ascii=False, separators=(",", ":")) + "\n" for r in rows).encode()
        (dest / f"{kind}.ndjson").write_bytes(data)
        files[f"{kind}.ndjson"] = dict(rows=len(rows), bytes=len(data), sha256=hashlib.sha256(data).hexdigest())
    return files


def summarize(cqf, aidbox, expected, unused):
    changed = defaultdict(list)
    for name in sorted(cqf.keys() & aidbox.keys()):
        for path, left, right in differences(cqf[name], aidbox[name]):
            kind = "added" if left is None else "removed" if right is None else "changed"
            changed[f'{name.split("/")[0]}.{path} {kind} in Aidbox'].append(name)
    dangling = {}
    for label, resources in (("cqframework", cqf), ("aidbox", aidbox)):
        dangling[label] = dict(Counter(f'{r["resourceType"]}.{path} -> {ref}' for r in resources.values()
                                       for path, ref in references(r) if ref not in resources))
    patients = {name.split("/")[1] for name in cqf if name.startswith("Patient/")}
    return dict(
        patients=len(patients),
        samePatientIds=patients == {n.split("/")[1] for n in aidbox if n.startswith("Patient/")},
        idMapping="identity",
        onlyCqframework=sorted(cqf.keys() - aidbox.keys()), onlyAidbox=sorted(aidbox.keys() - cqf.keys()),
        identicalResources=sum(cqf[n] == aidbox[n] for n in cqf.keys() & aidbox.keys()),
        differences=dict(changed), danglingReferences=dangling,
        casesWithoutFiles=unused,
        reportsCitingMissingResources={p: e["missingEvaluated"] for p, e in expected.items() if e["missingEvaluated"]},
        periods=dict(Counter(f'{e["period"]["start"]}/{e["period"]["end"]}' for e in expected.values())),
        expectedTotals={g: sum(e["groups"][g] for e in expected.values()) for g in GROUPS},
        expectedPatterns=dict(sorted(Counter("".join(str(e["groups"][g]) for g in GROUPS)
                                             for e in expected.values()).items())),
        referencePatient=dict(id=REFERENCE_PATIENT, **expected[REFERENCE_PATIENT]))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--work", type=Path, default=HERE / "work")
    parser.add_argument("--update", action="store_true", help="rewrite manifest.json instead of checking it")
    args = parser.parse_args()
    source = args.work / "source"
    cqf, expected, unused = read_cases(source / CASES)
    bundle = json.loads((source / "aidbox/data/cms130-clinical-data.json").read_text())
    aidbox = index(entry["resource"] for entry in bundle["entry"])
    # Inputs and answers use separate directories. Give an engine only one of the input directories.
    files = {"cqframework": write_input(cqf, args.work / "input/cqframework"),
             "aidbox": write_input(aidbox, args.work / "input/aidbox")}
    answers = (json.dumps(expected, indent=2, sort_keys=True) + "\n").encode()
    (args.work / "expected").mkdir(exist_ok=True)
    (args.work / "expected/reports.json").write_bytes(answers)
    manifest = dict(files=files, expectedSha256=hashlib.sha256(answers).hexdigest(),
                    reconciliation=summarize(cqf, aidbox, expected, unused), valuesets=compare_valuesets(source))
    text = json.dumps(manifest, indent=2) + "\n"
    recorded = HERE / "manifest.json"
    if args.update:
        recorded.write_text(text)
    elif recorded.read_text() != text:
        (args.work / "manifest.json").write_text(text)
        sys.exit(f"Result differs from manifest.json. Compare it with {args.work}/manifest.json")
    print(f"{len(expected)} cases prepared, manifest matches")


if __name__ == "__main__":
    main()
