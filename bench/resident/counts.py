"""Check per-patient counts and repeat-test cohorts from the same raw input."""
import json
from pathlib import Path
import subprocess
import sys
import tempfile

import filters


def check(directory, db):
    people, counts, _ = filters.count_events(directory)
    with tempfile.TemporaryDirectory() as work:
        source, elm = Path(work, "Filters.cql"), Path(work, "Filters.json")
        for name, events in counts.items():
            source.write_text(filters.cql(name).replace("exists (", "Count(")
                              + "\ndefine RepeatTest: InInitialPopulation >= 2\n")
            with elm.open("wb") as target:
                subprocess.run(["./cqlbase", "translate", source], stdout=target, check=True)
            query = ["./cqlbase", "query", db, elm]
            actual = json.loads(subprocess.check_output([*query, "InInitialPopulation"]))
            if (actual.keys() != people
                    or any(type(n) is not int or n != events[p] for p, n in actual.items())):
                raise ValueError(f"{name}: wrong per-patient counts")
            ids = json.loads(subprocess.check_output([*query, "RepeatTest"]))
            count = json.loads(subprocess.check_output([*query, "RepeatTest", "--count"]))
            if sorted(ids) != sorted(p for p, n in events.items() if n >= 2) or count != len(ids):
                raise ValueError(f"{name}: wrong repeat-test cohort")
            print(name, len(actual), sum(actual.values()), count)


if __name__ == "__main__":
    check(Path(sys.argv[1]), Path(sys.argv[2]))
