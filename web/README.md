# CQLbase playground

The [local console](http://127.0.0.1:8080/) runs on Linux. Follow the [build instructions](#build) below. Use synthetic data only. There is no login or connection to a clinical service. Live Change gives each browser session its own temporary database for writes.

## Try it

Use **Query**, **Benchmarks** and **Live Change** to switch sections in the same tab. On narrow screens the navigation moves to the top. In **Query**, the dataset totals stay below the navigation at any width. Open **Examples** above the editor to pick a query. When you switch sections, the browser keeps your query and dataset in this tab’s session storage. Select **Query** to resume editing. A direct link still opens the shared example.

Opening the console, choosing an example or following a benchmark link loads CQL into the editor. Choose **Run query** or press Ctrl/⌘ + Enter in the editor to execute it. Switching examples clears previous results and replaces unsaved edits. Examples on the same dataset switch locally. Examples that need diagnoses open the Clinical cases dataset.

1. Run **Calcium test** on **Synthea**. It finds 129 of 1,000 patients. Replace `17861-6` with `14804-9` and press **Run query** or Ctrl/⌘ + Enter. The result is 11.
2. Select **Five patients** and run the example again. The calcium query matches A and D. Choose **All patients** to see the three false values. **Observation count** returns 2, 1, 0, 1, 1. Click a name for an individual evaluation against the snapshot.
3. Choose **Diabetes care gap** and click **Run query**. It switches to **Clinical cases**, the dataset with diagnoses. B, C, G and H match. Test the numeric and date predicates on one Observation with **High calcium**.
4. Search by patient ID or name. The **Plan** tab shows the [access paths](../docs/usage.md#explain-a-query), counts before filtering and predicates used by the engine. The table requests values for every patient so switching display filters can reveal false and unknown results. The **ELM** tab shows the last successfully translated library.
5. Open [**Benchmarks**](http://127.0.0.1:8080/assets/benchmarks.html). Use **Patients** to select a dataset. **Compare** switches all its tests between warm time, cold time and peak memory. Warm time is the median of calls two and three for each test. Cold time is the first execution with uncontrolled file caches. All five sizes show eight population queries and the same eight predicates for one patient. Select a test to inspect its query, versions, timings and ratios to CQLbase. **Methodology** in the test dialog includes the input and answer digests. **Try in console** opens the expression for the 1,000-patient Synthea snapshot. Click **Run query** to evaluate it. The console timer includes all patient values, so it differs from the benchmark.

The editor expects the supplied three-line header, Patient context and a final definition named `Result`. It supports the [engine subset](../docs/usage.md#supported-subset). Use the examples as starting points. Try `define Result: null or Count([Observation]) > 1` on Five patients. Only A matches. Select All patients to see the other four nulls. The table and patient detail distinguish null, false and zero. The clock measures the engine read and evaluation, excluding translation, networking, label lookup and HTML rendering. It is an interactive indicator, not a benchmark.

### CQL and ClickHouse SQL

Select [CQL vs SQL](http://127.0.0.1:8080/assets/clickhouse.html) on Benchmarks to see both queries, their warm times and the number of matching patients. The same link appears in the million-patient **Weight ≥ 90 kg in 2025** population test. This [separate experiment](../bench/dashboard/weight/README.md) compares a prepared CQL query with handwritten SQL in embedded ClickHouse. Both return all matching IDs. **Open CQL in console** loads the same rule for an interactive count.

## Live population queries

Open [Weight distribution](http://127.0.0.1:8080/?dataset=million&example=distribution) and click **Run query**. The optional **Population** snapshot is the same synthetic stress dataset used in the one-million-patient benchmark. It contains 8,910,746 Observations and no Conditions. The separate **Clinical cases** dataset has 12 patients and includes diagnoses.

The CQL counts qualifying measurements per patient. The console groups those counts into 0, 1, 2, 3, 4 and 5 or more. At 90 kg in 2025, 1,024,273 observations qualify across 620,260 patients. Edit `90.0` to `91.0` and run again to see 537,172 observations across 406,626 patients. The console reads matching events in patient order. It updates the histogram as it finishes each patient and derives the zero bucket from the population size. The displayed time includes the scan and grouping. It excludes compilation, transfer and rendering.

[Repeated high weight](http://127.0.0.1:8080/?dataset=million&example=repeat-weight) ends in `>= 2` and counts 275,360 patients. Edit it to `>= 3` for 95,927. This Boolean query uses the engine's count mode, which can count a patient once when a scan reaches the threshold. Compare the **Plan** tab with [Rare code](http://127.0.0.1:8080/?dataset=million&example=rare-code). The indexed groups contain 8,000,399 and 10,000 rows respectively.

Population mode accepts one Observation read using `exists`, `Count` or `Count(…) >= N` with a positive integer threshold. It returns aggregates only. Choose a smaller dataset for individual results. The live console uses a separate CPU allocation from the recorded benchmark and returns a different result shape. Use [Benchmarks](http://127.0.0.1:8080/assets/benchmarks.html?size=1000000) to compare complete lists of patient IDs across products.

## Live Change

Open [Live Change](http://127.0.0.1:8080/live) to watch a cohort in a private, writable sandbox. Its data is separate from the read-only snapshots in **Query**. Each session starts with three synthetic patients. A and C have a calcium test and B has a diabetes diagnosis. The default rule is the [calcium example](examples/calcium.cql).

Select **Edit query** and choose an example or type a Boolean CQL expression such as `Count([Observation]) >= 2`. The editor supplies the FHIR R4 library, Patient context, LOINC and ICD-10-CM (`ICD`). **Apply query** shows the current matches. Changing the rule keeps saved FHIR resources and starts a fresh chart and change log at G0. A rejected rule leaves the previous subscription running. Unsaved JSON stays in the editor and does not affect the results.

Try this with the default rule and synthetic data only.

1. In `Observation/test`, replace `Patient/C` with `Patient/B`. Clicking the blue **Patient/B** shortcut prepares this edit. Choose **Save changes** or press Ctrl/⌘ + Enter to commit it.
2. B enters and C leaves. The line remains level at two patients. Expand G1 under **Changes** to see the stored JSON before and after the correction.
3. Choose **New resource**. Use the template menu to create a Patient, Observation or Condition. Give it a unique id. To bring C back into the cohort, create a calcium Observation referencing `Patient/C`. Saving a Condition records a commit and leaves this calcium predicate unchanged.
4. Select a saved resource and choose **Delete**. To delete a patient, first move or delete the resources referencing it. Keep at least one patient. **Reset** restores the initial query and data and clears this session’s history after confirmation.

The editor accepts one JSON object. Keep the type and id fixed on an update. Observations require a valid status and a code object. Observation and Condition subjects must reference an existing relative `Patient/id`. The app checks these fields and the storage format. It does not validate full FHIR profiles.

The [session registry](live-sessions.lisp) keeps at most 32 separate stores. Tabs in the same browser profile share the cookie, database and history. Reload to see changes from another tab. A stale revision cannot overwrite newer work. Use a separate browser profile to start an independent session. A link contains no session identifier. Reloading preserves a session until 20 minutes idle, two hours total, or a service restart. Cleanup runs every minute and on capacity pressure. An active request keeps its store until it finishes. The systemd service uses a private temporary directory. When running manually, use a dedicated temporary directory and remove it after shutdown.

Each session allows 24 resources, 32 commits between resets, up to 16 nested objects or arrays and 4 KiB per resource including editor formatting. The proxy also limits the encoded form to 16 KiB. Four live requests may run at once. These limits suit a disposable demo. Anyone with access to the browser session can see or change its synthetic data.

`GET /live` renders the dashboard or a bootstrap page. HTMX starts the session with a same-origin `POST /live`. The public host sets an HttpOnly, Secure, SameSite=Strict cookie. Later writes require the session, a per-session form token and the current revision. [The handler](live-http.lisp) accepts no file paths. A missing or foreign token returns 403, a stale revision returns 409 and a full registry returns 503. Validation errors preserve the draft without committing. The [store adapter](live-data.lisp) uses `create-store`, `materialize-cql` and `subscribe-view`. After each `apply-batch` it reads `view-changes` with the last cursor and verifies membership against the view. Refresh after an interrupted response to read the latest commit.

## Architecture

The [benchmark page](../bench/dashboard/README.md) serves checked static data. Every product column names its interface. CQLbase and FHIR4DS run prepared queries. Blaze and Aidbox include loopback HTTP. All four run on the same VM with one CPU, a 3,584 MiB limit and no swap. A peak spans all calls in one group of eight tests. Check the call count before comparing peaks. Aidbox includes PostgreSQL and uses sampled combined PSS. Other products show peak RSS. Pending marks a run awaiting verification. An explicit error or wrong answer replaces an invalid time. A single-patient result refers to the first Patient in the chosen dataset. **Try in console** runs the selected predicate on the sandbox population after you click **Run query**. This requires the optional Synthea snapshot.

SBCL serves HTML through Hunchentoot and CL-WHO. HTMX requests the result, filtered rows and patient detail. The small browser script handles editing, highlighting, keyboard shortcuts, copy and dialogs. Health Samurai's Aidbox UI supplies the [design tokens](tokens.css). Inter, JetBrains Mono and Lucide are served locally. No React runtime or frontend build framework is used.

Live Change subscribes to the selected CQL cohort. Changing the rule builds a new view from the session’s current resources and switches to it after the initial subscription succeeds. After a write it reads the [committed changes](../docs/usage.md#subscribe-to-cql-changes) from the last saved cursor and updates the patient list and history.

The native Common Lisp compiler prepares the examples on startup. It also compiles edits in memory and keeps the last 24 custom translations in a shared cache. Keep private information out of queries, including comments. Each dataset has a pinned read-only handle. Opening patient details uses a direct indexed query. Patient names, birth dates and genders come from a verified companion file. The details are in [DATA.md](DATA.md).

## Build

On Ubuntu 24.04, install the [CLI prerequisites](../README.md#quickstart), Python 3, Node.js with npm and Caddy. Run these commands as an ordinary user from the repository root. They build the console with two small synthetic datasets.

```bash
sudo apt-get install cl-hunchentoot cl-who cl-ppcre
./scripts/build
npm ci --prefix web --ignore-scripts --no-audit --no-fund
npm run build --prefix web
./web/prepare build/demo
CQLBASE_DATA=build/demo sbcl --script web/start.lisp
```

In another terminal at the repository root, start the proxy and open [the console](http://127.0.0.1:8080/) or [the benchmark matrix](http://127.0.0.1:8080/assets/benchmarks.html). Both listeners bind to loopback by default. Stop each process with Ctrl+C.

```sh
CQLBASE_ASSETS="$PWD/web/public" caddy run --config web/Caddyfile
```

For the full set of examples, supply the [verified Synthea directory](../bench/synthea/README.md) as the final argument to `./web/prepare build/demo /path/to/synthea-1000/input`. Use a fresh output directory when changing datasets.

To enable **Population**, create the [one-million-patient input](../bench/dashboard/README.md#reproduce-a-population-run) and import the same two verified NDJSON files with `./cqlbase import build/demo/million.db /path/to/wide-1000000/input` before running `./web/stage`. The console opens this optional compact snapshot read-only, checks its patient count, and needs no names file. Without it, the Population dataset option and its browser checks are omitted.

The runtime needs no JDK, JAR files or Maven classpath. The first SBCL start compiles system libraries. Port 8791 serves the HTML handlers. Caddy serves the assets and proxies application requests.

## Dedicated VM

The supplied files assume a dedicated host with two available CPUs numbered 0 and 1, a systemd cgroup hierarchy, and an unused `/opt/cqlbase-demo` installation path. Use the distribution Caddy package. Preserve any pre-existing Caddy configuration. For a dedicated public demo, set `CQLBASE_HOST` to a DNS name you control and `CQLBASE_BIND` to the intended interface address in the Caddy service environment before starting the proxy. The [Caddyfile](Caddyfile) defaults to loopback. The address must resolve to the server and ports 80 and 443 must be reachable for [Caddy HTTPS](https://caddyserver.com/docs/automatic-https).

```bash
./web/stage build/release
sudo apt-get install caddy
sudo useradd --system --home-dir /var/lib/cql-demo --shell /usr/sbin/nologin cql-demo
sudo cp -R build/release /opt/cqlbase-demo
sudo chown -R root:root /opt/cqlbase-demo
sudo chmod -R a+rX,go-w /opt/cqlbase-demo
sudo install -m 644 web/cqlbase-demo.service /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable --now cqlbase-demo
# Wait for the first compilation and verify loopback before publishing.
curl -fsS http://127.0.0.1:8791/ -o /dev/null
sudo caddy validate --config "$PWD/web/Caddyfile"
sudo install -m 644 web/Caddyfile /etc/caddy/Caddyfile
sudo systemctl enable caddy
sudo systemctl restart caddy
```

The Caddy admin endpoint is disabled, so use restart for configuration changes. The proxy exposes a static assets directory, GET/HEAD on the root and `/live`, and form POSTs on `/live`, `/query`, `/rows` and `/patient`. It has a 16 KiB request body limit. The HTML service listens only on loopback and uses a separate account, a read-only application tree, a private temporary directory, loopback-only IP traffic and no access to the shared project workspace. The systemd unit limits memory to 1,280 MiB with no swap, CPU to 150% and tasks to 96. The service admits up to four concurrent requests for query execution. Reads on one snapshot handle are serialized. The source limit is 4,096 characters, with at most four definitions and a fixed FHIRHelpers include. These controls are for a temporary synthetic demo. There is no production clinical access control.

## Verification and shutdown

From the repository root with the full dataset, run the browser checks against the local proxy. Use a separate machine with Chromium for the UI tests if the VM is busy.

```bash
(cd web && npx playwright install chromium)
# For a separate deployment, set CQLBASE_URL to its verified HTTPS origin.
npm test --prefix web
node web/live-test.cjs
```

After building the web assets on Linux, run `web/test-live-sessions` and `web/test-live-data` from the repository root as an ordinary user. These checks cover expiry, concurrent requests, capacity, rollback, cursor recovery, exact decimal text and reset. The browser test creates two isolated synthetic sessions and exercises writes, request forgery protections, stale tabs, mobile layouts and the version history.

The console checks cover the real query and translation path, plan, ELM, individual results, filters, pagination, invalid queries, unavailable diagnosis data, a mobile viewport and public route boundaries. The test expects the unmodified synthetic datasets. It sends no real clinical information.

To retire this dedicated demo, disable both services before releasing the address and remove any links to it. Save any benchmark results you need before deleting the VM.

```sh
sudo systemctl disable --now caddy cqlbase-demo
```
