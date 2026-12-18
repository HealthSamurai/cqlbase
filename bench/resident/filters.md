# Filtering one Observation by date and quantity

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

Use the [resident prerequisites and databases](README.md#reproduce) with the checkout containing this report (engine and harness unchanged from `a287a13`), keeping the same `d`, `out` and `TMPDIR`. The typed table here replaces the code-only control for this comparison. Give the import and each measurement a fresh destination.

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

## Counting repeat tests

On a build with [filtered counts](../../tests/clinical/Counts.cql), run `python3 bench/resident/counts.py "$d/input" "$out/clinical.db"`. The [checker](counts.py) compares every integer including zero to a fresh NDJSON pass. It also checks the ID list and cohort size for at least two matching Observations per patient. The four checks covered 20,000 integers. In table order, 206, 44, 714 and 104 patients qualified for the respective repeat-test cohorts. These are correctness checks, outside the timed baseline.
