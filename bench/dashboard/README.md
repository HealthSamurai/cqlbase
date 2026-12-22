# CQLbase benchmarks

Open **Benchmarks** in the [local playground](../../web/README.md#build). **Patients** chooses one of five exports. **Compare** changes the metric for all 16 rows. Select a row to inspect the query, versions and timings. **Try in console** opens the expression in the 1,000-patient sandbox. Click **Run query** to execute it.

## One million synthetic patients

These warm times are in **milliseconds**. The December 18, 2026 run used 8,910,746 observations with short synthetic histories. CQLbase and FHIR4DS ran prepared queries in process. Blaze used HTTP with CQL and Aidbox used HTTP with SQL. The [measured versions and timing boundaries](#four-products-on-one-vm) matter when comparing columns.

| Population | Answer | CQLbase | Blaze | Aidbox | FHIR4DS |
| --- | ---: | ---: | ---: | ---: | ---: |
| Calcium test | 200,000 | 46.29 | 16,221.48 | 7,667.42 | 5,950.41 |
| Rare code | 10,000 | 0.9735 | 10,978.30 | 201.93 | 3,813.60 |
| Weight recorded | 1,000,000 | 377.56 | OOM | 14,277.24 | 27,535.40 |
| Absent code | 0 | 0.0156 | 1,938.95 | 67.15 | 4,385.42 |
| Calcium in 2025 | 132,648 | 118.58 | 33,109.41 | 7,610.39 | 10,808.31 |
| Calcium ≥ 10 mg/dL in 2025 | 86,724 | 205.63 | 26,776.22 | 7,713.43 | 18,134.82 |
| Weight in 2025 | 831,153 | 718.03 | 169,038.07 | 14,835.73 | 65,137.50 |
| Weight ≥ 90 kg in 2025 | 620,260 | 1,295.88 | 219,208.24 | 16,536.80 | 132,434.68 |

| First patient | Answer | CQLbase | Blaze | Aidbox | FHIR4DS |
| --- | ---: | ---: | ---: | ---: | ---: |
| Calcium test | true | 0.0053 | 194.79 | 15.22 | 4.98 |
| Rare code | false | 0.0028 | 210.60 | 8.81 | 4.70 |
| Weight recorded | true | 0.0078 | 195.08 | 17.22 | 4.91 |
| Absent code | false | 0.0003 | 177.43 | 10.84 | 4.50 |
| Calcium in 2025 | false | 0.0054 | 207.36 | 7.87 | 5.18 |
| Calcium ≥ 10 mg/dL in 2025 | false | 0.0054 | 193.27 | 7.14 | 6.04 |
| Weight in 2025 | true | 0.0087 | 206.75 | 25.51 | 5.47 |
| Weight ≥ 90 kg in 2025 | true | 0.0115 | 192.41 | 13.97 | 6.76 |

OOM means the workload exceeded the memory budget. [Raw measurements](coverage/1000000/) include the samples for each group. The [query definitions](results/1000000.json) include the expected population counts and patient ID digests.

## Four products on one VM

Each export has eight population tests that return every matching ID and eight individual tests that answer the same predicates for its first Patient. That fixed subject is a repeatable point lookup, and its history may differ from the average patient. The result column gives either the number of unique matches or the checked Boolean. A request failure or incorrect answer gets an explicit outcome and no time. The build [checks](../../web/benchmarks.py) the full matrix before publishing it. While measurements are in progress, [pending.json](coverage/pending.json) lists the outstanding products and sizes. The page labels those cells Pending and excludes them from rankings. Any other missing run fails the build.

All timed runs use the same Linux x86-64 AMD EPYC VM, CPU 3, a 3,584 MiB per-product budget and no swap. Measurements run one at a time. Server budgets include the client and, for Aidbox, PostgreSQL. Input preparation, import, startup and validation are outside the timer. File caches are uncontrolled. Cold time is the first execution of each query after opening the database or starting the service. Warm time is the median of rounds two and three. We shortened the planned nine-round comparison after a long-running SQL query. We take the first three complete rounds for **every** timing in the matrix, including workers that ran longer. Two warm samples have limited statistical precision. The eight queries run in the same order within each round. Each result includes fetching the answer. Timings reflect both the engine and its interface.

| Product | Timed path | Peak memory per group of eight |
| --- | --- | --- |
| CQLbase `e95e609` | Prepared CQL on one open v2 snapshot. The individual call supplies the Patient ID. | SBCL process peak RSS |
| Blaze 1.14.0 | CQL over loopback HTTP. Population requests use POST `$evaluate-measure` and GET the resulting List. Individual requests use GET with `reportType=subject` and a Patient reference. | JVM peak RSS |
| Aidbox `edge:b77e14a1f0` | Parameterized SQL over loopback HTTP via `/$sql`, with Basic authentication, coding and subject indexes and PostgreSQL 18.7. | Maximum sampled sum of proportional resident memory (PSS) across the JVM, postmaster and its children |
| FHIR4DS 0.0.30 | Prepared CQL translated to SQL over the full JSON resource table in DuckDB 2.0.1. Both native extensions are loaded. | Python and embedded DuckDB process peak RSS |

Memory includes the runtime and all calls made by that process. The table gives the call count. Some workers completed nine rounds (72 calls) and others completed three (24 calls). The interrupted FHIR4DS run covers 29 complete calls and part of the next. Longer runs have more opportunities to reach high peaks. HTTP client memory is excluded from server memory figures. PSS apportions PostgreSQL shared pages across processes. The sampler reads Linux smaps_rollup approximately every 100 ms and can miss brief peaks. RSS and PSS have different accounting rules. The table shows a single peak per group to avoid implying per-query resolution.

The [Blaze runner](blaze.py) converts effective dates with `FHIRHelpers.ToDateTime` to avoid a temporal precision error in the original expression. It registers Library and Measure outside the timer. Compilation during evaluation, transport and response parsing are included. Each individual report must identify the requested Patient and have a count of zero or one. The [Aidbox runner](aidbox.py) uses the administrative SQL endpoint only in an isolated synthetic instance. SQL implements the predicates for the pinned exports, including their resolved references, UTC timestamps and UCUM units. Both conditions must hold on the same Observation.

For one patient, [FHIR4DS](lookup.py) receives `patient_ids=[id]` and reads a temporary, non-materialized `resources` view filtered by `patient_ref`. The table contains the Patient with that reference and their Observations. No patient rows are copied during preparation. The generated SQL with `patient_ids` alone filtered the Patient CTE but still processed other patients' Observations. At 100,000 patients the weight threshold median dropped from [12,961.5 ms](patient-ids-only/100000.json) to [6.99 ms](coverage/100000/fhir4ds-point.json) with the view. The [1k control](patient-ids-only/1000.json) used the same protocol. The faster path supplies the matrix.

**Raw data** includes the protocol, inputs, CQL, versions, aggregate samples and the earlier studies under `archive`. The active matrix contains only the VM runs. Its CQLbase and server samples and the FHIR4DS individual samples are in [coverage](coverage). The four completed FHIR4DS population runs below use the same VM, limits, queries and nine-round protocol. At 1M, the original 900 s FHIR4DS worker wrote 29 complete results. We checked every ID list and used the first three full rounds (24 results) in [the comparison](coverage/1000000/fhir4ds-cohort.json). The original timeout remains in the archive and in the result metadata. Its RSS covers the whole process until termination.

The initial Aidbox run at 1M spent over seven minutes on one DISTINCT query. A CPU profile showed most samples in PostgreSQL tuple hash iteration. We stopped that attempt and repeated both groups from the start on the same loaded database with `enable_hashagg=off`, `work_mem=128MB`, `max_parallel_workers_per_gather=0` and `jit=off`. This let PostgreSQL use the existing subject index to deduplicate rows in order. Other sizes used PostgreSQL defaults. No measured SQL or server data from the earlier arm64 experiments enters the main comparison. Individual answers come from an [independent scan of the export](subject.py). Every population sample must match the independent count and SHA-256 digest of sorted unique IDs. Empty matches, false answers and failures remain distinct.

The first 1M Blaze population run stopped when the kernel killed the JVM at the group memory limit. The benchmark reader then failed while reading the exited process’s RSS. We reran the group from the start on the same loaded store. The runner releases each checked ID list before requesting the next one. If the JVM exits, the runner records the failed case, starts a new server on the same store and continues. It reports an out-of-memory failure only when the cgroup kill counter increases. The failed case has no ranked timings.

For the 90 kg query, see the [separate comparison with handwritten ClickHouse SQL](weight/README.md). It tests the ID list and the playground chart independently.

## Earlier prepared population comparison

The population runs use the engine at `e2f7efe` on the [shared Linux host](../results/README.md#reproduce). The [driver](run.py) is from `170e08c` for populations up to 100,000 and `278b025` for one million. It runs four processes sequentially, each pinned to CPU 3 under its own 3,584 MiB cgroup with swap off. Synthetic data generation on another CPU and OS file caches can affect timings. There is one process per reader and dataset. Do not interpret small differences as a stable ranking.

- CQLbase prepares source CQL and executes it through one open v2 snapshot.
- The RocksDB 8.9.1 control prepares the same CQL, scans the [Snappy projection](../../research/rocks/README.md#shared-byte-evaluator) and uses the CQLbase event evaluator. It measures this storage adapter.
- Direct DuckDB SQL uses one typed table ordered by system, code and patient reference. It implements the same selection in SQL without parsing CQL.
- FHIR4DS translates the same CQL over full resource JSON. Both native extensions must load. Both DuckDB connections use one thread.

Every process makes nine passes over eight scenarios in the same order. First pass is the first execution of a prepared query. The median uses passes three through nine. Query time includes execution and fetching the matching IDs. It excludes import, compilation, opening, JSON serialization and validation. RSS is the high-water mark over the whole worker. Storage is the logical database size after exit. The readers retain different parts of the input.

All nine passes are checked against [independent code memberships](../synthea/snapshot.py) and [date and quantity predicates](../resident/filters.py) from NDJSON. The same Observation must meet both conditions. Duplicate IDs, a wrong count, a wrong sorted ID digest, a missing sample or an unexpected process error prevent report creation. FHIR4DS must return exactly one Boolean per patient. The rare code is selected separately in each input, closest to 1% prevalence. It is fixed across all readers on that input.

The deadline is 900 seconds for the complete worker, including all 72 queries and writing results. If the driver records a timeout or the kernel reports a cgroup memory kill, the entire worker is excluded. Its outcome is available in `incomplete` in the raw data. A timeout does not imply a particular latency for an individual query.

## Datasets

| Recorded run | Patients | Observations | Shape |
| --- | ---: | ---: | --- |
| [Synthea](results/1000.json) | 1,000 | 347,693 | Ten years of history |
| [Synthea](results/5000.json) | 5,000 | 1,963,721 | Ten years of history |
| [Synthea](results/10000.json) | 10,000 | 3,899,891 | Ten years of history |
| [Wide stress case](results/100000.json) | 100,000 | 891,768 | Short histories, three codes |
| [Wide stress case](results/1000000.json) | 1,000,000 | 8,910,746 | Short histories, three codes |

The [wide generator](wide.py) has a fixed seed and deliberately different selectivity. Every patient has 2–14 weight measurements. One in five has calcium measurements. One in a hundred has the rare code. Do not read the stress case as a larger Synthea sample. The values and thresholds are synthetic.

At one million patients, CQLbase, the RocksDB adapter and DuckDB SQL each returned all 72 expected cohorts. FHIR4DS imported all the resources but exceeded the 900 s worker deadline. CQLbase had the lowest median in five scenarios. DuckDB SQL had the lowest median for both quantity filters and the weight date filter. The recorded CQLbase peak RSS was 331 MiB across the eight scenarios.

## Archived workloads

- **FHIR search** compares [three HTTP endpoints](servers.md) on 1,000 Synthea patients or 100,000 short synthetic histories. All endpoints receive the same four reverse-chain searches for each input and return checked patient IDs. The CQLbase endpoint is a benchmark-only adapter. The other two use FHIR search.
- **One patient** uses the [separate lookup study](../resident/lookup.md) on the same 5,000-patient export. Each point is the median of 14 pass means.
- **Blaze CQL** runs `$evaluate-measure` on [1,000 Synthea patients](../blaze/README.md#synthea-results) and [100,000 short histories](../blaze/README.md#100000-patient-stress-test). The archive preserves compilation, evaluation and List retrieval separately for the four shared scenarios.

These older runs use separate timing boundaries. The main comparison excludes their timings. Mercury had no compatible build on this host.

## Reproduce a population run

Use the [Linux scope](../README.md#linux-setup), the [pinned Python environment](../fhir4ds/README.md#reproduce), SBCL with cl-yason and [RocksDB dependencies](../../research/rocks/README.md#reproduce). To reproduce the engine revision, create a clean tree at `e2f7efe` and copy in `bench/dashboard`, `bench/resident/compare.py` and `bench/resident/sql.py` from the driver revision above. The 10k manifest is available from `8571f37`. Keep source exports and ID-level outputs outside Git. Set `PROJECT_USER` and the RocksDB path for your machine. Use one of the following inputs.

```bash
set -e
mkdir -p data results
bash bench/synthea/generate.sh data/synthea-5000 5000
diff -u bench/synthea/5000.json data/synthea-5000/manifest.json
python3 bench/synthea/snapshot.py data/synthea-5000/input 1000 data/synthea-1000
diff -u bench/synthea/1000.json data/synthea-1000/manifest.json
bash bench/synthea/generate.sh data/synthea-10000 10000
diff -u bench/synthea/10000.json data/synthea-10000/manifest.json
python3 bench/dashboard/wide.py data/wide-100000
python3 bench/dashboard/wide.py data/wide-1000000 --patients 1000000
```

Choose the source directory in `d` and a new destination in `out` for each run. These commands recreate all inputs. The published 1k and 5k runs reused verified FHIR4DS databases from the [paired comparison](../results/scale.md). All other projections were built afresh.

```bash
set -e
./scripts/build
d="$PWD/data/wide-100000"
out="$PWD/results/dashboard-wide"
mkdir "$out"
mkdir -m 700 "$out/tmp"
lib="$PWD/deps/usr/lib/x86_64-linux-gnu"
scope env TMPDIR="$out/tmp" ./cqlbase import "$out/study.db" "$d/input"
scope env LD_LIBRARY_PATH="$lib" sbcl --script research/rocks/load.lisp "$out/study.db" "$out/kv"
scope .venv/bin/python -B bench/resident/filters.py "$d/input" "$out/typed.db" > "$out/filters.json"
scope env TMPDIR="$out/tmp" .venv/bin/python -B bench/fhir4ds/persistent.py import "$out/fhir.db" "$d/input"
scope env TMPDIR="$out/tmp" LD_LIBRARY_PATH="$lib" taskset -c 3 .venv/bin/python -B \
  bench/dashboard/run.py "$d" "$out" "$out/fhir.db" "$out/measure" \
  --build "$(git rev-parse --short HEAD)" --rocks-version 8.9.1
```

Use the actual engine revision and library version for new measurements. Inspect `$out/measure/report.json` before copying it to `bench/dashboard/results/<population>.json` and rebuilding the web assets. The build reads the published samples locally. A public web request never launches the comparison.

## Reproduce the four-product comparison

Generate the same exports and stores as above. Work in a private directory on the benchmark VM. Keep raw resources, database files and credentials outside Git. Set `n` to the Patient count, `d` to its export directory and `out` to the folder containing the two prepared databases. The original CQLbase import used the v2 snapshot layout. The measurement checkout is `e95e609` plus the new dashboard runners. The Python environment is the [pinned FHIR4DS environment](../fhir4ds/README.md#reproduce). Use a delegated scope as in the [Linux setup](../README.md#linux-setup). For HTTP runs and individual lookups, set the scope itself to CPU 3, 3,584 MiB RAM and no swap. The population driver applies the same limit to its measured child.

Run these sequentially from the repository root, using a fresh output directory for each run. The population driver checks hashes and CPU affinity and allows 7,200 s for the full reader, including fetching and writing all 72 results. The earlier 900 s outcome remains in the archive.

```bash
set -e
n=100000
d="$PWD/data/wide-$n"
out="$PWD/results/dashboard-wide"
dest="$PWD/results/matrix/$n"
mkdir -p "$dest"
for product in cqlbase fhir4ds; do
  if [ "$product" = cqlbase ]; then
    db="$out/study.db"
    version=$(git rev-parse --short HEAD)
  else
    db="$out/fhir.db"
    version=0.0.30
  fi
  scope taskset -c 3 .venv/bin/python -B bench/dashboard/population.py \
    "$product" "$version" "$n" "$d" "$db" "$dest/$product"
  scope taskset -c 3 .venv/bin/python -B bench/dashboard/lookup.py \
    "$product" "$version" "$n" "$d/input" "$db" "$dest/$product-point.json"
  cp "$dest/$product/cohorts.json" "$dest/$product-cohort.json"
done
```

For Blaze, [extract the pinned JVM, server and allocator](../blaze/fetch.sh) into a new directory once. The server binds to loopback. Import uses transactions of 1,000 resources. A successful import leaves a hash marker for subsequent measurements. Use a new directory after an interrupted import. The larger runs can use additional cores during unmeasured import. Both timed groups start a fresh JVM with a 2 GiB heap and one CPU.

```bash
bash bench/blaze/fetch.sh "$out/blaze-1.14.0"
scope taskset -c 3 .venv/bin/python -B bench/dashboard/blaze.py \
  "$out/blaze-1.14.0" "$n" "$d/input" "$dest/blaze"
cp "$dest/blaze/cohorts.json" "$dest/blaze-cohort.json"
cp "$dest/blaze/lookup.json" "$dest/blaze-point.json"
```

For Aidbox, start a disposable FHIR R4 service and PostgreSQL in a private network. Use the [pinned images and settings](servers.yml) for Linux amd64. The VM used the image files directly in isolated roots, with Java `-Xmx2g`, a private PostgreSQL instance and the client in one cgroup. Only license validation and package bootstrap need outbound access. For the million-patient run, apply the four PostgreSQL settings above before measuring. Use a development license and a random `BENCH_PASSWORD` for the `bench` client. Expose port 18888 only inside the private network. Start with empty Patient and Observation tables. Mount the gzip files under `/bench` inside the Aidbox root. Run the following in the same scope as both services. `JAVA_PID` and `POSTMASTER_PID` must be visible to the sampler with read access to their Linux smaps_rollup files. Restart the Aidbox JVM after indexing and again before the point group, updating `JAVA_PID` each time. PostgreSQL stays open across groups.

```bash
for kind in Patient Observation; do
  gzip -1c "$d/input/$kind.ndjson" >"$bulk/$n-$kind.ndjson.gz"
done
python3 -B bench/dashboard/aidbox.py "$n" --load "$d/input"
psql -v ON_ERROR_STOP=1 -d aidbox -f bench/dashboard/coverage.sql
# Restart the JVM and wait for /health before each of the next two commands.
python3 -B bench/dashboard/aidbox.py "$n" --pids "$JAVA_PID" "$POSTMASTER_PID" \
  --measure "$dest/aidbox-cohort.json"
python3 -B bench/dashboard/aidbox.py "$n" --pids "$JAVA_PID" "$POSTMASTER_PID" \
  --point "$d/input" --measure "$dest/aidbox-point.json"
```

Only copy the verified aggregate `*-cohort.json` and `*-point.json` files to `coverage/$n/`. Use an existing verified FHIR4DS population result from `results/$n.json` when repeating it is unnecessary. From `web/`, run `npm run build` and the [browser smoke test](../../web/README.md). Missing exports, mismatched input hashes, wrong ID digests, inconsistent individual answers, invalid samples and mixed product versions stop the build.
