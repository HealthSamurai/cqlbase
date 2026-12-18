"""Check population results, individual evaluations and independent CMS130 oracles."""
import argparse
import csv
import json
from pathlib import Path
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[2]
CMS = ROOT / "bench/cms130"
WORK = CMS / "work"
OUT = ROOT / "build/qi"
sys.path.insert(0, str(CMS))
from compare import DEFINITIONS, raw_groups, reported_groups


def read(path):
    return json.loads(path.read_text())["values"]


def run(*cmd):
    return subprocess.check_output(cmd, cwd=ROOT, text=True)


def check(source, size, references, sql_path, individual):
    bundle = OUT / f"{source}.bundle.json"
    result = OUT / f"{source}.json"
    expected = "variants" if source == "variants" else "reports"
    run(sys.executable, "bench/qi/pack.py", WORK, bundle, "--source", source)
    command = ["sbcl", "--script", "bench/qi/run.lisp", bundle]
    result.write_text(run(*command))
    rows = read(result)
    if len(rows) != size:
        raise ValueError(f"{source}: expected {size} patients, found {len(rows)}")
    oracles = {name: read(WORK / "results" / f"{name}.json") for name in references}
    if sql_path:
        oracles["sql"] = read(sql_path)
    for name, oracle in oracles.items():
        if rows.keys() != oracle.keys():
            raise ValueError(f"{source} vs {name}: different IDs {rows.keys() ^ oracle.keys()}")
    failures = []
    totals = dict.fromkeys(DEFINITIONS, 0)
    for patient, row in rows.items():
        raw = raw_groups(row)
        actual = reported_groups(raw)
        if individual:
            one = json.loads(run(*command, patient))["values"]
            if one.keys() != {patient}:
                raise ValueError(f"Wrong individual result for {patient}")
            oracles["individual"] = one
        for group, value in raw.items():
            if value is not None and type(value) is not bool:
                failures.append((patient, group, "unsupported", value, "Boolean or null"))
            if actual[group] != "unsupported":
                totals[group] += actual[group]
            for name, oracle in oracles.items():
                reference = raw_groups(oracle[patient])
                # SQL returns membership flags. The CQL engines also expose raw, nullable values.
                if name == "sql":
                    other = int(reference[group]) if type(reference[group]) is bool else "unsupported"
                    if other != actual[group]:
                        failures.append((patient, group, name, actual[group], other))
                elif value is not reference[group]:
                    failures.append((patient, group, name, value, reference[group]))
    with (OUT / f"{source}.differences.csv").open("w", newline="") as out:
        writer = csv.writer(out)
        writer.writerow(["patient", "group", "oracle", "actual", "expected"])
        writer.writerows(failures)
    print(source, totals, "checked against", ", ".join(oracles), flush=True)
    subprocess.run([sys.executable, CMS / "compare.py", result, "--expected",
                    WORK / "expected" / f"{expected}.json", "--csv", OUT / f"{source}.csv"], check=True)
    if failures:
        raise ValueError(f"{len(failures)} differences, first: {failures[0]}")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--sql", type=Path, help="directory with cqframework/ and aidbox/ SQL results")
    parser.add_argument("--population-only", action="store_true", help="skip fresh per-patient SBCL processes")
    args = parser.parse_args()
    OUT.mkdir(exist_ok=True, parents=True)
    for source, size, references in (("cqframework", 64, ["js", "java"]),
                                     ("variants", 16, ["js-variants", "java-variants"]),
                                     ("aidbox", 64, ["js-aidbox"])):
        sql = args.sql / source / "results.json" if args.sql and source != "variants" else None
        check(source, size, references, sql, not args.population_only)
