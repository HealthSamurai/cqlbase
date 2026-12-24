# Using CQLbase

Run the commands below from the repository root. Follow the [build instructions](../web/README.md#build) to compile the engine. Examples here use the five synthetic patients in `tests/data`.

## Native CQL in Common Lisp

Run `./scripts/build` and use the [CLI](#run-cqlbase) or [ASDF system](#embed-in-sbcl). The CLI, embedded engine and web console compile supported CQL entirely in SBCL. The [CMS130 check](../bench/cms130/README.md#run-the-embedded-engine) uses local helper ELM generated during reference preparation. Query execution requires no JVM.

The lexer and parser read a library, check aliases, definition types and references, then emit ELM in memory. The same resolver handles imported ELM JSON. The native compiler validates **all** definitions. A single unsupported expression rejects the library with a line and column. The supported grammar is intentionally narrow. Use the [clinical](../tests/clinical/Clinical.cql) and [count](../tests/clinical/Counts.cql) libraries as examples. For [collections](../tests/collections/Collections.cql), local expansions and versioned includes, use [full snapshots](#collections-and-local-libraries). User-defined functions, arbitrary FHIR paths and general CQL syntax remain outside the compiler subset. The maximum source length is 65,536 characters, with at most 4,096 tokens, 128 definitions, 64 levels of nesting and 1,024 expanded nodes per expression.

## Run CQLbase

Build on 64-bit little-endian Linux. On Ubuntu 24.04 x86-64, follow the [source build instructions](../web/README.md#build). The resulting `build/engine` runs the core commands directly, including JSON parsing, gzip decoding, external sorting, publication and CQL compilation. It uses the SBCL runtime and operating system file APIs. The `./cqlbase` Bash launcher forwards these commands and adds the optional Common Lisp [source adapters](#other-input-sources).

With the [reference tools](testing.md) and gzip installed, run the integration and compiler comparison tests from the repository root. Tests use gzip to produce independent compressed inputs. The offline test runs the executable with no programs on its search path.

```sh
./scripts/test-engine
sbcl --script tests/compare-cql.lisp
```

To run the example after building, use these commands from the repository root.

```sh
./cqlbase import study.db tests/data
./cqlbase inspect study.db
./cqlbase query study.db examples/Cohort.cql InInitialPopulation
./cqlbase query study.db examples/Cohort.cql InInitialPopulation --count
./cqlbase query study.db examples/Cohort.cql InInitialPopulation --patient Patient/B
```

The first two commands each print `{"patients":5,"observations":5,"codings":7,"skippedOtherTypes":0,"conditions":0}`. Each query starts a new process. Results on stdout are `["A","D"]`, `2` and `false`. Diagnostics go to stderr. Unknown patients, missing definitions and unsupported expressions fail with a nonzero exit.

To separate translation from execution, save the ELM. For example, change both the code and the definition without rebuilding or importing again.

```sh
sed 's/17861-6/718-7/;s/InInitialPopulation/OtherPopulation/' examples/Cohort.cql >build/Other.cql
./cqlbase translate build/Other.cql >build/Other.json
./cqlbase query study.db build/Other.json OtherPopulation
# ["E"]
```

### Local console and durable imports

`./cqlbase ui study.db` opens the [local console](../web/README.md) for a snapshot. To persist live queries, initialize a new [durable directory](#durable-directories) from the original files. The directory must be absent. Both import paths accept NDJSON files, gzip NDJSON files and directories.

```sh
./cqlbase create study.store tests/data
./cqlbase query study.store examples/Cohort.cql InInitialPopulation
./cqlbase ui study.store
```

Use a store path with `inspect`, `query`, `explain` or `get`. The `verify` command works on full snapshot files. To add new resources and update registered views, run `./cqlbase insert study.store batch.ndjson`. Supply a single plain or gzip NDJSON file. The CLI holds the whole batch in memory, commits all inserts together and prints the number inserted. Duplicate IDs fail the batch. See [an end-to-end subscription example](../web/README.md#live-queries).

### Full resource snapshots

By default, `import` writes a compact version 2 snapshot. Choose `import-full` for a version 3 snapshot that also retains every resource, including types outside the query projection. Both accept the same plain and gzip NDJSON sources. Use synthetic data only.

```sh
./build/engine import-full archive.db tests/data
./build/engine get archive.db Observation/a1
./build/engine query archive.db examples/Cohort.cql InInitialPopulation
./build/engine verify archive.db
# {"verifiedResources":10}
```

Every retained resource needs a unique `resourceType/id` pair. Type names start with an uppercase ASCII letter and contain up to 64 ASCII letters or digits. `skippedOtherTypes` counts resources outside the CQL projection, even when retained. Original lines keep their whitespace, Unicode, escapes and decimal spelling. The order of input files and compression do not affect the database bytes.

A [32-byte index entry](../src/resource-index.lisp) per resource records the offset, lengths and CRC-32 checksums. `get` uses binary search and validates the visited index entries, keys and selected JSON. An absent key produces a CLI error. Use `verify` to check the entire snapshot, including order and coverage. It rebuilds every projection in private scratch space and compares all bytes with the pinned file. Allow room for temporary NDJSON, sort files and the rebuilt snapshot. CRC-32 detects accidental damage and provides no authentication. To use `get` or `verify` with data from a version 1 or 2 snapshot, run `import-full` on the original inputs.

### Embed in SBCL

The ASDF system exposes prepared queries, pinned database handles and atomic batches. From a checkout after importing `study.db`, run these forms in SBCL.

```lisp
(require :asdf)
(asdf:load-asd (truename "cqlbase.asd"))
(asdf:load-system "cqlbase")
(let ((q (cqlbase:prepare-query "examples/Cohort.cql" "InInitialPopulation")))
  (cqlbase:with-database (db "study.db")
    (list (cqlbase:query-result-type q)
          (cqlbase:execute-query db q)
          (cqlbase:execute-query db q :count t)
          (cqlbase:execute-query db q :patient "B"))))
;; (:BOOLEAN #("A" "D") 2 NIL)
```

Build a snapshot and access the original JSON directly from Lisp with the same ASDF system.

```lisp
(cqlbase:import-database "archive.db" '("tests/data") :retain t)
(cqlbase:with-database (db "archive.db")
  (assert (= 10 (cqlbase:verify-database db)))
  (cqlbase:get-resource db "Patient/A"))
```

`get-resource` returns the original JSON string or NIL for an absent valid key. `verify-database` accepts a `:scratch` directory. Omit `:retain t` for compact imports.

`prepare-query` accepts either a `.cql` or `.json` file. `prepare-cql` accepts CQL text and returns a prepared query plus the ELM document as a second value. `compile-cql` returns just the ELM document. `prepare-query-json` accepts ELM text in memory. Prepared expressions can be reused across handles. Integer expressions return an equal-tested hash table of IDs to counts or a single integer. A missing ID signals `cqlbase:unknown-patient`. The Lisp API takes a bare ID, while the CLI takes `Patient/id`.

Opening a database indexes the patient IDs, Observation totals and coding group offsets. An indexed point query uses a byte-range binary search within each relevant group and evaluates only that patient's events. Unsupported dates in unrelated patients do not affect a point lookup. A cohort scan still checks the entire group. The CLI opens an indexed handle for point queries, explanations and top-level conjunctions in cohort or count mode. Other indexed population queries stream the snapshot.

Each handle keeps its file open across atomic replacements. Calls on one handle serialize access to the stream. Use independent handles for concurrent work. Outside `with-database`, pair `open-database` with `close-database`. Closing twice is safe. Subsequent execution signals `cqlbase:database-closed`.

### Collections and local libraries

Use `import-full` or `:retain t` for resource lists, projections and included expressions. A compact snapshot has only the indexed fields. For example, from the repository root, run

```sh
./build/engine import-full archive.db tests/data
./build/engine query archive.db tests/collections/Collections.cql ObservationIds --patient Patient/A
# ["a1","a2"]
./build/engine query archive.db tests/collections/Collections.cql AllObservations --patient Patient/C
# []
```

Resources come back in byte order of the stored key. `return all` preserves duplicates and nulls. Plain `return` and `return distinct` keep the first occurrence of each value, including at most one null. A population query returns a map of patient IDs to vectors. A patient with no matches gets an empty vector. A missing patient is an error. Only a Boolean expression can produce a cohort count.

```lisp
(let* ((set (cqlbase:prepare-library "tests/collections/Collections.cql"))
       (query (cqlbase:prepare-definition set "ObservationIds")))
  (cqlbase:with-database (db "archive.db")
    (cqlbase:execute-query-parallel db query :workers 3 :memory-budget (* 256 1024 1024))))
```

- `prepare-library` accepts a CQL or ELM file or a parsed ELM document. Bind additional libraries with `:libraries` and FHIR ValueSets or Bundles with `:value-sets`. Both arguments are lists of local files or parsed documents. `prepare-definition` selects a definition in the root or an included library by `:library` and optional `:version`. The same dependency arguments work with `prepare-cql`, `prepare-query`, `prepare-query-json` and `materialize-cql`. On the CLI repeat `--library FILE` and `--value-set FILE` for `query` or `explain`.
- The [binder](../src/libraries.lisp) checks model and library versions, cycles and missing or ambiguous dependencies. ValueSets need a flat, complete expansion with a matching total. Coding membership requires both system and code. A primitive string code must be unambiguous across systems. No remote downloads occur during binding.
- The [resource evaluator](../src/collections.lisp) scans the retained section for population queries. The first point query builds [in-memory links](../bench/resident/patient-index.md) from patients to rows of its requested types. A new type requires another base scan. Subsequent reads on the same base visit the selected patient, global Medication records, possible invalid links and the edits for the requested types. Newly opened files build their own links. Each supported patient-scoped type uses a specific field with a relative `Patient/id` reference. Unsupported links, including Appointment participants, fail explicitly. Medication is a shared resource used in joins. A full snapshot can answer only for the resource types actually imported. There is no completeness metadata for omitted types.
- [Parallel execution](../bench/resident/parallel.md) requires an explicit worker count and an estimated memory budget in bytes. Budget exhaustion signals `memory-budget-exceeded`. Temporary evaluator allocations and garbage can exceed this estimate. Single-thread execution remains the default. In the 10,000-patient test only two of seven workloads benefited from extra workers.

### Explain a query

Use `explain` with the same arguments as `query`. It reads the snapshot catalog and validates the requested mode and coverage. It does not evaluate events, so an invalid value inside an event can still fail at execution time.

```sh
./cqlbase explain study.db tests/clinical/Predicates.cql RepeatCalcium --count
./cqlbase explain study.db examples/Cohort.cql InInitialPopulation --patient Patient/A
./cqlbase explain study.db examples/Cohort.cql InInitialPopulation --values
```

On the five-patient fixture the first plan scans three postings for `17861-6` and requires two events per patient. The second seeks A in the same group. The third visits all five patients to preserve every value. From Lisp, use `(cqlbase:explain-query db q :count t)` or pass `:patient "A"` or `:values t`. It returns a hash table that the CLI encodes as JSON.

The version 1 plan includes the result type, mode, strategy, patient count, scalar expression and reads. Each `read` number indexes the `reads` array from zero. A posting represents a matching event before filters. An `eventFilter` applies to a single event, with inclusive time bounds in milliseconds since 1900-01-01 UTC.

- A patient query uses `patient-lookup` for totals and constants or `patient-seek` for coded events.
- An existence test or a positive coded count threshold can use a `code-group-scan`. An absent driving code yields `empty-group`. Other required checks still run.
- For a conjunction the [planner](../src/plan.lisp) can start with the smallest required existence group when its posting count is below the population size. It probes unfiltered secondary groups if they have over 64 times as many postings. This ratio is a heuristic. Filtered groups retain their full checks, including unsupported dates outside the candidate set.
- A `population-scan` visits every patient. This preserves patients who have no matching events for negation, disjunction and full result maps.

### Atomic changes from Lisp

Run this example once against a fresh full snapshot of `tests/data`. The two deletions remove both matching Observations for patient A in one commit.

```lisp
(cqlbase:import-database "changes.db" '("tests/data") :retain t)
(let ((q (cqlbase:prepare-query "examples/Cohort.cql" "InInitialPopulation")))
  (cqlbase:with-database (before "changes.db")
    (cqlbase:apply-batch before
      (list (cqlbase:delete-resource "Observation/a1")
            (cqlbase:delete-resource "Observation/a2")))
    (cqlbase:with-database (after "changes.db")
      (list (cqlbase:execute-query before q)
            (cqlbase:execute-query after q)))))
;; (#("A" "D") #("D"))
```

`apply-batch` takes a handle and a nonempty list of changes. It returns the number of changes committed. Use `(insert-resource json)` for a new identity, `(replace-resource "Type/id" json)` to correct an existing resource and `(delete-resource "Type/id")` to remove one. JSON must fit on one NDJSON line. Replacement keeps the same identity. Each key can appear at most once in a batch. Missing targets, duplicate insertions and invalid final references reject the whole batch. A new Observation and its new Patient can appear in either order.

A handle always reads its original generation. Use a fresh handle after committing. Writers prepare snapshots independently, then serialize the last generation check and rename under a short Linux `flock` on the parent directory. Two batches based on the same snapshot cannot both commit. Handle `cqlbase:stale-snapshot` by reopening the database and reassessing the changes. A full import deliberately replaces the file regardless of its prior generation.

A standalone file rewrites every resource and index for each batch. New durable directories use [incremental writes](#incremental-writes-and-compaction) by default. Budget scratch space for temporary NDJSON, external sort and new snapshot. Use a local Linux filesystem and let CQLbase own the files. External in-place edits bypass this protocol. Standalone snapshots provide atomic visibility. For recovery across interruptions, use a durable directory. The web console remains read-only.

### Durable directories

Use the embedded API on a local Linux filesystem that honors file and directory `fsync`, atomic rename and `flock`. Choose a new directory under an existing parent. CQLbase owns the entire directory. Keep standalone snapshot commands away from its internal files.

```lisp
(cqlbase:create-store "study.store" '("tests/data"))
(cqlbase:with-store (before "study.store")
  (cqlbase:apply-batch before (list (cqlbase:delete-resource "Observation/a1")
                                    (cqlbase:delete-resource "Observation/a2")))
  (cqlbase:with-store (after "study.store")
    (list (cqlbase:database-generation before) (cqlbase:verify-database before)
          (cqlbase:database-generation after) (cqlbase:verify-database after))))
;; (0 10 1 8)
```

`open-store` recovers the latest committed generation and pins it. Close it with `close-database`. Existing readers keep their original data until close. `with-live-database (live "study.store" :durable t)` follows batches on that handle. The same stale-writer checks apply. The directory lock serializes opens, writes and the final publication of a segment index. Previously opened readers keep their own generation throughout publication.

### Incremental writes and compaction

New stores keep an immutable v3 base. Each batch adds a journal file with the changed resources and their index additions and removals. A [background worker](../src/compaction.lisp) combines these files into up to 64 [segments](../src/segments.lisp), partitioned by a stable hash of `resourceType/id`. For example, ten successive corrections of one Observation fold into its last version and the index entries needed to replace the original. Only the segment containing that key needs rewriting. The original base stays in place.

- Use `with-live-database` with `:durable t` for repeated updates. It keeps the base catalog and current changes in memory. Reads merge edited code groups with their sorted changes. Untouched groups use the original index. Deleting a Patient checks Condition groups for references.
- At **64 pending layers or 16 MiB**, the engine schedules a worker. It captures a committed generation, merges its history outside the writer lock and briefly takes that lock to publish the index. Newer writes stay in the journal. Compaction preserves pinned readers, live handles, the logical generation, materialized views and feed cursors. The [160-write comparison](../bench/resident/compaction.md) includes the old rollover points.
- `(cqlbase:wait-for-compaction "study.store")` waits for local work and signals any recorded failure. Call it before deleting or moving a store. `(cqlbase:compact-segments "study.store")` also merges a short pending journal on demand and returns the captured generation. This call waits for other compactors. Ordinary writers can continue during the merge.
- If the pending journal has already reached 256 layers or 64 MiB, the next batch signals `cqlbase:compaction-backlog` **before committing**. A single batch can cross the byte threshold. Wait for the worker, address any error such as a full disk and run `compact-segments` before retrying. Other writers can still make a reader stale. One worker per store per process can be active, and a Linux file lock serializes compactors across processes.
- Reopening verifies the full base and reconstructs the changed records, postings and patient totals from the segments and journal. `verify-database` compares the merged result with a fresh import. Memory and reopen cost grow with the number and size of distinct changed records. The journal thresholds do not cap total memory. Querying the underlying base file directly misses later commits.

**Full rebuild and compatibility.** Use `(cqlbase:compact-store "study.store")` only when you want a new full base or a legacy format upgrade. Allow space for temporary NDJSON, external sort, replacement file and data held by old readers. A concurrent commit cancels that full replacement with `stale-snapshot`. On success, reopen writers and live handles. Pinned readers can finish on the old base. An automatic segment merge never invokes this full rebuild.

Standalone v1–v3 files are unchanged. `CQL1` directories keep their full-write protocol until an explicit full rebuild. Use `:incremental nil` with `create-store` for that older mode. The first incremental write to a new or existing `CQL2` directory publishes a `CQL3` journal, retaining any earlier layers until the first segment merge. Upgrade all writers before this transition. Older engines cannot read `CQL3`.

**Commit and recovery.** The [store](../src/store.lisp) uses a physical write-ahead log. A commit references a full base or the newest [layer](../src/delta.lisp). Each layer starts with its parent frame. The body lists sorted inserts, replacements and deletions along with signed index changes.

1. Sync the candidate, rename it to its immutable layer name or inactive base slot, then sync the directory. Durable live writers stage the associated change feed before committing.
2. Append and sync the record body, then append and sync the commit marker. A successful batch guarantees this commit is durable under the filesystem assumptions above. A crash or I/O error near the marker can leave the outcome unknown to the caller. Reopen and check the generation and affected resources before retrying.
3. Sync a new checkpoint containing just the committed record, rename it over the journal and sync the directory. A segment merge separately syncs new files and their names, atomically replaces `segments.bin`, syncs the directory again and only then removes the covered journal files and superseded segments.

`commits.wal` contains one checkpoint and at most one append. Each 48-byte little-endian frame contains the four-byte magic (`CQL1`, `CQL2` or `CQL3`), a 32-bit frame length, 64-bit generation, 64-bit store identity, 64-bit file size field, CRC-32 of the file, CRC-32 of the preceding 36 bytes and eight bytes `COMMIT1!`. Incremental formats use the low 56 bits for length. The high byte holds the base slot plus twice the legacy layer depth. `CQL3` uses generation numbers for file names and sets the depth bits to zero.

The checksummed `segments.bin` records the base frame, the last frame covered by segments, the cumulative number of covered bytes and the generation, length and checksum for each partition. Recovery validates the journal chain back to that exact frame, reconstructs all segment changes as one batch for cross-partition references and replays newer batches in order. A subsequent open can resume interrupted maintenance. CRC-32 detects accidental damage. Treat the directory as trusted.

Run `./scripts/test-engine` to exercise [forced process exits](../tests/store.lisp) during publication, recovery and reclamation, [layer damage](../tests/delta.lisp), [overlapping writers, segment corruption and interrupted merges](../tests/segments.lisp), every truncated second frame and corruption of every frame byte. The [differential test](../tests/incremental-oracle.lisp) compares ordered resource records and CQL results with raw records and fresh imports. These tests use SIGKILL and synthetic files. They do not simulate device failure or physical power loss. An interrupted initial creation can leave an incomplete directory. Keep the original inputs and retry initialization in a fresh directory.

### Materialized CQL views

Keep a named query in memory on a full snapshot. This example starts from five patients, materializes a Boolean result and an integer result, then records a new calcium test for C.

```lisp
(cqlbase:import-database "views.db" '("tests/data") :retain t)
(cqlbase:with-live-database (live "views.db")
  (cqlbase:materialize-query live "calcium"
    (cqlbase:prepare-query "examples/Cohort.cql" "InInitialPopulation"))
  (cqlbase:materialize-query live "tests"
    (cqlbase:prepare-query "tests/clinical/Counts.cql" "CalciumCount"))
  (assert (= 2 (cqlbase:view-result live "calcium" :count t)))
  (multiple-value-bind (size changes touched)
      (cqlbase:apply-batch live
        (list (cqlbase:insert-resource
               "{\"resourceType\":\"Observation\",\"id\":\"c1\",\"status\":\"final\",\"subject\":{\"reference\":\"Patient/C\"},\"code\":{\"coding\":[{\"system\":\"http://loinc.org\",\"code\":\"17861-6\"}]}}")))
    (list size changes touched (cqlbase:view-result live "calcium" :count t))))
;; (1 ((:VIEW "tests" :PATIENT "C" :BEFORE 0 :AFTER 1)
;;     (:VIEW "calcium" :PATIENT "C" :BEFORE NIL :AFTER T)) ("C") 3)
```

- `materialize-query` evaluates a prepared expression once per patient. It returns the population size. Each view holds one scalar value per patient plus a running count of true results.
- `view-result` reads a stored value with `:patient "C"`, a Boolean cohort size with `:count t`, or a copy of the complete map without options.
- `apply-batch` on this handle returns the submitted batch size, a list of changes and the sorted IDs affected. Each changed cell reports its previous and new values. `:absent` denotes a patient inserted or removed, `:null` denotes unknown, NIL is false and zero is a value.
- A batch accounts for both subjects of a moved event. The [view operators](../src/views.lisp) adjust unfiltered indexed Observation counts, Observation and Condition existence and scalar expressions over those reads using old and new postings. Duplicate codings on a single resource contribute once. Plain counts use the previous result. A threshold or existence check can load a count on first use. The handle caches at most 65,536 positive counts across views and discards them on close. The patient table supplies total Observation counts.
- Date and quantity filters still run for affected patients. Retained-resource views skip batches that touch neither Patient nor a retrieved resource type. Otherwise the engine evaluates the affected patients using the retained index. A change to a shared Medication can affect the whole population. A dangling patient link in a type read by a live view rejects the candidate, as does losing all Condition coverage with an indexed Condition view. A failed batch leaves the previous views intact. A reader on the same live handle waits for publication.

**Scope and cost.** View maintenance is incremental. See the [earlier durable write comparison on 1,000 synthetic patients](../bench/resident/incremental.md) for insert, correction, reopen and compaction costs. To reproduce it, run `sbcl --script bench/resident/incremental.lisp archive.db` on Linux. It measures the entire durable commit, including two views and their feed, and verifies byte-identical compacted results. Run `sbcl --script bench/resident/views.lisp archive.db` on a synthetic v3 database with at least one patient without a calcium result to measure the two costs separately. It writes a private copy and checks both views against fresh queries.

Views created with `materialize-query` live only as long as their handle. Use `with-live-database` or pair `open-live-database` with `close-live-database`. Route all updates through that handle. External replacement signals `stale-snapshot` on the next access. Reopen and register session-only views again.

### Recover materialized views

To keep a view across restarts, register its CQL text and definition on a [durable directory](#durable-directories). Run this example once with a fresh directory.

```lisp
(cqlbase:create-store "views.store" '("tests/data"))
(cqlbase:with-live-database (live "views.store" :durable t)
  (cqlbase:materialize-cql live "calcium"
    (uiop:read-file-string "examples/Cohort.cql") "InInitialPopulation")
  (cqlbase:apply-batch live (list (cqlbase:delete-resource "Observation/d1"))))
;; The data commit is durable even if the process exits before checkpointing.
(cqlbase:with-live-database (live "views.store" :durable t)
  (list (cqlbase:view-result live "calcium" :count t)
        (cqlbase:checkpoint-views live)))
;; (1 1) — one match at generation one
```

Registration saves the CQL, definition, dependency versions, store identity, committed generation, snapshot checksum and patient values in a checksummed catalog. It returns the number of patients. `checkpoint-views` writes the current persistent results and returns the generation. Registration and checkpointing sync the new catalog, rename it and sync the directory. A stale catalog writer must reopen before saving.

Each successful batch updates in-memory views. Checkpoint explicitly to reduce restart work. Opening a durable live handle recompiles the saved CQL, then uses its stored rows only when the generation, snapshot checksum and dependency versions agree. If data has advanced, including through an independent writer, the engine recomputes all values once against the newest snapshot and saves a fresh checkpoint. It counts true values from those rows. Corrupt catalogs, a different store identity, an earlier source generation or expressions that can no longer run cause an error. Plain `open-store` still reads the underlying data independently.

The catalog includes copies of the bound helper libraries and ValueSets. Recovery uses these documents without reopening the original dependency files. After an engine semantics upgrade, subscribe again with a fresh cursor. The entire catalog must fit in 64 MiB of UTF-8 JSON. Only patient-local scalar CQL is supported. Time-dependent functions and mutable terminology are unsupported. The [dependency identifier](../src/view-store.lisp) must change with the accepted semantics, FHIR model or terminology implementation. The change feed below uses the same identity.

### Subscribe to CQL changes

The embedded API supports pull-based subscriptions to persistent views. The [local console](../web/README.md#live-queries) uses the same API. For a live subscription, continue the `views.store` example after removing D’s test.

```lisp
(cqlbase:with-live-database (live "views.store" :durable t)
  (multiple-value-bind (rows token count) (cqlbase:subscribe-view live "calcium")
    (assert (and (= count 1) (gethash "A" rows)))
    (cqlbase:apply-batch live (list (cqlbase:delete-resource "Observation/a1")
                                    (cqlbase:delete-resource "Observation/a2")))
    (multiple-value-bind (page next)
        (cqlbase:view-changes "views.store" "calcium" token :limit 1)
      (assert (null (cqlbase:view-changes "views.store" "calcium" next)))
      (first page))))
;; (:GENERATION 2 :BEFORE-COUNT 1 :AFTER-COUNT 0
;;  :CHANGES ((:PATIENT "A" :OPERATION :UPDATE :BEFORE T :AFTER NIL)))
```

- `subscribe-view` captures the patient map, cursor and Boolean count under one lock. For other types the count is NIL. Save the cursor together with the corresponding consumer state.
- `view-changes` reads up to 8 committed batches by default. Choose a limit from 1 to 32. Each entry contains an ordered list of changed patients, including inserts and removals. A change to an existing patient's result is an update. A batch that leaves all results unchanged still advances the generation. Store the returned cursor after processing the entire page. Repeating a cursor replays the same retained changes.
- A live writer stages and syncs each change record before publishing the corresponding data commit. A failed candidate cannot become visible through the cursor. The feed retains 32 generations using 33 slots including the pending write. Each record must fit in 64 MiB. Polling reads whole records under the store lock. Use a smaller page for large batches.
- Use a durable live handle that has loaded the registered views for every write. Ordinary store writers leave a gap. On `cqlbase:cursor-gap` reopen the live handle and subscribe again. This also applies to an expired cursor or a different store, view or dependency version. A damaged record raises a checksum error. Cursors identify positions and provide no authentication.

### Supported subset

- Import accepts directories (immediate `.ndjson` and `.ndjson.gz` children) and explicit files in any order. Each UTF-8 line must contain one JSON resource. A Patient needs an ID. An Observation or Condition needs an ID and a relative `Patient/id` subject. Compact import requires a nonempty `code.coding` array with a system and code in every entry. Full import retains uncoded resources and incomplete Codings. Only complete pairs create index postings. Explicit empty coding arrays are rejected. IDs use the FHIR character set and length limit. System and code values must be nonempty and contain no control characters. Other resource types are counted and skipped by the projection. Full FHIR profile validation is outside the importer.
- Duplicate IDs within a resource type, unresolved patients, an empty population, invalid JSON, broken gzip streams and unsupported shapes in the supported types abort the import. A successful import replaces the entire database by renaming a complete file in the same directory. Allow space beside the database for temporary sort files and the new snapshot. Input is streamed one resource at a time. The [Common Lisp sorter](../src/sort.lisp) uses a 16 MiB buffer budget and merges sorted runs on disk. A single input line can exceed this budget during parsing. The new file has mode 0600. See [atomic changes](#atomic-changes-from-lisp) for writer behavior.
- The snapshot retains every patient and stores sorted patient/Observation ID pairs grouped by system and code. Its directory lists byte offsets and row counts. The engine reads the matching group and visits each matching patient once. An individual query also checks the population, including patients with no observations. Version 2 also records distinct Observation counts and the effective date and quantity for each supported event. Version 1 remains readable for simple Observation code queries. Reimport to run event filters, counts per patient or Condition queries. Indexed Condition queries fail unless the input includes Condition resources.
- The resolver accepts a tested subset of CQFramework 3.29.0 ELM for FHIR 4.0.1. This includes named code retrievals, Boolean existence, negation, conjunction, local definition references, date and quantity predicates and `Count([Observation])`. Unsupported expressions fail. The engine does not expand ValueSets or convert units.

### Patient predicates and missing values

The native compiler and ELM reader check scalar types before execution. Use `and`, `or`, `not`, `is null`, `is not null`, Boolean equality or integer comparisons (`=`, `!=`, `<`, `<=`, `>`, `>=`) at the patient level. Integer literals are nonnegative and at most 2,147,483,647. Event filters inside `where` keep the narrower grammar below. The [predicate library](../tests/clinical/Predicates.cql) shows how the operators compose.

Only a true result enters a Boolean cohort. Use `--values` or `:values t` for one value per patient, including false and null. In Lisp these are NIL and `:null`. Point queries preserve the same distinction. A standalone `null` has type `:null` and returns a map by default. Unknown patients still signal an error even for constant expressions.

```sh
./cqlbase query study.db tests/clinical/Predicates.cql UnknownOrHit --values
# {"A":true,"B":null,"C":null,"D":true,"E":null}
./cqlbase query study.db tests/clinical/Predicates.cql Either
# ["A","C","D"]
```

`UnknownOrHit` combines null with calcium test membership using `or`. True determines the result. For the other patients it remains unknown. With `and`, false determines the result. A count of zero is a known integer. The [differential test](../tests/clinical/predicates.cjs) uses CQFramework translation and cql-execution as an independent control.

### Clinical queries

Run `node tests/clinical/check.cjs` after the engine tests. The [clinical CQL library](../tests/clinical/Clinical.cql) uses FHIRHelpers 4.0.1. The test compares every individual and population answer with cql-execution on both the original five patients and a separate 12-patient synthetic fixture. It generates that fixture locally, deletes the input and reopens the database.

```sh
./cqlbase translate tests/clinical/Clinical.cql >build/Clinical.json
./cqlbase query study.db build/Clinical.json ObservationCount
# {"A":2,"B":1,"C":0,"D":1,"E":1}
./cqlbase query study.db build/Clinical.json ObservationCount --patient Patient/C
# 0
./cqlbase query study.db build/Clinical.json NoCalcium
# ["B","C","E"]
```

A Boolean expression gives matching IDs by default, a cohort size with `--count` or a Boolean with `--patient`. An integer expression gives a JSON object keyed by patient ID or the integer for one known patient. An unknown patient is an error. Applying `--count` to an integer expression fails.

The [repeat-test examples](../tests/clinical/Counts.cql) count distinct Observations per patient. A second matching Coding within one resource contributes nothing extra. Count accepts the same code, date and quantity filters as Observation existence queries. Compare the count to a nonnegative Integer with `>=` to select patients. Patients without matching tests have count zero.

```bash
./cqlbase translate tests/clinical/Counts.cql >build/Counts.json
./cqlbase query study.db build/Counts.json CalciumCount
# {"A":2,"D":1,"B":0,"C":0,"E":0}
./cqlbase query study.db build/Counts.json RepeatCalcium
# ["A"]
./cqlbase query study.db build/Counts.json RepeatCalcium --count
# 1
```

The fixture uses ICD-10-CM E11.9 and LOINC 17861-6. Its measurement period includes both ends of 2026 UTC at millisecond precision. Event filters support full `effectiveDateTime` with seconds, a mandatory timezone and up to three fractional digits. Other effective types and partial dates are unsupported. Missing dates and quantities are unknown inside the filter and cannot satisfy it. HighResult requires a value of at least 10.0, the explicit UCUM system and code `mg/dL`, all on one event within the period. It checks the numeric value as a double with unqualified values at ordinary lab precision. A different unit is excluded. No UCUM conversion is performed.

The evaluator checks event conditions in order. A false left operand of `and` can skip the right operand. A date-only query does not validate quantity fields. A numeric comparison rejects a nonnumeric or qualified value when it evaluates that field.

### Other input sources

The optional SBCL adapters produce compact snapshots. See [FHIR search and Parquet](../scripts/sources/README.md) for system libraries, paginated HTTP import, the resource string column format, and the four-source comparison. FHIR search defaults to Patient and Observation. Pass `--types Patient,Observation,Condition` for diagnosis queries.
