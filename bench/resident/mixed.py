"""Prepare one fixed 5k patient order and independent answers from the original NDJSON."""
import hashlib
import json
from collections import Counter
from pathlib import Path
import sys

import filters

source, out = map(Path, sys.argv[1:])
manifest = json.loads(Path("bench/synthea/5000.json").read_text())
for name, meta in manifest["files"].items():
    with (source / name).open("rb") as f:
        if hashlib.file_digest(f, "sha256").hexdigest() != meta["sha256"]:
            raise ValueError(f"Unexpected {name} input")

out.mkdir()
people, answers, _ = filters.count_events(source)
for name in filters.CASES:
    (out / f"{name}.cql").write_text(filters.cql(name))
template = Path("examples/Cohort.cql").read_text()
codes = {}
for name in ("original", "rare", "frequent", "absent"):
    code = manifest["queries"][name]["code"]
    codes[code] = name
    (out / f"{name}.cql").write_text(template.replace("17861-6", code))
    answers[name] = Counter()

with (source / "Observation.ndjson").open("rb") as f:
    for row in f:
        obs = json.loads(row)
        keys = {c["code"] for c in obs["code"]["coding"] if c["system"] == "http://loinc.org"}
        for code in codes.keys() & keys:
            answers[codes[code]][obs["subject"]["reference"].removeprefix("Patient/")] += 1

with (out / "answers.tsv").open("x") as target:
    for patient in sorted(people):
        bits = "".join("1" if answers[name][patient] else "0" for name in (*codes.values(), *filters.CASES))
        print(patient, bits, answers["original"][patient], sep="\t", file=target)
