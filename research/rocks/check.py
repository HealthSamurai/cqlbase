"""Check all trials against the independent NDJSON oracles before publishing."""
import csv
import json
from pathlib import Path
import sys

bench = Path(__file__).resolve().parents[2] / "bench"
sys.path.insert(0, str(bench))
from verify_samples import check_ids

base = json.loads((bench / "synthea/5000.json").read_text())["queries"]
expected = {key: base[key] for key in ("original", "rare", "frequent", "absent")}
expected.update(json.loads((bench / "resident/filters.json").read_text()))
out = Path(sys.argv[1])
rows = []
for engine in ("native", "rocks", "raw"):
    with (out / (engine + ".out")).open() as f:
        for i in range(9):
            for name, oracle in expected.items():
                ns, ids = json.loads(next(f))
                count, digest = check_ids(ids, oracle, name)
                rows.append([engine, name, i, ns, count, digest])
        for name, hit in [("point_hit", True), ("point_miss", False)]:
            for i in range(31):
                ns, actual = json.loads(next(f))
                if actual is not hit:
                    raise ValueError(f"{engine} {name} disagrees")
                rows.append([engine, name, i, ns, int(hit), ""])
        if next(f, None) is not None:
            raise ValueError("Unexpected output")
writes = list(map(int, (out / "updates.out").read_text().splitlines()))
if len(writes) != 31:
    raise ValueError("Expected 31 successful sync writes")
rows.extend(["rocks", "sync_update", i, ns, "", ""] for i, ns in enumerate(writes))
if any(type(row[3]) is not int or row[3] <= 0 for row in rows):
    raise ValueError("Expected positive nanoseconds")
with (out / "samples.csv").open("x") as f:
    writer = csv.writer(f, lineterminator="\n")
    writer.writerow(["backend", "query", "trial", "ns", "hits", "ids_sha256"])
    writer.writerows(rows)
