# Matching patients over HTTP

[Open Aidbox & Blaze](https://cqlbase.5-222-102-166.sslip.io/assets/benchmarks.html?mode=search&size=100000&case=original&metric=time). On 18 December 2026 we ran four reverse-chain FHIR R4 searches on two exports. Each request asks for Patient IDs and sets `_count` to the input population. For example, the decoded calcium request for the smaller dataset is

```http
GET /fhir/Patient?_has:Observation:subject:code=http://loinc.org|17861-6&_elements=id&_count=1000
```

## Synthea · 1,000 patients

[Raw samples](search-1000.json) for [347,693 Observations](../synthea/1000.json). Each search returned one page.

| LOINC code | Matches | CQLbase adapter (ms) | Blaze (ms) | Aidbox (ms) |
| --- | ---: | ---: | ---: | ---: |
| 17861-6 | 129 | 1.49 | 4.75 | 54.64 |
| 14804-9 | 11 | 0.473 | 4.66 | 30.49 |
| 29463-7 | 1,000 | 3.63 | 13.57 | 325.29 |
| Absent control | 0 | 0.744 | 2.67 | 16.96 |

## Short histories · 100,000 patients

[Raw samples](search-100000.json) for [891,768 Observations](results/100000.json). We requested up to 100,000 IDs on all three endpoints. Blaze limited responses to 10,000 entries per page and returned two pages for calcium and ten for weight. The other searches fit on one page. Every page is included in the measurements.

| LOINC code | Matches | CQLbase adapter (ms) | Blaze (ms) | Aidbox (ms) |
| --- | ---: | ---: | ---: | ---: |
| 17861-6 | 20,000 | 38.92 | 148.01 | 3,131.17 |
| 2857-1 | 1,000 | 2.27 | 5.26 | 1,141.84 |
| 29463-7 | 100,000 | 217.24 | 809.64 | 14,142.77 |
| Absent control | 0 | 2.60 | 2.46 | 437.68 |

All 216 searches across the two data sets matched their expected patient sets. The weight query returns every patient in the stress export. Its time includes moving and parsing 100,000 entries. The stress and Synthea runs have different selectivity and history lengths.

## Measurement boundaries

The [Python client](servers.py) runs four searches sequentially on each endpoint in each of nine passes. The starting endpoint rotates. Medians use the last seven passes. Timing includes loopback HTTP, reading all pages, JSON parsing and ID extraction. The client follows Blaze page links only on the same local endpoint. It reuses HTTP connections when possible. On the larger population it starts each group of four searches with a fresh connection to avoid idle timeouts. Duplicate detection and comparison with independently calculated counts and sorted patient ID hashes follow the timer.

- CQLbase on SBCL 2.2.9 uses a [benchmark-only adapter](search.lisp) that prepares and executes the equivalent CQL on every request against an open snapshot. It accepts just this query shape and emits minimal Patient entries. The engine sources at `8571f37` and `c1e8a5f` are identical. The adapter accepts the larger page size for the second run. The production CLI gains no FHIR search API.
- Blaze 1.14.0 uses its FHIR search service. [Blaze CQL](../blaze/README.md) measures a separate operation with compilation and List retrieval on Linux x86-64.
- Aidbox `edge:b77e14a1f0` uses its FHIR search service with Basic authentication and PostgreSQL 18.7. We matched a multicolumn GIN index to both predicates in `_explain=plan`. In this disposable database we disabled optional materialization and forced custom plans so the planner could use the bound JSON path. We verified a bitmap scan on `observation_patient_code_idx`. [Indexing guide](https://www.health-samurai.io/docs/aidbox/deployment-and-maintenance/indexes).
- All run on the same Linux arm64 Docker VM under OrbStack on two logical CPUs (12 and 13) with a 4 GiB budget each and swap disabled. Aidbox and PostgreSQL share those CPUs with 3 GiB and 1 GiB respectively. Blaze has a 2 GiB Java heap. Only Aidbox requires authentication. Response metadata, storage, caches and available functionality differ. These times describe this HTTP operation and setup. They do not measure equivalent full FHIR servers or CQL execution in all three engines.

## Reproduce

Use Python 3.11+ and Docker Compose with a fresh project name, available loopback ports and space for the synthetic export. Supply a development Aidbox license through the environment and keep it outside Git. Run from the repository root in Bash. Choose two available CPUs. The [Compose file](servers.yml) pins the FHIR servers and PostgreSQL by image digest.

```bash
set -eu
export BENCH_PASSWORD=$(openssl rand -hex 24)
export BENCH_CPUS=12,13
project="cqlbase-search-$$"
compose=(docker compose -p "$project" -f bench/dashboard/servers.yml)
size=1000
d="$PWD/data/synthea-1000/input"
out="$PWD/build/servers-$size"
mkdir -p "$out"
export BENCH_DB="$out/study.db"
"${compose[@]}" build cqlbase
docker run --rm --cpuset-cpus="$BENCH_CPUS" --memory=4g --memory-swap=4g \
  -v "$PWD/src:/work/src:ro" -v "$PWD/scripts:/work/scripts:ro" \
  -v "$d:/work/input:ro" -v "$out:/work/build" \
  cqlbase-search:local bash -ec './scripts/build && build/engine import build/study.db input'
"${compose[@]}" up -d aidbox blaze cqlbase
```

For the second population, set `size=100000` and `d="$PWD/data/wide-100000/input"` before creating the output directory. Both inputs are described in the [dashboard guide](README.md#reproduce-a-population-run). Wait for both FHIR servers to start. Only these synthetic test databases may be used. The seeder checks input digests and empty resource counts before sending transactions. Both servers allow missing Encounter references because the source contains only Patient and Observation. The Aidbox [skip header](https://www.health-samurai.io/docs/aidbox/modules/profiling-and-validation/skip-validation-of-references-in-resource-using-request-header) applies during seeding.

```bash
python3 -B bench/dashboard/servers.py --patients "$size" seed blaze "$d"
python3 -B bench/dashboard/servers.py --patients "$size" seed aidbox "$d"
"${compose[@]}" exec -T db psql -v ON_ERROR_STOP=1 -U postgres -d aidbox <bench/dashboard/indexes.sql
"${compose[@]}" restart aidbox
until curl -fsS http://127.0.0.1:18888/health >/dev/null; do sleep 2; done
python3 -B bench/dashboard/servers.py --patients "$size" measure "$out/search.json" --build "$(git rev-parse --short HEAD)"
"${compose[@]}" down -v
unset BENCH_PASSWORD BENCH_DB
```

The report contains aggregate samples and hashes only. Use a fresh project and output path for the next run.
