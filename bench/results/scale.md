# Paired CLI comparison · 5,000 patients

For repeated execution after translation and database opening, see the [resident benchmark](../resident/README.md).

Starting from source CQL on saved databases, the CQLbase CLI took **1.876 s** versus **5.220 s** for FHIR4DS. Median cgroup peaks were **169 MiB** and **1,064 MiB**. Import took longer on this CQLbase build, 162 s versus 121 s. These results cover a single indexed Observation lookup, including CLI startup and producing the matching IDs.

## Input and verification

The [pinned Synthea export](../synthea/5000.json) contains 5,000 patients and 1,963,721 Observations. The prefix of 1,000 patients and all their Observations reproduced the [earlier manifest](../synthea/1000.json) byte for byte. Both engines read the same two FHIR R4 NDJSON files with 2,052,865,123 bytes in total. The CQLbase importer reported 1,982,379 codings. FHIR4DS stored the full JSON resources in DuckDB through its loader in batches of 10,000. CQLbase built a narrow patient and code index.

For [Cohort 1.0.0](../../examples/Cohort.cql), LOINC 17861-6 matched 677 patients. The preselected rare code nearest 1% in this export was 2857-1 with 48 patients. It differs from the rare code in the smaller sample. All 40 ID arrays, including warmups, matched the independent counts and sorted ID digests without duplicates. There were no timeouts or failed commands.

## Measurements

[All 44 samples](5000.csv) use the same host, CPUs 2 and 3, 3,584 MiB per command, no swap, no result cache and uncontrolled OS file cache. Each engine ran separately. Light development checks used the other CPUs during parts of the run. Repeated modes show medians of seven fresh processes after two warmups. Other modes are single measurements. Both ratios divide FHIR4DS by CQLbase. Peak means the memory charged to the command's cgroup, including charged file cache.

| Stage | CQLbase ms | FHIR4DS ms | Time ratio | CQLbase MiB | FHIR4DS MiB | Peak ratio |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Import | 162,182 | 120,931 | 0.75× | 1,065.66 | 2,359.99 | 2.21× |
| First CQL → IDs | 1,927 | 5,178 | 2.69× | 186.17 | 1,092.70 | 5.87× |
| Changed CQL → IDs | 1,808 | 4,854 | 2.68× | 186.49 | 1,028.88 | 5.52× |
| Repeated CQL → IDs | 1,876 | 5,220 | 2.78× | 169.11 | 1,064.41 | 6.29× |
| Translate CQL → ELM / SQL | 1,863 | 3,456 | 1.85× | 175.96 | 70.88 | 0.40× |
| Saved ELM / SQL → IDs | 45.22 | 4,968 | 109.86× | 15.47 | 1,074.96 | 69.48× |

- Repeated source runs ranged from 1,788–1,912 ms (164–175 MiB) for CQLbase and 4,988–5,450 ms (1,021–1,131 MiB) for FHIR4DS. Saved artifacts ranged from 40.67–51.98 ms (15.42–15.55 MiB) and 4,676–5,400 ms (1,049–1,108 MiB), respectively.
- Median maximum process RSS for source was 192.59 vs 1,144.41 MiB (5.94×). For saved artifacts it was 42.50 vs 1,154.74 MiB (27.17×). The [measurement definitions](../README.md#measurement-boundaries) explain how this differs from cgroup peak.
- The largest ratio includes different storage and startup work. The indexed ELM path skips the JVM. The FHIR4DS adapter starts Python, opens DuckDB, registers extensions, executes SQL and projects Boolean rows to IDs. Median SQL execution and fetch inside that process took 1.404 s. The CLI ratio cannot isolate evaluator speed. See the [direct SQL control on 1,000 patients](../duckdb/README.md).
- CQLbase used more peak memory during standalone translation and took 41.25 s longer to import. Its database occupied 146,890,689 bytes versus 954,478,592 for DuckDB. Only the original engine revision is measured here. Results do not cover the newer clinical projection, a resident server or import plus query in a single measurement.

## Follow-up on the newer clinical build

The [newer engine](https://github.com/HealthSamurai/hackathon2026-cqlbase/commit/caeb4a6) imported the same 5,000 patients and 1,963,721 Observations in **61.15 s** in [one additional run](5000-clinical-import.jsonl). That is 2.65× faster than the original 162.18 s. Cgroup peak rose from 1,065.66 to 1,514.34 MiB. Maximum process RSS was 95.79 MiB. The expanded database occupied 338,984,816 bytes. The build changes both the reader and the clinical projection. This is a separate import observation, with no change to the paired query timings above.

All five code lookups matched the independent ID files. The full `Count([Observation])` result contained the correct integer for **every one of the 5,000 patients**. Counts ranged from 21 to 13,195 and summed to 1,963,721. A separate [five-patient check](https://github.com/HealthSamurai/hackathon2026-cqlbase/issues/45) covers the zero case.

Use the [clinical checkout](clinical.md#reproduce) for this follow-up. Set `d` to the absolute path of the 5,000-patient snapshot directory. The import uses the original CPU, timeout and memory limits. Verification is outside the timer.

```bash
set -eo pipefail
mkdir -p results/new5
db=results/new5/study.db
scope /usr/bin/python3 bench/measure.py --input "$d/input" --build caeb4a6+d3e9a79 \
  --threads 1 --memory-mib 3584 --timeout 480 --mode load --stage import --query none \
  --database "$db" --out results/new5/import --file-cache uncontrolled --result-cache none \
  -- ./cqlbase import "$db" "$d/input"
for name in original rare frequent absent alternate; do
  code=$(jq -er --arg name "$name" '.queries[$name].code' "$d/manifest.json")
  sed "s/17861-6/$code/" examples/Cohort.cql >results/new5/Cohort.cql
  ./cqlbase query "$db" results/new5/Cohort.cql InInitialPopulation | jq -r 'sort[]' | diff -q "$d/$name.ids" -
done
./cqlbase translate tests/clinical/Clinical.cql >build/Clinical.json
./cqlbase query "$db" build/Clinical.json ObservationCount > results/new5/counts.json
python3 - "$d/input" <<'PY'
import json, sys
from pathlib import Path
src = Path(sys.argv[1])
with (src / "Patient.ndjson").open() as f:
    expected = {json.loads(line)["id"]: 0 for line in f}
with (src / "Observation.ndjson").open() as f:
    for line in f:
        expected[json.loads(line)["subject"]["reference"].removeprefix("Patient/")] += 1
got = json.loads(Path("results/new5/counts.json").read_text())
assert all(type(x) is int for x in got.values()) and expected == got
print(len(got), sum(got.values()), min(got.values()), max(got.values()))
PY
```

## Reproduce the 5,000-patient run

Use the [same host setup, pinned engine and dependencies](README.md#reproduce). Keep engine `44bebcb` and extract the [updated benchmark files](https://github.com/HealthSamurai/hackathon2026-cqlbase/commit/54ea7a5) with `git archive 54ea7a5 bench | tar xf - -C "$work"` before changing directory. Run the following in that prepared tree with the [scope function](../README.md#linux-setup).

```bash
mkdir -p data results
scope timeout 15m bash bench/synthea/generate.sh data/synthetic5000 5000
diff -u bench/synthea/5000.json data/synthetic5000/manifest.json
scope python3 bench/synthea/snapshot.py data/synthetic5000/input 1000 data/prefix1000
diff -u bench/synthea/1000.json data/prefix1000/manifest.json
scope env BUILD=44bebcb+54ea7a5 TIMEOUT_SECONDS=480 bash bench/compare.sh data/synthetic5000 results/paired5000 --reuse-import
```

The [paired driver](../compare.sh) checks each engine's first and changed result against independent sorted ID lists before repeat timing. The [exporter](../verify_samples.py) checks every output, input checksum, CPU set, parent and command memory limit, and sample count. `--reuse-import` skips the separate second import plus query measurement. The first import remains timed for each engine.

## Why the 100,000-patient run was skipped

The budget on the shared machine was two vCPUs (2 and 3), 4 GiB for the outer service, no swap, 3,584 MiB per measured command, 80 GiB of additional disk, 15 minutes for generation and 480 seconds per command. The disk budget leaves over 50 GiB of the roughly 134 GiB then available for the system and other work.

These are rough 20× extrapolations from 5,000 patients, with unchanged event density and throughput. They are **not measurements** at 100,000.

- The generator's 2,471,873,791 bytes of FHIR output coexisted with 2,052,865,123 bytes of projected NDJSON. This stage alone extrapolates to 84.28 GiB, above the disk budget. The projection is written before staging is removed.
- Generation through the manifest took about 427 seconds at 5,000, implying about 142 minutes at 100,000. FHIR4DS import alone scales from 121 seconds to about 40 minutes under that assumption.
- The [independent checker](../synthea/snapshot.py) retains every Observation ID in a Python set. At about 39.3 million observations, strings of the sampled size (77 bytes on this Python build) would use roughly 2.8 GiB before set storage, patient memberships and runtime overhead. The 4 GiB service is a further risk.

No 100,000-patient export or partial import was started. The largest completed comparison here is 5,000 patients. A larger run would need a different preparation strategy or separate resources and a longer time budget.
