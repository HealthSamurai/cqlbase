# CQLbase

CQLbase is a research project building a general-purpose, embeddable FHIR-native database with Clinical Quality Language (CQL) as its primary query language.

The design goal is to preserve any valid CQL result type. Boolean cohort membership is the first use case. For example, `exists [Observation]` answers whether a patient has any observations, while [`Count([Observation])`](https://github.com/HealthSamurai/hackathon2026-cqlbase/issues/45) returns the number of observations for that patient. A patient with no observations gets `false` for the first expression and the integer `0` for the second.

The first reference workflow uses five synthetic patients. Run it below or follow the [independent FHIR4DS check](bench/fhir4ds/README.md). These examples cover a subset of CQL.

The [first paired benchmark](bench/results/README.md) compares CQLbase and FHIR4DS on 1,000 synthetic patients, including import cost, peak memory and the difference between source CQL and previously translated queries.

The [5,000-patient run](bench/results/scale.md) also checks an integer result for every patient on a newer engine build. Separate runs cover [memory limits](bench/results/limits.md) and [clinical filters](bench/results/clinical.md). Each report identifies the exact engine revision tested.

## Interactive console

Open the [temporary CQLbase playground](https://cqlbase.5-222-102-166.sslip.io/) while the research VM is active. It runs the Common Lisp engine on read-only synthetic snapshots. Edit the calcium example, run it, inspect the ELM or download filtered results. Use synthetic inputs only. See [the HTMX console guide](web/README.md) for deployment, limits and tests.

## Native CQL in Common Lisp

Run `./scripts/build` and use the [CLI](#run-cqlbase) or [ASDF system](#embed-in-sbcl). The CLI, embedded engine and web console compile supported CQL entirely in SBCL. Java, Maven and Node are only needed for independent checks and research tools. The [kernel roadmap](https://github.com/HealthSamurai/hackathon2026-cqlbase/issues/58) tracks remaining work.

The lexer and parser read a library, check aliases, definition types and references, then emit ELM in memory. The same resolver handles imported ELM JSON. The native compiler validates **all** definitions. A single unsupported expression rejects the library with a line and column. The supported grammar is intentionally narrow. Use the [clinical](tests/clinical/Clinical.cql) and [count](tests/clinical/Counts.cql) libraries as examples. Unsupported forms include `or`, general lists, functions, ValueSets and arbitrary includes. The maximum source length is 65,536 characters, with at most 4,096 tokens, 128 definitions, 64 levels of nesting and 1,024 expanded nodes per expression.

## Run the reference test

Run these commands from the repository root. The first run downloads dependencies from Maven Central and npm.

```sh
npm ci --ignore-scripts --no-audit --no-fund
./scripts/translate
npm test
```

We tested this setup on Ubuntu 24.04 x86-64 with JDK 21, Maven 3.8.7, Node.js 24, npm, jq, unzip, and Bash.

This independent translation script uses CQFramework 3.29.0 and extracts FHIRHelpers 4.0.1 from the matching `quick` package. It writes the Expression Logical Model (ELM) JSON files and the local Java classpath to `build/`.

The test builds one FHIR Bundle per patient, runs the query with `cql-execution` and `cql-exec-fhir`, and compares each result with [the expected answers](tests/expected.json). Once the ELM files are ready, you can rerun `npm test` without starting Java.

## Expected results

The [query](examples/Cohort.cql) selects patients who have at least one Observation with `system` set to `http://loinc.org` and `code` set to `17861-6` in the same Coding. Only **A and D** qualify.

| Patient | Observation data | `InInitialPopulation` |
| --- | --- | --- |
| A | Two Observations match. Count the patient once. | `true` |
| B | The code matches, but the coding system differs. | `false` |
| C | The patient has no Observations. | `false` |
| D | The second Coding contains the matching pair. | `true` |
| E | The system and code match in separate Coding entries. | `false` |

For a second check, replace `17861-6` with `718-7` in a copy of the CQL library. With the same data, only **E** should qualify.

## Run CQLbase

The engine runs on Linux x86-64. For the CLI, install SBCL, Yason, Jansson, gzip and GNU coreutils. On Ubuntu 24.04, run `sudo apt-get install sbcl cl-yason libjansson4 gzip coreutils`. If the reference tools are available, run the integration and compiler comparison tests from the repository root.

```sh
./scripts/test-engine
sbcl --script tests/compare-cql.lisp
```

For a standalone build, run `./scripts/build`. This writes `build/engine`. Run these commands from the repository root.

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

### Embed in SBCL

The ASDF system exposes prepared queries and read-only database handles. From a checkout after importing `study.db`, run these forms in SBCL.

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

`prepare-query` accepts either a `.cql` or `.json` file. `prepare-cql` accepts CQL text and returns a prepared query plus the ELM document as a second value. `compile-cql` returns just the ELM document. `prepare-query-json` accepts ELM text in memory. Prepared expressions can be reused across handles. Integer expressions return an equal-tested hash table of IDs to counts or a single integer. A missing ID signals `cqlbase:unknown-patient`. The Lisp API takes a bare ID, while the CLI takes `Patient/id`.

Opening a database indexes the patient IDs, Observation totals and coding group offsets. A point query uses a byte-range binary search within each relevant group and evaluates only that patient's events. Unsupported dates in unrelated patients do not affect a point lookup. A cohort scan still checks the entire group. The one-shot CLI streams population queries without building the extra indexes.

Each handle keeps its file open across atomic replacements. Calls on one handle serialize access to the stream. Use independent handles for concurrent work. Outside `with-database`, pair `open-database` with `close-database`. Closing twice is safe. Subsequent execution signals `cqlbase:database-closed`.

### Supported subset

- Import accepts directories (immediate `.ndjson` and `.ndjson.gz` children) and explicit files in any order. Each UTF-8 line must contain one JSON resource. A Patient needs an ID. An Observation or Condition needs an ID, a relative `Patient/id` subject and a nonempty `code.coding` array with a system and code in every entry. IDs use the FHIR character set and length limit. System and code values must be nonempty and contain no control characters. Other resource types are counted and skipped. This is a projection for code queries, without full FHIR validation or resource round trips.
- Duplicate IDs within a resource type, unresolved patients, an empty population, invalid JSON, broken gzip streams and unsupported shapes in the supported types abort the import. A successful import replaces the entire database by renaming a complete file in the same directory. Allow space beside the database for temporary sort files and the new snapshot. Input is streamed one resource at a time. GNU sort uses a 16 MiB buffer and spills to disk.
- The snapshot retains every patient and stores sorted patient/Observation ID pairs grouped by system and code. Its directory lists byte offsets and row counts. The engine reads the matching group and visits each matching patient once. An individual query also checks the population, including patients with no observations. Version 2 also records distinct Observation counts and the effective date and quantity for each supported event. Version 1 remains readable for simple Observation code queries. Reimport to run event filters, counts per patient or Condition queries. Condition queries fail unless the input includes Condition resources.
- The resolver accepts a tested subset of CQFramework 3.29.0 ELM for FHIR 4.0.1. This includes named code retrievals, Boolean existence, negation, conjunction, local definition references, date and quantity predicates and `Count([Observation])`. Unsupported expressions fail. The engine does not expand ValueSets or convert units.

### Clinical queries

Run `node tests/clinical/check.cjs` after the engine tests. The [clinical CQL library](tests/clinical/Clinical.cql) uses FHIRHelpers 4.0.1. The test compares every individual and population answer with cql-execution on both the original five patients and a separate 12-patient synthetic fixture. It generates that fixture locally, deletes the input and reopens the database.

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

The [repeat-test examples](tests/clinical/Counts.cql) count distinct Observations per patient. A second matching Coding within one resource contributes nothing extra. Count accepts the same code, date and quantity filters as Observation existence queries. Compare the count to a nonnegative Integer with `>=` to select patients. Patients without matching tests have count zero.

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

See [FHIR search and Parquet](scripts/sources/README.md) for virtual environment setup, paginated HTTP import, the resource string column format, and the four-source comparison. FHIR search defaults to Patient and Observation. Pass `--types Patient,Observation,Condition` for diagnosis queries.

## Research results

The [RocksDB experiment](bench/rocks/README.md#shared-byte-evaluator) measured the space used by compressed and uncompressed patient groups, point reads and small synchronous writes. The regular CLI still uses a single snapshot file.

In the [clinical benchmark on 5,000 patients](bench/resident/filters.md#reading-only-the-requested-event-fields), evaluating only the requested fields cut prepared date and quantity query times by 17–21× compared with the earlier reader. Direct typed DuckDB SQL remained faster on these filters.

The [open-database benchmark](bench/resident/scan.md#directory-lookup-follow-up) checks prepared queries against FHIR4DS and direct DuckDB SQL. Reading only the relevant fields for unfiltered code lookups reduced the median time for 677 matching IDs from 14.13 ms to 0.73 ms on 5,000 patients. These measurements exclude startup and translation.

The indexed CLI handles the [clinical query subset](#clinical-queries). The [separate CMS130 experiment](bench/qi/README.md) runs four original group definitions in SBCL on pinned inputs. It matched 256 of 256 group values on 64 synthetic cases, plus 64 values on 16 edge cases. The regular CLI does not execute this measure.

- [Clinical reference checks](bench/cms130/README.md), [PostgreSQL](bench/cms130-sql/README.md) and [live Aidbox](bench/aidbox/README.md) document the comparisons. The live example needed a dependency fix. The SQL was unchanged.
- [FHIR search and Parquet](scripts/sources/README.md) produced the same database bytes as plain and gzipped NDJSON on the fixture. The [import profile](bench/import/README.md) explains the speed and memory trade-off of the new reader.
- [Blaze](bench/blaze/README.md) matched the five query cohorts on 1,000 patients. Its warm service timings include different work from a CLI invocation. The optional Mercury comparison was skipped because no authorized compatible build was available.
- The [paired FHIR4DS measurements](https://github.com/HealthSamurai/hackathon2026-cqlbase/tree/d607d58/bench/results) use the original CLI build, 44bebcb. On [5,000 patients](https://github.com/HealthSamurai/hackathon2026-cqlbase/blob/d607d58/bench/results/scale.md), repeated source CQL took 1.876 s versus 5.220 s with peak cgroup charges of 169 and 1,064 MiB. Only saved artifacts cleared the 10× target on both time and memory. Those CLI ratios include process startup and different storage models. The 100,000-patient run exceeded the planned preparation budget and was skipped.

## Reproduce the checks

On Ubuntu 24.04 x86-64 with SBCL 2.2.9, cl-yason 0.7.6, libjansson 2.14, GNU coreutils 9.4, gzip 1.12, JDK 21, Maven 3.8.7 and Node 24.24.0, `./scripts/test-engine` reported `ELM and snapshot tests passed` and `Offline regression passed`. The test deletes the imported copies, disables Java and Maven on PATH, and compares each answer to the fixture and to one Bundle per patient in the reference executor. It also checks failed imports against a byte-for-byte copy of the previous snapshot.

See [the contributor guide](AGENTS.md) and [the Synthea recipe](bench/synthea/README.md) for the shared comparison inputs.
