# Local console

Run `./cqlbase ui PATH` and open [127.0.0.1:8080](http://127.0.0.1:8080/). The server binds to loopback and stops with Ctrl+C. There is no login. Use synthetic data only. The executable contains its fonts, scripts, styles and CQL examples. It makes no requests to external services.

| Open | Query | Live Queries |
| --- | --- | --- |
| Snapshot file created by `import` or `import-full` | Read the snapshot | Requires a durable store |
| Directory created by `create` | Read the current generation | Save and watch persistent queries |

## Query

Choose an example or paste a CQL library and enter the name of the definition to run. Examples only change the editor. Click **Run query** or press Ctrl/⌘ + Enter to execute. The [compiler limits](../docs/usage.md#native-cql-in-common-lisp) apply. Use the CLI for separate helper libraries and ValueSets.

**Patients** shows each patient's result. Boolean queries start with matches only. Filter by patient ID or select a row to inspect the individual value and the retained Patient resource when available. **Summary** counts Boolean matches or groups patients by Observation count. Summary is preselected above 100,000 patients. **Plan** shows the read strategy and **ELM** shows the translated library. The query timer excludes translation and rendering.

## Live Queries

Follow the [quickstart](../README.md#quickstart) to open the optional sample. In **Query** choose **Calcium test**, click **Save live query**, give it a unique name and save. This registers a persistent scalar definition and opens its monitor. Names and definitions are immutable within a store. There is no rename or delete action.

With the monitor open, insert a synthetic observation from a second terminal in the same directory.

```sh
cat > update.ndjson <<'JSON'
{"resourceType":"Observation","id":"new","status":"final","subject":{"reference":"Patient/p000001"},"code":{"coding":[{"system":"http://loinc.org","code":"17861-6"}]}}
JSON
./cqlbase insert study.store update.ndjson
```

The count goes from 200 to 201. Patient `p000001` changes from false to true. Each insert requires new resource IDs, so repeating the command fails without changing the store.

The monitor reads committed changes every 1.5 seconds and shows up to 100 recent result changes since opening the query. **Pause** suspends delivery to this tab. **Resume** reads from the last cursor. Reload after a gap of more than 32 commits or an incompatible writer. Reopening a saved query starts a new subscription at its current state. See [subscription semantics](../docs/usage.md#subscribe-to-cql-changes).

## Build

From a checkout on Ubuntu 24.04, run the following commands. The first build installs the pinned web packages via npm.

```sh
sudo apt-get install sbcl cl-yason cl-alexandria cl-trivial-gray-streams cl-hunchentoot cl-who cl-ppcre python3 npm
./scripts/build
./cqlbase import study.db tests/data
./cqlbase ui study.db
```

`build/engine` is the standalone executable. The [ASDF system](../cqlbase.asd) loads only the database engine. Run `./scripts/package` to verify the unpacked executable with an empty program search path, including a CLI write, subscription delivery and restart.

## Benchmarks and optional data

The [benchmark site](https://healthsamurai.github.io/cqlbase/) publishes [recorded comparisons](../bench/dashboard/README.md) separately from the executable. Its [sample download](https://healthsamurai.github.io/cqlbase/sample.ndjson.gz) uses the [short-history generator](../bench/dashboard/wide.py) with 1,000 patients. The benchmark's 1,000-patient Synthea input has different histories. See the [Synthea recipe](../bench/synthea/README.md) to reproduce that data.

To preview the site after building the CLI, run these commands from the repository root.

```sh
npm run site --prefix web
python3 -m http.server 8000 --bind 127.0.0.1 --directory build/site
```

To check both interfaces with Playwright, start the console on a fresh quickstart store, run `(cd web && npx playwright install chromium)` once and use `npm test --prefix web`. Override the two test URLs with `CQLBASE_URL` and `CQLBASE_SITE` if needed.
