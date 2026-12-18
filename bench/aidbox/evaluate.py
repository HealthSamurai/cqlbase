"""Check individual CMS130 MeasureReports on the isolated loopback example."""
from datetime import datetime
import argparse
import hashlib
import json
from pathlib import Path
import sys
from urllib.parse import urlencode

from seed import call

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "bench/cms130"))
from compare import DEFINITIONS, raw_groups, reported_groups

MEASURE = "https://madie.cms.gov/Measure/CMS130FHIRColorectalCancerScrn"
PERIOD = {"periodStart": "2026-01-01", "periodEnd": "2026-12-31"}
OUT = ROOT / "results/aidbox-live"


def groups(report, patient):
    if (report.get("resourceType") != "MeasureReport" or report["type"] != "individual"
            or report["status"] != "complete" or report["measure"] != MEASURE
            or report["subject"]["reference"] != f"Patient/{patient}" or len(report["group"]) != 1):
        raise ValueError(f"{patient}: unexpected MeasureReport")
    for key in ["start", "end"]:
        instant = datetime.fromisoformat(report["period"][key])
        if instant.date().isoformat() != PERIOD["period" + key.title()] or instant.utcoffset().total_seconds() != 0:
            raise ValueError(f"{patient}: wrong report period")
    found = {}
    for entry in report["group"][0]["population"]:
        name = entry["code"]["coding"][0]["code"]
        value = entry["count"]
        if name in found or type(value) is not int or value not in (0, 1):
            raise ValueError(f"{patient}: invalid {name} membership")
        found[name] = value
    if found.keys() != DEFINITIONS.keys():
        raise ValueError(f"{patient}: unexpected population codes")
    return found


def collect():
    data = ROOT / "bench/cms130/work/source/aidbox/data/cms130-clinical-data.json"
    if hashlib.sha256(data.read_bytes()).hexdigest() != "c938542639bb61f7dec62bdcae1a3b4235d0325d292b39e6a72f76dabaa481d6":
        raise ValueError("Unexpected clinical bundle")
    patients = sorted(entry["resource"]["id"] for entry in json.loads(data.read_text())["entry"]
                      if entry["resource"]["resourceType"] == "Patient")
    if len(set(patients)) != 64 or len(patients) != 64:
        raise ValueError("Expected 64 distinct patients")
    OUT.mkdir(parents=True, exist_ok=True)
    records = {}
    for i, patient in enumerate(patients, start=1):
        query = urlencode(dict(measure="cms130", subject="Patient/" + patient, reportType="subject", **PERIOD))
        report = call("Measure/$evaluate-measure?" + query, operation=True)
        records[patient] = groups(report, patient)
        (OUT / f"{patient}.json").write_text(json.dumps(report, indent=2) + "\n")
        if i % 8 == 0:
            print(f"{i} reports", flush=True)
    (OUT / "membership.json").write_text(json.dumps(records, indent=2) + "\n")
    return records


def compare(records, path):
    oracle = json.loads(path.read_text())["values"]
    expected = json.loads((ROOT / "bench/cms130/work/expected/reports.json").read_text())
    if not records.keys() == oracle.keys() == expected.keys():
        raise ValueError("Patient IDs differ")
    differences = []
    for patient, observed in records.items():
        native = reported_groups(raw_groups(oracle[patient]))
        for group, actual in observed.items():
            want = expected[patient]["groups"][group]
            if actual != want or actual != native[group]:
                differences.append(dict(patient=patient, group=group, aidbox=actual,
                                        cqlbase=native[group], expected=want))
    (OUT / "differences.json").write_text(json.dumps(differences, indent=2) + "\n")
    print({key: sum(row[key] for row in records.values()) for key in DEFINITIONS})
    if differences:
        raise SystemExit(f"{len(differences)} differences, see {OUT / 'differences.json'}")
    print(f"{len(records)*4} patient-group values match CQLbase and expected reports")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("native", type=Path, help="SBCL results for the Aidbox input")
    parser.add_argument("--offline", action="store_true", help="recheck previously saved individual reports")
    args = parser.parse_args()
    if args.offline:
        ids = json.loads((OUT / "membership.json").read_text())
        rows = {patient: groups(json.loads((OUT / f"{patient}.json").read_text()), patient)
                for patient in ids}
    else:
        rows = collect()
    compare(rows, args.native)
