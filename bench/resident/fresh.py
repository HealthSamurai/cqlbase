"""Time one fresh CLI process per invocation, alternating two builds on identical inputs."""
import csv
import json
from pathlib import Path
import subprocess
import sys
import time


database, answers, before, after = sys.argv[1:]
patients = [line.split() for line in Path(answers).read_text().splitlines()]
expected = {pid: flags[0] == "1" for pid, flags, _ in patients}
selected = sorted(pid for pid, match in expected.items() if match)
if len(expected) != 5000 or len(selected) != 677:
    raise ValueError("Expected the pinned 5k input and calcium definition")

# Include equal numbers of hits and misses. Each lookup uses a different patient.
pairs = [[row for row in patients if row[1].startswith(bit)][:12] for bit in ("1", "0")]
cohort = ["query", database, "examples/Cohort.cql", "InInitialPopulation"]
builds = [("before", before), ("after", after)]
out = csv.writer(sys.stdout, lineterminator="\n")
out.writerow(["build", "case", "round", "wall_ns"])
for i, (patient, flags, events) in enumerate(row for pair in zip(*pairs) for row in pair):
    point = ["--patient", "Patient/" + patient]
    cases = [
        ("boolean", [*cohort, *point], expected[patient]),
        ("integer", ["query", database, "tests/clinical/Counts.cql", "CalciumCount", *point], int(events)),
        ("null", ["query", database, "tests/clinical/Predicates.cql", "AlwaysNull", *point], None),
        ("count", [*cohort, "--count"], len(selected)),
        ("list", cohort, selected),
        ("values", [*cohort, "--values"], expected),
        ("translate", ["translate", "examples/Cohort.cql"], None),
    ]
    for name, args, wanted in cases:
        for label, executable in builds:
            start = time.perf_counter_ns()
            raw = subprocess.check_output([executable, *args])
            elapsed = time.perf_counter_ns() - start
            value = json.loads(raw)
            if name == "translate":
                if value["library"]["identifier"]["id"] != "Cohort":
                    raise ValueError("Unexpected translation")
            elif json.dumps(value, sort_keys=True) != json.dumps(wanted, sort_keys=True):
                raise ValueError(f"{label} failed {name} on round {i}")
            out.writerow([label, name, i, elapsed])
    builds.reverse()
