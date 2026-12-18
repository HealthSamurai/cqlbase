# Playground benchmarks

Open [Benchmarks](https://cqlbase.5-222-102-166.sslip.io/assets/benchmarks.html) on the temporary demo or build the [web application](../../web/README.md#build). Choose a dataset and a scenario. The chart and table use the same samples. The URL keeps the selection. **Raw data** downloads the aggregate samples, CQL, input hashes, versions and cohort digests. **Try in console** runs the selected expression against the smaller 1,000-patient sandbox.

## What was measured

The population runs use the engine at `e2f7efe` with the [driver](run.py) from `170e08c`, on the [shared Linux host](../results/README.md#reproduce). The driver runs four processes sequentially, each pinned to CPU 3 under its own 3,584 MiB cgroup with swap off. The host was shared. Synthetic data generation on another CPU and OS file caches can affect timings. There is one process per reader and dataset. Do not interpret small differences as a stable ranking.

- CQLbase prepares source CQL and executes it through one open v2 snapshot.
- The RocksDB 8.9.1 control prepares the same CQL, scans the [Snappy projection](../rocks/README.md#shared-byte-evaluator) and uses the CQLbase event evaluator. It measures this storage adapter.
- Direct DuckDB SQL uses one typed table ordered by system, code and patient reference. It implements the same selection in SQL without parsing CQL.
- FHIR4DS translates the same CQL over full resource JSON. Both native extensions must load. Both DuckDB connections use one thread.

Every process makes nine passes over eight scenarios in the same order. First pass is the first execution of a prepared query. The median uses passes three through nine. Query time includes execution and fetching the matching IDs. It excludes import, compilation, opening, JSON serialization and validation. RSS is the high-water mark over the whole worker. Storage is the logical database size after exit. The readers retain different parts of the input.

All nine passes are checked against [independent code memberships](../synthea/snapshot.py) and [date and quantity predicates](../resident/filters.py) from NDJSON. The same Observation must meet both conditions. Duplicate IDs, a wrong count, a wrong sorted ID digest, a missing sample or an unsuccessful process prevent report creation. FHIR4DS must return exactly one Boolean per patient. The rare code is selected separately in each input, closest to 1% prevalence. It is fixed across all readers on that input.

## Datasets

| Recorded run | Patients | Observations | Shape |
| --- | ---: | ---: | --- |
| [Synthea](results/1000.json) | 1,000 | 347,693 | Ten years of history |
| [Synthea](results/5000.json) | 5,000 | 1,963,721 | Ten years of history |
| [Synthea](results/10000.json) | 10,000 | 3,899,891 | Ten years of history |
| [Wide stress case](results/100000.json) | 100,000 | 891,768 | Short histories, three codes |

The [wide generator](wide.py) has a fixed seed and deliberately different selectivity. Every patient has 2–14 weight measurements. One in five has calcium measurements. One in a hundred has the rare code. Do not read the stress case as a larger Synthea sample. The values and thresholds are synthetic.

## Other workloads

- **Aidbox & Blaze** compares [three HTTP endpoints](servers.md) on the same 1,000 Synthea patients. The same four reverse-chain searches return checked patient IDs. The CQLbase endpoint is a benchmark-only adapter. The other two use FHIR search.
- **One patient** uses the [separate lookup study](../resident/lookup.md) on the same 5,000-patient export. Each point is the median of 14 pass means.
- **Blaze CQL** uses the [1,000-patient server study](../blaze/README.md#synthea-results). The page checks the subject-list digests for four shared scenarios before showing HTTP, compilation, evaluation and list retrieval separately.

These studies have different timing boundaries and stay separate from the population ranking. Mercury had no compatible build on this host.

## Reproduce a population run

Use the [Linux scope](../README.md#linux-setup), the [pinned Python environment](../fhir4ds/README.md#reproduce), SBCL with cl-yason and [RocksDB dependencies](../rocks/README.md#reproduce). Run from the repository root at `170e08c`. Keep source exports and ID-level outputs outside Git. Set `PROJECT_USER` and the RocksDB path for your machine. Use one of the following inputs.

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
scope env LD_LIBRARY_PATH="$lib" sbcl --script bench/rocks/load.lisp "$out/study.db" "$out/kv"
scope .venv/bin/python -B bench/resident/filters.py "$d/input" "$out/typed.db" > "$out/filters.json"
scope env TMPDIR="$out/tmp" .venv/bin/python -B bench/fhir4ds/persistent.py import "$out/fhir.db" "$d/input"
scope env TMPDIR="$out/tmp" LD_LIBRARY_PATH="$lib" taskset -c 3 .venv/bin/python -B \
  bench/dashboard/run.py "$d" "$out" "$out/fhir.db" "$out/measure" \
  --build e2f7efe --rocks-version 8.9.1
```

Use the actual engine revision and library version for new measurements. Inspect `$out/measure/report.json` before copying it to `bench/dashboard/results/<population>.json` and rebuilding the web assets. The build reads the published samples locally. A public web request never launches the comparison.
