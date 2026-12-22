# RocksDB as a storage experiment

**Follow-up.** The [indexed file comparison](../../bench/resident/lookup.md) measures both readers over a permutation of all 5,000 patients, with independent answers from NDJSON. Use it for point-read comparisons.

**Keep the single file for bulk cohort reads.** Test a direct patient lookup in that file before attributing the point-read gain to RocksDB. Synchronous incremental writes are the strongest reason here to consider a mutable store. The [latest comparison](#shared-byte-evaluator) uses the same event evaluator on both paths. The original measurements below show how the adapter affected the results.

This probe uses [revision 388f635](https://github.com/HealthSamurai/cqlbase/commit/388f635) with the engine from `6722d5c`. It changes no CLI commands or production dependencies. Both readers start with the same v2 snapshot from the [5,000-patient Synthea export](../../bench/results/scale.md) and CQFramework ELM. The experiment retains the existing sorted code index, patient counts and event rows. The [adapter](store.lisp) copies each run of rows for one patient into a single value. Its key is the directory prefix (resource type, system, code), a tab and the patient ID. A separate P key holds each patient’s Observation count. The adapter uses the existing ELM resolver and same-event predicate evaluator. Only the eight measured Observation predicates are supported.

## Results

[Raw samples](samples.csv) show one prepared execution per row. Population results are medians of seven calls after two warmups. Point reads are medians of 29 calls after two warmups on the same known patient. Conversion, translation, startup, output encoding and verification are outside the query timer. All times use a monotonic clock.

| Query | Patients | v2 file ms | RocksDB Snappy ms | RocksDB uncompressed ms |
| --- | ---: | ---: | ---: | ---: |
| 17861-6 | 677 | 0.732 | 0.714 | 0.761 |
| Rare 2857-1 | 48 | 0.050 | 0.056 | 0.052 |
| Frequent 29463-7 | 5,000 | 2.115 | 3.651 | 3.875 |
| Absent code | 0 | 0.059 | 0.029 | 0.028 |
| Calcium in 2025 | 250 | 118.93 | 122.23 | 122.13 |
| Calcium in 2025 ≥ 10 mg/dL | 100 | 183.16 | 188.00 | 188.78 |
| Weight in 2025 | 3,771 | 411.62 | 425.41 | 429.47 |
| Weight in 2025 ≥ 90 kg | 669 | 677.13 | 711.04 | 708.47 |
| One patient, 17861-6 | 1 | 0.4864 | 0.0226 | 0.0224 |
| Same patient, absent code | 0 | 0.0517 | 0.0039 | 0.0040 |

The known patient is the first 17861-6 match. The v2 evaluator builds membership for the whole code and then checks the patient table. The adapter issues two Gets for the patient and the requested code. The 21.5× point-hit difference includes this change in access pattern. The miss is a globally absent code. These results do not describe random cold lookups. A prefix scan over a frequent code was 1.73× slower with Snappy. The time in the filtered cases is dominated by processing event rows in both layouts.

| [Complete worker](workers.csv) | Database MB | Peak RSS MiB |
| --- | ---: | ---: |
| v2 file | 338.98 | 94.88 |
| RocksDB Snappy | 97.59 | 128.25 |
| RocksDB uncompressed | 353.09 | 127.97 |

Database sizes use apparent bytes including metadata before the query worker opens the database. Peak RSS includes the runtime and all queries. The compressed data took 71% less space than the file. The raw control was larger. Compression and the key layout are separate decisions. The default block cache, process RSS and OS file cache measure different things. See the [RocksDB memory guide](https://github.com/facebook/rocksdb/wiki/Memory-usage-in-RocksDB).

On a disposable copy, [31 synchronous writes](update.lisp) each added a synthetic test to a previously absent code and incremented that patient's count in one [WriteBatch](https://github.com/facebook/rocksdb/wiki/Basic-Operations#atomic-updates). Median **0.323 ms** over all 31 calls, including both reads, building the batch and committing with sync enabled. The process closed and reopened the database, then checked all 31 memberships and totals. This is a storage primitive. It excludes FHIR parsing, duplicate detection, correcting an existing observation, failures during writes, competing writers and sustained compaction. The file importer only replaces complete snapshots, so there is no equivalent incremental timing.

## Reproduce

From the checkout containing this report, use the [code](../../bench/resident/README.md#reproduce) and [filter](../../bench/resident/filters.md#reproduce) preparations to produce the original v2 database and two directories of ELM files. Pass the eight original ELM files in their respective directories. To repeat the recorded baseline on a newer engine, use the engine sources at `388f635`. Run on Ubuntu 24.04 x86-64 with SBCL 2.2.9, cl-cffi 0.24.1, GNU time and the [benchmark scope](../../bench/README.md#linux-setup). RocksDB 8.9.1-2 was unpacked privately. No service is needed.

```bash
mkdir deps
(cd deps && apt-get download librocksdb-dev librocksdb8.9 libsnappy1v5 libgflags2.2 &&
  for deb in *.deb; do dpkg-deb -x "$deb" .; done)
scope env LD_LIBRARY_PATH="$PWD/deps/usr/lib/x86_64-linux-gnu" \
  ./research/rocks/run "$out/clinical.db" "$out/paired" "$out/filtered" "$out/rocks"
```

The [runner](run) requires a fresh output directory. Both copies are flushed, reopened and compared with all 5,000 counts and 210,023 patient runs across 248 groups. The [checker](check.py) verifies 216 cohort arrays against the two independent source manifests plus 186 point answers. Keep databases, generated ELM and patient-level output outside Git. Only the CSV files contain portable results.

Workers ran sequentially in the order Snappy, file, uncompressed on CPUs 2 and 3 with a 4 GiB parent limit, no swap, uncontrolled file cache and no query result cache. This is one short run on synthetic data. No comparison of full FHIR import cost or large-scale write throughput was attempted.

## Recovery after a writer exits abruptly

The [recovery test](recover.py) uses a new private copy of the closed, unmodified Snappy database for each trial. The [writer](recover.lisp) issues the same [two-key batch](batch.lisp) as the latency probe. After the requested number of synchronous acknowledgements it sends SIGKILL to itself with the database still open. The parent checks the signal and completion marker. A fresh SBCL process opens the copy and compares it to the original v2 snapshot. This does not terminate any service.

From revision `aa703ea`, after the runner above, execute the following command. Pass `rocks.db`, before synthetic additions. The runner's `disposable.db` already contains the updates.

```bash
scope env LD_LIBRARY_PATH="$PWD/deps/usr/lib/x86_64-linux-gnu" \
  python3 research/rocks/recover.py "$out/clinical.db" "$out/rocks/rocks.db" "$out/paired"
```

| Acknowledged batches before SIGKILL | Recovered new patients in the previously empty cohort | Matching patient counts | Original calcium cohort |
| ---: | ---: | ---: | ---: |
| 0 | 0 | 5,000 / 5,000 | 677 / 677 |
| 1 | 1 | 5,000 / 5,000 | 677 / 677 |
| 15 | 15 | 5,000 / 5,000 | 677 / 677 |
| 31 | 31 | 5,000 / 5,000 | 677 / 677 |

Both ID arrays matched exactly. Each inserted row matched its expected bytes after UTF-8 decoding. These trials cover a process crash after a successful sync write, plus an unwritten control. They do not simulate power loss, a torn write, failure during a batch, concurrent commits, or recovery of the regular CQLbase file.

The [rerun at aa703ea](recheck/samples.csv) checked the original 433 observations again with the [new event evaluator](../../bench/resident/filters.md#reading-only-the-requested-event-fields). All result digests and point answers agreed. Its [worker totals](recheck/workers.csv) include a peak RSS of 84.13 MiB for the file and 125.49 MiB for Snappy. The median for all 31 sync writes was 0.314 ms. The file now reads bytes directly. This initial RocksDB adapter still decodes each run as text and converts each filtered row back to bytes, so this rerun also measures a conversion cost outside the storage engine.

## Shared byte evaluator

The [third run](bytes/samples.csv) at `3ad7d87` uses the same `event-test-at` for both stores. The adapter copies each borrowed value once into a Lisp byte vector. A point query without predicates only checks key presence, so it skips the extra UTF-8 conversion of the posting. RocksDB still returns the value. The original data, typed ELM plans, snapshot layout, query order and timing protocol are unchanged.

| Query | File ms | RocksDB Snappy ms | RocksDB uncompressed ms |
| --- | ---: | ---: | ---: |
| 17861-6 | 0.781 | 0.690 | 0.782 |
| Rare 2857-1 | 0.072 | 0.055 | 0.066 |
| Frequent 29463-7 | 2.227 | 3.881 | 4.160 |
| Absent code | 0.091 | 0.067 | 0.062 |
| Calcium in 2025 | 6.379 | 5.326 | 5.084 |
| Calcium in 2025 ≥ 10 mg/dL | 10.585 | 9.790 | 9.871 |
| Weight in 2025 | 22.188 | 22.457 | 21.908 |
| Weight in 2025 ≥ 90 kg | 42.574 | 43.158 | 44.721 |
| Repeated point hit | 0.5302 | 0.0039 | 0.0040 |
| Repeated point miss | 0.0507 | 0.0040 | 0.0040 |

After removing the adapter conversion, the weight threshold probe with Snappy fell from 139.64 to 43.16 ms, close to the file. The file still wins the most frequent code scan. The large difference for a single repeated patient still includes the cost of constructing a population in the file evaluator. An indexed file reader and a randomized mix of patients would give a better test of the underlying storage costs.

The [complete worker](bytes/workers.csv) used 84.13 MiB peak RSS with the file, 115.97 MiB with Snappy and 116.50 MiB without compression. Database sizes were 338.98, 97.59 and 353.09 MB. Median time across all 31 sync batches was 0.389 ms. All four process recovery trials passed again.

Repeat the same runner and recovery commands from this checkout. Outside the timers, the [point check](points.lisp) compares every patient on each of the eight plans with file cohorts verified against source data. Both mappings passed all 40,000 answers each, including patients who did not qualify.

```bash
for backend in rocks raw; do
  scope env LD_LIBRARY_PATH="$PWD/deps/usr/lib/x86_64-linux-gnu" \
    sbcl --script research/rocks/points.lisp "$out/clinical.db" "$out/rocks/$backend.db" \
    "$out/paired"/{original,rare,frequent,absent}.json \
    "$out/filtered"/{calcium_date,calcium_high,weight_date,weight_high}.json
done
```
