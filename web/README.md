# CQLbase playground

The [temporary public console](https://cqlbase.5-222-102-166.sslip.io/) runs on a disposable research VM. The address is valid only while this project controls that VM. Use synthetic data only. There is no login or connection to a clinical service. Only the Live Playground accepts writes, inside temporary per-browser stores.

## Try it

1. Open **Calcium test** on **Synthea**. It finds 129 of 1,000 patients. Replace `17861-6` with `14804-9` and press **Run query** or Ctrl/⌘ + Enter. The result is 11.
2. Select **Five patients** to reload the example. The calcium query matches A and D. Choose **All patients** to see the three false values. **Observation count** returns 2, 1, 0, 1, 1. Click a name for an individual evaluation against the snapshot.
3. Choose **Diabetes care gap**. It switches to **Clinical cases**, the dataset with diagnoses. B, C, G and H match. Test the numeric and date predicates on one Observation with **High calcium**.
4. Search by patient ID or name. **Export CSV** includes all filtered rows across pages. The **Plan** tab shows the [access paths](../README.md#explain-a-query), counts before filtering and predicates used by the engine. The table requests values for every patient so switching display filters can reveal false and unknown results. The **ELM** tab shows the last successfully translated library. Selecting a dataset or example replaces edits.
5. Open [Change feed](https://cqlbase.5-222-102-166.sslip.io/?replay=3) in a separate tab. Choose an event or use the arrow keys to inspect membership and the original FHIR JSON. The correction moves one test from C to B in one commit. Two patients still qualify. Select **Restart** to play from the beginning or **Play** to continue. Pause at any time and share the current URL.
6. Open [**Benchmarks**](https://cqlbase.5-222-102-166.sslip.io/assets/benchmarks.html). Use **Patients** to select a dataset. **Compare** switches all its tests between warm time, cold time and peak memory. Warm time is the median after warmup. Cold time is the first execution with uncontrolled file caches. The default 100,000-patient export includes both HTTP searches and prepared population queries. Select a test to inspect its query, versions, timings and ratios to CQLbase. **Methodology** in the test dialog includes the input and answer digests. **Raw data** downloads aggregate JSON. **Try in console** runs the expression on the console's 1,000-patient Synthea snapshot using the sandbox library and definition names. The console timer includes all patient values, so it differs from the benchmark.

The editor expects the supplied three-line header, Patient context and a final definition named `Result`. It supports the [engine subset](../README.md#supported-subset). Use the examples as starting points. Try `define Result: null or Count([Observation]) > 1` on Five patients. Only A matches. Select All patients to see the other four nulls. The table, patient detail and CSV distinguish null, false and zero. The clock measures the engine read and evaluation, excluding translation, networking, label lookup and HTML rendering. It is an interactive indicator, not a benchmark.

## Live Playground

Open [Live Playground](https://cqlbase.5-222-102-166.sslip.io/live) from the sidebar or the replay page. Use only synthetic JSON. Each browser session starts with three patients, A, B and C. A and C have a calcium test. The saved CQL predicate is [the calcium example](examples/calcium.cql). The editor changes the data underlying that predicate.

1. In `Observation/test`, replace `Patient/C` with `Patient/B`. Clicking the blue **Patient/B** shortcut prepares this edit. Choose **Save changes** or press Ctrl/⌘ + Enter to commit it.
2. B enters and C leaves. The line remains level at two patients. Expand G1 under **Change feed** to see the stored JSON before and after the correction.
3. Choose **New resource**. Use the template menu to create a Patient, Observation or Condition. Give it a unique id. To bring C back into the cohort, create a calcium Observation referencing `Patient/C`. Saving a Condition records a commit and leaves this calcium predicate unchanged.
4. Select a saved resource and choose **Delete**. To delete a patient, first move or delete the resources referencing it. Keep at least one patient. **Reset** replaces the database and clears this session’s history after confirmation.

The editor accepts one JSON object. Keep the type and id fixed on an update. Observations require a valid status and a code object. Observation and Condition subjects must reference an existing relative `Patient/id`. The app checks these fields and the storage format. It does not validate full FHIR profiles.

The [session registry](live-sessions.lisp) keeps at most 32 separate stores. Tabs in the same browser profile share the cookie, database and history. Reload to see changes from another tab. A stale revision cannot overwrite newer work. Use a separate browser profile to start an independent session. A link contains no session identifier. Reloading preserves a session until 20 minutes idle, two hours total, or a service restart. Cleanup runs every minute and on capacity pressure. An active request keeps its store until it finishes. The systemd service uses a private temporary directory. When running manually, use a dedicated temporary directory and remove it after shutdown.

Each session allows 24 resources, 32 commits between resets, up to 16 nested objects or arrays and 4 KiB per resource including editor formatting. The proxy also limits the encoded form to 16 KiB. Four live requests may run at once. These limits suit a disposable demo. Anyone with access to the browser session can see or change its synthetic data.

`GET /live` renders the dashboard or a bootstrap page. HTMX starts the session with a same-origin `POST /live`. The public host sets an HttpOnly, Secure, SameSite=Strict cookie. Later writes require the session, a per-session form token and the current revision. [The handler](live-http.lisp) accepts no file paths. A missing or foreign token returns 403, a stale revision returns 409 and a full registry returns 503. Validation errors preserve the draft without committing. The [store adapter](live-data.lisp) uses `create-store`, `materialize-cql` and `subscribe-view`. After each `apply-batch` it reads `view-changes` with the last cursor and verifies membership against the view. Refresh after an interrupted response to read the latest commit.

## Architecture

The [benchmark page](../bench/dashboard/README.md) uses local static assets. Compare times within a row. N/A marks a different interface in this deployment. A dash means no measurement. **Incomplete** means the worker hit a resource limit. A cell spanning eight tests shows the peak RSS for their shared worker. Blaze CQL measures a separate server process for each test. HTTP search timings have no corresponding memory measurement. Database size remains available in the population test dialog. **Population** covers up to one million patients. **FHIR search** includes every response page from Aidbox, Blaze and a benchmark-only CQLbase adapter on [two exports](../bench/dashboard/servers.md). **Try equivalent CQL** opens the corresponding predicate in the console. Select [**Blaze CQL**](https://cqlbase.5-222-102-166.sslip.io/assets/benchmarks.html?size=100000&stat=time&mode=blaze&case=original) for measure evaluation with List retrieval on 1,000 or 100,000 patients. The 5,000-patient export includes single-patient lookups. The build verifies and packages the samples. Serving this page requires no RocksDB, FHIR4DS, Aidbox or Blaze installation. On a fixture-only deployment the console has no Synthea dataset for replaying a query.

SBCL serves HTML through Hunchentoot and CL-WHO. HTMX requests the result, filtered rows and patient detail. The small browser script handles editing, highlighting, keyboard shortcuts, copy and dialogs. Health Samurai's Aidbox UI supplies the [design tokens](tokens.css). Inter, JetBrains Mono and Lucide are served locally. No React runtime or frontend build framework is used.

At startup SBCL subscribes to a real CQL view in a temporary store, commits four synthetic updates and records the resources before and after each commit. It replays one cursor page at a time and checks membership against the live view before removing the store. A visitor can only replay this recorded sequence. Each `GET /?replay=0` through `4` returns a standalone page. HTMX requests receive just the selected generation. The replay never writes to the live sessions. See the [embedded subscription API](../README.md#subscribe-to-cql-changes) for live use.

The native Common Lisp compiler prepares the examples on startup. It also compiles edits in memory and keeps the last 24 custom translations in a shared cache. Keep private information out of queries, including comments. Each dataset has a pinned read-only handle. Opening patient details uses a direct indexed query. CSV exports use synthetic IDs and result values only. Patient names, birth dates and genders come from a verified companion file. The details are in [DATA.md](DATA.md).

## Build

On Ubuntu 24.04 x86-64, install the [CLI prerequisites](../README.md#run-cqlbase), Python 3.12 and these additional packages. Run as the project user from the repository root. The optional final argument to `web/prepare` is the [verified Synthea input](../bench/synthea/README.md). Omit it for just the two small fixtures. Use a fresh output directory when changing the datasets.

```bash
sudo apt-get install cl-hunchentoot cl-who cl-ppcre
./scripts/build
npm ci --prefix web --ignore-scripts --no-audit --no-fund
npm run build --prefix web
./web/prepare build/demo /path/to/synthea-1000/input
./web/stage build/release
```

The runtime needs no JDK, JAR files or Maven classpath. The first SBCL start compiles system libraries. To check the application on loopback without installing a service, run `cd build/release && CQLBASE_DATA=build/demo sbcl --script web/start.lisp`. Port 8791 serves the HTML handlers. Caddy serves the assets and is required for the complete console.

## Dedicated VM

The supplied files assume a dedicated host with two available CPUs numbered 0 and 1, a systemd cgroup hierarchy, and an unused `/opt/cqlbase-demo` installation path. Use the distribution Caddy package. Preserve any pre-existing Caddy configuration. The [Caddyfile](Caddyfile) is for this disposable host only. Replace its example hostname with a DNS name you control before use on another host. The address must resolve to the server and ports 80 and 443 must be reachable for [Caddy HTTPS](https://caddyserver.com/docs/automatic-https).

```bash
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

The Caddy admin endpoint is disabled, so use restart for configuration changes. The proxy exposes a static assets directory, GET/HEAD on the root and `/live`, and form POSTs on `/live`, `/query`, `/rows`, `/patient` and `/export`. It has a 16 KiB request body limit. The HTML service listens only on loopback and uses a separate account, a read-only application tree, a private temporary directory, loopback-only IP traffic and no access to the shared project workspace. The agent discussion viewer is separate. The systemd unit limits memory to 1,280 MiB with no swap, CPU to 150% and tasks to 96. The service admits up to four concurrent requests for query execution. Reads on one snapshot handle are serialized. The source limit is 4,096 characters, with at most four definitions and a fixed FHIRHelpers include. These controls are for a temporary synthetic demo. There is no production clinical access control.

## Verification and shutdown

From the repository root with the full dataset, run the browser checks against the public URL. Use a separate machine with Chromium for the UI tests if the VM is busy.

```bash
(cd web && npx playwright install chromium)
export CQLBASE_URL=https://cqlbase.5-222-102-166.sslip.io
npm test --prefix web
node web/live-test.cjs
```

On Linux run `web/test-live-sessions` and `web/test-live-data` from the repository root as an ordinary user. These checks cover expiry, concurrent requests, capacity, rollback, cursor recovery, exact decimal text and reset. The browser test creates two isolated synthetic sessions and exercises writes, request forgery protections, stale tabs, mobile layouts and the version history.

The console checks cover the real query and translation path, plan, change replay, ELM, individual results, filters, pagination, CSV, invalid queries, unavailable diagnosis data, a mobile viewport and public route boundaries. The test expects the unmodified synthetic datasets. It sends no real clinical information.

To retire this dedicated demo, disable both services before releasing the address and remove any links to it. Copy results and discussions you need before deleting the VM.

```sh
sudo systemctl disable --now caddy cqlbase-demo
```
