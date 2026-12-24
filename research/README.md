# Earlier experiments

See the [four-product benchmark](../bench/dashboard/README.md) for the comparison shown on the benchmark site. These reports preserve earlier experiments with [RocksDB](rocks/README.md) and [direct DuckDB SQL](duckdb/README.md), including the exact revisions used.

For a mixed point-read check on a synthetic version 2 or 3 snapshot, run `sbcl --script bench/resident/point.lisp archive.db`. It permutes patients and compares 13 prepared expressions against their population results. This checks access paths that share an evaluator. The per-read CPU times are indicative only.

The reports below describe earlier engine revisions. The native JSON and posting readers have since changed. Re-measure on the target build before using these figures for planning.

The [patient lookup benchmark](../bench/resident/lookup.md) visits all 5,000 synthetic patients with prepared queries on one open database. Calcium lookup fell from 31.16 to 2.95 µs per patient and peak worker RSS from 128.47 to 73.30 MiB. The file reader had a lower median than the RocksDB adapter on seven of eight shared queries. The weight threshold was within 1%. The [RocksDB experiment](rocks/README.md#shared-byte-evaluator) also measures disk compression and small synchronous writes. The regular CLI still uses a single snapshot file.

In the [clinical benchmark on 5,000 patients](../bench/resident/filters.md#reading-only-the-requested-event-fields), evaluating only the requested fields cut prepared date and quantity query times by 17–21× compared with the earlier reader. Direct typed DuckDB SQL remained faster on these filters.

The [open-database benchmark](../bench/resident/scan.md#directory-lookup-follow-up) checks prepared queries against FHIR4DS and direct DuckDB SQL. Reading only the relevant fields for unfiltered code lookups reduced the median time for 677 matching IDs from 14.13 ms to 0.73 ms on 5,000 patients. These measurements exclude startup and translation.

The [embedded API and CLI](../bench/cms130/README.md#run-the-embedded-engine) compile the original CMS130 primary CQL library. On 64 synthetic cases, all 1,408 intermediate and group definition values matched both reference engines. Another 352 matched on 16 variations. The four scored groups matched all 256 and 64 expected values respectively. This covers the pinned helper versions, data shapes and measurement period. It does not establish general QI-Core conformance.

- [Clinical reference checks](../bench/cms130/README.md), [PostgreSQL](../bench/cms130-sql/README.md) and [live Aidbox](../bench/aidbox/README.md) document the comparisons. The live example needed a dependency fix. The SQL was unchanged.
- [FHIR search and Parquet](../scripts/sources/README.md) produced the same database bytes as plain and gzipped NDJSON on the fixture. The [import profile](../bench/import/README.md) explains the speed and memory trade-off of the new reader.
- [Blaze](../bench/blaze/README.md) matched the five query cohorts on 1,000 patients. Its warm service timings include different work from a CLI invocation. The optional Mercury comparison was skipped because no authorized compatible build was available.
- The [paired FHIR4DS measurements](https://github.com/HealthSamurai/cqlbase/tree/ff222a6/bench/results) use the original CLI build, 88cdba8. On [5,000 patients](https://github.com/HealthSamurai/cqlbase/blob/ff222a6/bench/results/scale.md), repeated source CQL took 1.876 s versus 5.220 s with peak cgroup charges of 169 and 1,064 MiB. Only saved artifacts cleared the 10× target on both time and memory. Those CLI ratios include process startup and different storage models. The 100,000-patient run exceeded the planned preparation budget and was skipped.
