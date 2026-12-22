# Repeated cohort lookups with open databases

The [coded threshold benchmark](thresholds.md) measures positive repeat-test cohorts and count-only execution. The [patient benchmark](mixed.md) covers direct lookups on one open handle. The [CLI comparison](fresh.md) includes process startup and JSON output.

The [clinical comparison](filters.md) measures four queries on the same input with date and quantity filters. It checks that both predicates hold on a single Observation.

The [new posting reader](scan.md) addresses the two dense lookups identified below. The [directory comparison](scan.md#directory-lookup-follow-up) includes the latest measured results for all four queries. The original measurements remain here as the baseline.

On 5,000 patients, the original code lookup took **14.13 ms** with the clinical CQLbase build, **1,037.75 ms** with FHIR4DS and **2.96 ms** with handwritten SQL against typed DuckDB columns. The indexed engine beat FHIR4DS on each tested code. **Typed SQL was faster than CQLbase on both dense lookups.** Returning 677 matches involved reading 17,502 postings. Returning 5,000 involved 59,904. This prompted the [posting reader follow-up](https://github.com/HealthSamurai/cqlbase/issues/51).

## Execution through materialized IDs

[Raw samples](queries.csv) include a first pass, a second warmup and seven measured rounds per engine. Each round visits the same four queries in table order. Every one of the 108 result arrays matched the independent [manifest](../synthea/5000.json) without duplicate IDs. Medians and ranges below exclude the first two passes. Ratios divide the comparison time by CQLbase time. Values below one favor the comparison system.

| Code | IDs | CQLbase ms | FHIR4DS ms | Typed SQL ms | FHIR4DS ratio | Typed SQL ratio |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| 17861-6 | 677 | 14.135 (13.416–25.083) | 1,037.75 (978–1,082) | 2.963 (2.776–4.367) | 73.42× | 0.21× |
| 2857-1 | 48 | 0.285 (0.269–0.457) | 983.96 (910–1,018) | 2.445 (2.304–3.638) | 3,458× | 8.59× |
| 29463-7 | 5,000 | 46.793 (45.865–69.151) | 1,136.01 (1,107–1,324) | 5.308 (4.642–6.836) | 24.28× | 0.11× |
| Absent control | 0 | 0.267 (0.258–0.295) | 925.08 (911–1,043) | 1.762 (1.633–2.497) | 3,470× | 6.61× |

First execution of 17861-6 after preparation took 27.58, 1,522.33 and 7.54 ms, respectively. These are first calls on open handles with uncontrolled OS caches. The [fresh CLI runs](../results/scale.md) include startup and use the earlier version 1 CQLbase snapshot, so subtracting these measurements from them would not isolate startup time.

- [CQLbase](worker.lisp) resolves CQFramework ELM once per query, opens the version 2 file once and times `cohort` through the returned vector. This includes reading the code directory and scanning the selected group on every call.
- [FHIR4DS](sql.py) translates the same source CQL and prepares four SQL statements once. Each timed call executes one statement, fetches the patient rows and projects the Boolean results into an ID list. The persistent database retains full JSON. Both native extensions loaded.
- The [direct SQL control](../../research/duckdb/control.py) uses a prepared parameterized join and DISTINCT on an ordered projection containing one row per coding. It includes ORDER BY and fetching the IDs. It implements no CQL. The projection deliberately skips import validation performed by CQLbase.
- No worker caches results. Timers exclude connection setup, translation, preparation, JSON encoding and writing the output. The different storage layouts, algorithms and language bindings remain part of the comparison. The very large ratios on sparse queries do not predict performance on new expressions or unindexed data.

## Memory over a complete worker

[Whole-process measurements](workers.csv) cover startup, preparation inside the worker, all 36 lookups, output and exit. ELM generation and compiling the SBCL executable happen before launching that worker. The Python workers include DuckDB startup and SQL preparation. Memory cannot be attributed to an individual lookup. The cgroup peak includes charged file cache and can omit shared pages already charged elsewhere.

| Worker | Peak cgroup MiB | Max RSS MiB | Database bytes |
| --- | ---: | ---: | ---: |
| CQLbase | 75.62 | 87.59 | 338,984,816 |
| FHIR4DS | 1,338.80 | 1,145.93 | 954,478,592 |
| Typed SQL | 47.53 | 92.92 | 49,819,648 |

All engines ran sequentially on CPUs 2 and 3 of the [same Linux host](../results/README.md#reproduce) with 3,584 MiB per worker, no swap and a 300 s timeout. Both DuckDB connections used two threads. The CQLbase query runs on one thread. All import logs recorded the same input hashes. The 5,000 patients, 1,963,721 Observations and 1,982,379 codings match across the two projections.

## Reproduce

Use the [clinical checkout instructions](../results/clinical.md#reproduce) with engine `caeb4a6` and benchmark archive `f6cf567`. Use the pinned [Python environment](../fhir4ds/README.md), a writable private TMPDIR and the [scope function](../README.md#linux-setup). Set `d` to the [verified 5,000-patient snapshot](../results/scale.md#reproduce-the-5000-patient-run). The original run reused the previously measured CQLbase clinical database and the FHIR4DS database from that comparison. These commands create the three databases anew.

```bash
out=results/resident
mkdir -p "$out/tmp"
chmod 700 "$out/tmp"
export TMPDIR="$PWD/$out/tmp"
diff -u bench/synthea/5000.json "$d/manifest.json"
scope ./cqlbase import "$out/clinical.db" "$d/input"
scope env TMPDIR="$TMPDIR" .venv/bin/python bench/fhir4ds/persistent.py import "$out/fhir4ds.db" "$d/input"
scope .venv/bin/python research/duckdb/control.py import "$out/typed.db" "$d/input"
scope env TMPDIR="$TMPDIR" /usr/bin/python3 bench/resident/compare.py "$d" \
  "$out/clinical.db" "$out/fhir4ds.db" "$out/typed.db" "$out/paired" --build caeb4a6+f6cf567
```

The [driver](compare.py) writes portable CSVs only after checking all outputs and matching the source files against the manifest. Use a new output directory. Keep raw resources, ID lists, database files and host metadata outside Git.
