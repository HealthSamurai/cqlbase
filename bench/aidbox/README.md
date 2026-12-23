# Live Aidbox checks

We ran two separate checks on 2026-12-18 with the [pinned Health Samurai example](https://github.com/Aidbox/examples/tree/24bb4bb16de75d3c4ad9d88c8c360dfa6ace785d/aidbox-custom-operations/measure-evaluate), Aidbox R4 4.0.1 `edge:69a68d4aef`, PostgreSQL 18 and Docker on arm64. The image was `healthsamurai/aidboxone@sha256:3b30bbaaef4f7c5ef6beecf3b1e91ee319e20b2593b23345f7f585b71bcabd0b`. The upstream Compose file tracks edge. Check the digest before reproducing.

## Isolated setup

Use an empty, disposable instance for synthetic data. Start in the CQLbase checkout after the engine tests. The following uses Bash, Python 3.12 and Docker Compose with support for `!override`. Only the Aidbox port is published on loopback. Run the server and client on the same machine or use a private loopback SSH tunnel with the same port at both ends.

```bash
repo=$PWD
work=$(mktemp -d)
git clone --filter=blob:none --no-checkout https://github.com/Aidbox/examples.git "$work/examples"
git -C "$work/examples" checkout 24bb4bb16de75d3c4ad9d88c8c360dfa6ace785d -- aidbox-custom-operations/measure-evaluate
example="$work/examples/aidbox-custom-operations/measure-evaluate"
cd "$example"
python3 scripts/build_fhir_package.py
python3 scripts/build_init_bundle.py --no-demo-data
cp "$repo"/bench/aidbox/{isolated,adapted}.yml .
compose=(docker compose -p "cqlbase-test-$$" -f docker-compose.yml -f isolated.yml)
"${compose[@]}" up -d db aidbox
```

Activate this test instance at http://127.0.0.1:18888 if required. Supply a complete Authorization header for the local example through the environment on each machine that needs it. Keep credentials and activation details outside Git. The seeder refuses a nonempty Patient or Observation search. Keep the instance free of other writers.

```bash
read -rsp 'Test Authorization header: ' CQLBASE_FHIR_AUTHORIZATION
export CQLBASE_FHIR_AUTHORIZATION
cd "$repo"
python3 -B bench/aidbox/seed.py
./cqlbase import-fhir build/live.db http://127.0.0.1:18888/fhir --page-size 2
./cqlbase import build/file.db tests/data
cmp build/live.db build/file.db
```

### Disconnected result

On the Linux CLI, disconnect the tunnel or stop the test server before querying. No ID mapping was needed. Import used three Patient pages and three Observation pages, with five resources of each type and seven codings. Both version 2 databases had SHA-256 `6b28436550f46459cb5220b2ea4abdea4def5f59f53999af5f14f75e1a58a709`. The same bytes were produced by the other [import paths](../../scripts/sources/README.md#tests-and-comparison).

```sh
./cqlbase inspect build/live.db
./cqlbase query build/live.db build/Cohort.json InInitialPopulation
sed 's/17861-6/718-7/' examples/Cohort.cql >build/Alternate.cql
./cqlbase translate build/Alternate.cql >build/Alternate.json
./cqlbase query build/live.db build/Alternate.json InInitialPopulation
./cqlbase query build/live.db tests/clinical/Clinical.cql ObservationCount
```

The two code queries returned A and D, then E. Counts for A through E were 2, 1, 0, 1 and 1. One timed import through the tunnel took 1.23 s and peaked at 30,848 KiB RSS. Ten offline CLI calls alternating the two ELM files had a 0.015 s median and maximum 34,048 KiB RSS. The timer covered the local command only. This small test verifies pagination and persistence.

## CMS130 on the live server

After [preparing the pinned cases](../cms130/README.md) and [running the embedded check](../cms130/README.md#run-the-embedded-engine), reconnect to the isolated instance. Add the separate 201-resource bundle to the five-patient fixture. Each entry returned 201 Created. Only the 64 CMS130 subject IDs are evaluated, preserving their original IDs. Population mode over this mixed server would include unrelated patients.

```bash
cd "$example"
"${compose[@]}" up -d --build
cd "$repo"
python3 -B bench/aidbox/seed.py --cms130
cd "$example"
"${compose[@]}" exec -T sql-evaluate-app python - <<'PY'
import json, urllib.request
req = urllib.request.Request("http://127.0.0.1:8090/api/materialize",
    data=b'{"measures":["cms130"]}', headers={"Content-Type": "application/json"})
result = json.load(urllib.request.urlopen(req, timeout=240))
print(result["ok"], result["materialized"], result["concepts"])
if not result["ok"]:
    raise SystemExit("Materialization failed")
PY
cd "$repo"
python3 -B bench/aidbox/evaluate.py build/embedded/aidbox.json
```

### Stock example returned HTTP 500

Eight views materialized and the example populated 19,156 terminology rows. The unmodified subject request still failed. The log reported `proto.pg/far-storage-has-no-table` for ValueSet while compiling the `vd_concept` dependency. These SQLQuery libraries actually read the `concepts` view populated by the example. They never reference the `vd_concept` alias.

### Adapted example matched 256 of 256

Use this workaround only on the tested build after confirming the failure. It checks seven input checksums, creates separate Library copies, omits the unused dependency and directs references between those copies to their new canonical URLs. The app reads the copies through a read-only transport override. The package originals are untouched. We read all seven copies back and verified that their SQL content matched the pinned files.

```bash
cd "$repo"
python3 -B bench/aidbox/adapt.py "$example" --install
cd "$example"
sed 's|^CANONICAL_BASE = "https://health-samurai.io/fhir/Library"|CANONICAL_BASE = "https://cqlbase.example.org/Library"|' \
    app/sqlquery_transport.py > transport-cqlbase.py
"${compose[@]}" -f adapted.yml up -d --no-deps sql-evaluate-app
cd "$repo"
python3 -B bench/aidbox/evaluate.py build/embedded/aidbox.json
```

Each GET to `/Measure/$evaluate-measure` used `measure=cms130`, `reportType=subject`, `subject=Patient/<id>`, and January 1 through December 31, 2026 UTC. All 64 individual reports matched both SBCL and the expected reports. Totals were 57 initial population, 57 denominator, 20 exclusions and 8 numerator. The [plain PostgreSQL check](../cms130-sql/README.md) agreed independently. The adapted run is evidence for these cases only.

The collector saves the individual reports, membership and differences under the ignored `results/aidbox-live/` directory. Append `--offline` to the collector command to repeat the comparison against those saved reports. When the CLI runs on a different host, copy its `build/embedded/aidbox.json` back and pass that path to the collector.

## Stop the example

```bash
unset CQLBASE_FHIR_AUTHORIZATION
cd "$example"
"${compose[@]}" stop
```

Stopping preserves the local volume and activation. Use a new Compose project for a fresh run.
