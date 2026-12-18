# Filtering one Observation by date and quantity

> Historical results for the revisions below. The current [Lisp reader](../../src/json.lisp) replaces Jansson. New imports preserve the source digits of quantities, so serialized bytes and numeric filter timings can differ.

A code lookup alone skips the event payload. These queries need a date and sometimes a numeric value from the **same Observation**. The baseline uses engine `70eb019` and [the comparison scripts](https://github.com/HealthSamurai/hackathon2026-cqlbase/tree/a287a13/bench/resident) from `a287a13`. The two revisions have identical engine source.

## Baseline on 5,000 synthetic patients

Each query uses calendar year 2025 UTC. Calcium is LOINC 17861-6 and weight is 29463-7. Quantity filters also require the stated UCUM code and system. Thresholds exercise this synthetic distribution. They have no clinical interpretation.

| Predicate | Events | Patients | CQLbase ms | Typed SQL ms | FHIR4DS ms |
| --- | ---: | ---: | ---: | ---: | ---: |
| Calcium in 2025 | 1,639 | 250 | 123.164 | 2.463 | 1,017.731 |
| Calcium in 2025 ≥ 10 mg/dL | 192 | 100 | 183.892 | 2.604 | 1,021.524 |
| Weight in 2025 | 5,581 | 3,771 | 432.086 | 3.401 | 1,209.681 |
| Weight in 2025 ≥ 90 kg | 927 | 669 | 695.024 | 2.967 | 1,301.224 |

Separating the date and value tests across events would add **94** incorrect calcium patients and **119** incorrect weight patients. The [source check](filters.py) reads NDJSON with Python, compares UTC years and decimal values, and counts each resource once even with repeated Codings. All 108 [result arrays](filters-queries.csv) matched the [expected sizes and ID digests](filters.json), including both warmups. No duplicates were accepted.

These are medians of seven prepared executions through materialized IDs, using the [same limits and protocol](README.md) as the code-only benchmark. The new DuckDB control holds typed timestamps and quantities on ordered coding rows. It skips FHIR validation and CQL translation. FHIR4DS uses the original full JSON database. Both native extensions loaded. The CQLbase version 2 snapshot and FHIR4DS database were reused. Preparation, import, startup and output encoding are excluded from the query timer.

[Peak RSS](filters-workers.csv) over the complete process was 95.02 MiB for CQLbase, 97.94 MiB for typed SQL and 1,113.50 MiB for FHIR4DS. The corresponding peak cgroup charges were 67.65, 52.14 and 1,102.14 MiB. A separate [30-call SBCL profile](filters-profile.csv) found roughly 175 MB allocated per weight date query and 266 MB with the threshold. Those are cumulative allocations per call, not simultaneous memory use. The baseline reader decodes quantity JSON even for date-only queries.

## Reproduce

Use the [resident prerequisites and databases](README.md#reproduce) at `6722d5c` for the baseline (engine unchanged from `70eb019`). For the optimized run use `9a42617` and replace both build labels below with `9a42617`. Keep the same `d`, `out` and `TMPDIR`. The typed table here replaces the code-only control for this comparison. Give the import and each measurement a fresh destination.

```bash
scope .venv/bin/python bench/resident/filters.py "$d/input" "$out/events.db" > "$out/filters.json"
diff -u bench/resident/filters.json "$out/filters.json"
scope env TMPDIR="$TMPDIR" /usr/bin/python3 bench/resident/compare.py "$d" \
  "$out/clinical.db" "$out/fhir4ds.db" "$out/events.db" "$out/filtered" \
  --filters "$out/filters.json" --build 70eb019
scope sbcl --script bench/resident/profile.lisp 70eb019 "$out/clinical.db" "$out/filtered" \
  calcium_date calcium_high weight_date weight_high
```

The projection prints the counts of patients, unique Observations and coding rows to stderr. Expect 5,000, 1,963,721 and 1,982,379. The profile emits headerless rows in the order of [the published file](filters-profile.csv).

## Reading only the requested event fields

The [later measurements with the standalone Lisp engine](predicates.md) include date and quantity scans, count-only allocation and direct patient reads on both storage layouts.

The [rerun at 9a42617](event-queries.csv) used the same three databases, four queries and measurement protocol. All 108 ID arrays again matched the source oracle. Medians use the last seven of nine calls. Speedup divides the original CQLbase time by the new time for the same predicate. Typed SQL remained faster on all four filters.

| Predicate | CQLbase ms (range) | Speedup | Typed SQL ms | FHIR4DS ms |
| --- | ---: | ---: | ---: | ---: |
| Calcium in 2025 | 5.837 (5.769–6.163) | 21.10× | 2.552 | 1,040.974 |
| Calcium in 2025 ≥ 10 mg/dL | 9.755 (9.672–10.943) | 18.85× | 2.630 | 1,081.226 |
| Weight in 2025 | 20.437 (20.213–21.824) | 21.14× | 4.114 | 1,261.513 |
| Weight in 2025 ≥ 90 kg | 39.940 (38.896–45.214) | 17.40× | 3.413 | 1,332.317 |

The [worker RSS peaks](event-workers.csv) were 83.88 MiB for CQLbase, 101.34 MiB for typed SQL and 1,113.27 MiB for FHIR4DS. In the [separate allocation profile](event-profile.csv), a weight threshold query allocated about 7.8 MB on the Lisp heap, down from 265.7 MB. The SBCL allocation counter excludes Jansson's native allocations. Neither figure estimates the peak memory of one query.

The [reader](../../src/snapshot.lisp) scans the selected group in 64 KiB blocks. If a row crosses a block boundary it is read again from its start. The buffer grows for an oversized row. Only a matching patient ID needs to become a string. For per-patient counts the key includes the Observation ID, so repeated Codings do not duplicate an event.

The [event evaluator](../../src/events.lisp) reads a full timestamp separately and delays parsing the quantity until a predicate needs it. A false left operand of `and` skips the right operand. A null left operand still needs the right side because null and false yields false. When a numeric comparison is reached, Jansson checks for a number and rejects qualified values. JSON for other events is never combined with the date of the current event. The import format and version 2 files are unchanged.

## Counting repeat tests

On a build with [filtered counts](../../tests/clinical/Counts.cql), run `python3 bench/resident/counts.py "$d/input" "$out/clinical.db"`. The [checker](counts.py) compares every integer including zero to a fresh NDJSON pass. It also checks the ID list and cohort size for at least two matching Observations per patient. The four checks covered 20,000 integers. In table order, 206, 44, 714 and 104 patients qualified for the respective repeat-test cohorts. These are correctness checks, outside the timed baseline.
