# Skipping event payloads for code membership

The [original open-database comparison](README.md) found that typed DuckDB SQL beat the clinical CQLbase build on the two dense lookups. The [updated reader](../../src/snapshot.lisp) took **0.768 ms for 677 IDs** and **2.472 ms for 5,000 IDs**. The matched typed SQL control took 2.685 ms and 4.188 ms. This result is specific to unfiltered code membership on an already indexed snapshot.

## What changed

An Observation posting starts with the patient ID followed by a tab. A code can have many events for one patient. The old reader decoded all 59,904 event rows for the common code, allocating a new string for every row and ID. A query without a date or quantity filter only needs the ID once per patient.

The SBCL reader now uses bounded 64 KiB reads from the open snapshot descriptor. It compares the ID including the tab, constructs a string only for a new ID, and skips to the next line. Queries with event predicates still decode the row and test all conditions on one event. Import, storage, snapshot format and CLI arguments are unchanged. The scan has no result cache.

## Measured effects

[Updated raw samples](scan-queries.csv) follow the [same protocol](README.md) as the [previous run](queries.csv). We reused the same three files and verified the input hashes and all 108 ID arrays again. The table shows medians of seven rounds on 5,000 patients. The speedup column divides the previous CQLbase time by the new time. The other systems were measured again, in the same order as before.

| Code | Hits | Before ms | After ms (range) | Speedup | Typed SQL ms | FHIR4DS ms |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| 17861-6 | 677 | 14.135 | 0.768 (0.747–0.789) | 18.42× | 2.685 | 988.62 |
| 2857-1 | 48 | 0.285 | 0.152 (0.150–0.185) | 1.87× | 2.109 | 922.18 |
| 29463-7 | 5,000 | 46.793 | 2.472 (2.433–2.745) | 18.93× | 4.188 | 1,070.67 |
| Absent | 0 | 0.267 | 0.320 (0.315–0.338) | 0.83× | 1.591 | 901.82 |

The absent lookup was 0.053 ms slower in this run. It never entered either posting reader and allocated the same number of bytes in both profiles. [Directory lookup](https://github.com/HealthSamurai/hackathon2026-cqlbase/issues/52) remains a separate cost. Do not extrapolate these ratios to filtered queries, imports or source CQL through a fresh CLI.

[Whole-worker peaks](scan-workers.csv) were 17.30 MiB cgroup / 42.13 MiB RSS for CQLbase, 45.81 / 91.06 MiB for typed SQL and 1,081.42 / 1,134.96 MiB for FHIR4DS. The previous CQLbase worker reached 75.62 / 87.59 MiB. File-cache charges can vary between runs. The following separate [SBCL allocation profile](profile.csv) measures bytes allocated per call more directly.

| Code | CPU ms before → after | Bytes allocated before → after | GC ms before → after |
| --- | ---: | ---: | ---: |
| 17861-6 | 15.195 → 0.552 | 19,635,647 → 131,409 | 0.442 → 0 |
| 2857-1 | 0.425 → 0.135 | 309,551 → 101,678 | 0 → 0 |
| 29463-7 | 51.222 → 2.450 | 64,986,393 → 543,005 | 2.799 → 0 |
| Absent | 0.300 → 0.311 | 130,797 → 130,797 | 0 → 0 |

## Verification and reproduction

Run the [resident benchmark](README.md#reproduce) from revision `e4aaed4` with `--build e4aaed4` and a new output directory. The profile uses the same prepared ELM files and database. Set `profile` to the absolute path of [profile.lisp](profile.lisp), `db` to the clinical snapshot and `plans` to the directory containing the four ELM files. Run once from each clean checkout with `revision` set to `caeb4a6` or `e4aaed4` respectively.

```bash
scope sbcl --script "$profile" "$revision" "$db" "$plans"
```

The profile warms each plan once, performs a full GC and measures 30 calls without JSON serialization. Divide CPU and GC ticks by ticks per second and by 30. Allocations use the SBCL allocation counter and are approximate.

The clean engine, offline, clinical and 14 source tests passed. All five ID lists and counts matched the 1,000-patient v1 and 5,000-patient v2 oracles. All 5,000 integer counts were unchanged. A direct cross-check against the line reader matched all 240 v1 groups, 248 v2 groups and six groups in the clinical fixture. The [regression test](../../tests/engine.lisp) covers prefix IDs, the 64-character limit, a split ID, a large UTF-8 payload, group boundaries and truncation.
