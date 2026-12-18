# Matching patients over HTTP

[Open Aidbox & Blaze](https://cqlbase.5-222-102-166.sslip.io/assets/benchmarks.html?mode=search&size=1000&case=original&metric=time) or inspect the [raw samples](search-1000.json). On 18 December 2026 we ran four reverse-chain FHIR R4 searches on the same [1,000 Synthea patients and 347,693 Observations](../synthea/1000.json). Each query requests only IDs and fits on one page. For example, the decoded calcium request is

```http
GET /fhir/Patient?_has:Observation:subject:code=http://loinc.org|17861-6&_elements=id&_count=1000
```

| LOINC code | Matches | CQLbase adapter (ms) | Blaze (ms) | Aidbox (ms) |
| --- | ---: | ---: | ---: | ---: |
| 17861-6 | 129 | 1.49 | 4.75 | 54.64 |
| 14804-9 | 11 | 0.473 | 4.66 | 30.49 |
| 29463-7 | 1,000 | 3.63 | 13.57 | 325.29 |
| Absent control | 0 | 0.744 | 2.67 | 16.96 |

The [Python client](servers.py) reuses one HTTP connection per endpoint when possible. Each of nine passes runs all four requests sequentially on each endpoint. The starting endpoint rotates. Medians use the last seven passes. Timing includes the loopback request, reading the body, JSON parsing and ID extraction. All 108 responses had the expected types, counts and sorted patient ID digests, with no duplicates or next page. Checks run outside the timer.

- CQLbase `8571f37` on SBCL 2.2.9 uses a [benchmark-only adapter](search.lisp) that prepares and executes the equivalent CQL on every request against an open snapshot. It accepts just this query shape and emits minimal Patient entries. The production CLI gains no FHIR search API.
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
d="$PWD/data/synthea-1000/input"
mkdir -p build/servers
"${compose[@]}" build cqlbase
docker run --rm --cpuset-cpus="$BENCH_CPUS" --memory=4g --memory-swap=4g \
  -v "$PWD/src:/work/src:ro" -v "$PWD/scripts:/work/scripts:ro" \
  -v "$d:/work/input:ro" -v "$PWD/build/servers:/work/build" \
  cqlbase-search:local bash -ec './scripts/build && build/engine import build/study.db input'
"${compose[@]}" up -d aidbox blaze cqlbase
```

Wait for both FHIR servers to start. Only these synthetic test databases may be used. The seeder checks input digests and empty resource counts before sending transactions. Both servers allow missing Encounter references because the source contains only Patient and Observation. The Aidbox [skip header](https://www.health-samurai.io/docs/aidbox/modules/profiling-and-validation/skip-validation-of-references-in-resource-using-request-header) applies during seeding.

```bash
python3 -B bench/dashboard/servers.py seed blaze "$d"
python3 -B bench/dashboard/servers.py seed aidbox "$d"
"${compose[@]}" exec -T db psql -v ON_ERROR_STOP=1 -U postgres -d aidbox <bench/dashboard/indexes.sql
"${compose[@]}" restart aidbox
until curl -fsS http://127.0.0.1:18888/health >/dev/null; do sleep 2; done
python3 -B bench/dashboard/servers.py measure build/servers/search.json --build "$(git rev-parse --short HEAD)"
"${compose[@]}" down -v
unset BENCH_PASSWORD
```

The report contains aggregate samples and hashes only. Use a fresh project and output path for the next run.
