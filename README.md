# CQLbase

CQLbase is a research project building a general-purpose, embeddable FHIR-native database with Clinical Quality Language (CQL) as its primary query language.

The design goal is to preserve any valid CQL result type. Boolean cohort membership is the first use case. For example, `exists [Observation]` answers whether a patient has any observations, while [`Count([Observation])`](https://github.com/HealthSamurai/hackathon2026-cqlbase/issues/45) returns the number of observations for that patient. A patient with no observations gets `false` for the first expression and the integer `0` for the second.

The first reference workflow uses five synthetic patients. Run it below or follow the [independent FHIR4DS check](bench/fhir4ds/README.md). These examples cover a subset of CQL.

## Run the reference test

Run these commands from the repository root. The first run downloads dependencies from Maven Central and npm.

```sh
npm ci --ignore-scripts --no-audit --no-fund
./scripts/translate
npm test
```

We tested this setup on Ubuntu 24.04 x86-64 with JDK 21, Maven 3.8.7, Node.js 24, npm, jq, unzip, and Bash.

The translation script uses CQFramework 3.29.0 and extracts FHIRHelpers 4.0.1 from the matching `quick` package. It writes the Expression Logical Model (ELM) JSON files and the local Java classpath to `build/`.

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

The first engine runs on Linux x86-64. In addition to the reference tools above, install SBCL, Yason, Jansson, gzip and GNU coreutils. On Ubuntu 24.04, run `sudo apt-get install sbcl cl-yason libjansson4 gzip coreutils`. From a clean checkout, one command prepares the reference, builds the executable and runs the integration tests.

```sh
./scripts/test-engine
```

For development after the reference setup, rebuild with `./scripts/build`. The executable and translator dependencies live under `build/`. Run from the repository root.

```sh
./cqlbase import study.db tests/data
./cqlbase inspect study.db
./cqlbase query study.db examples/Cohort.cql InInitialPopulation
./cqlbase query study.db examples/Cohort.cql InInitialPopulation --count
./cqlbase query study.db examples/Cohort.cql InInitialPopulation --patient Patient/B
```

The first two commands each print `{"patients":5,"observations":5,"codings":7,"skippedOtherTypes":0}`. Each query starts a new process. Results on stdout are `["A","D"]`, `2` and `false`. Diagnostics go to stderr. Unknown patients, missing definitions and unsupported expressions fail with a nonzero exit.

To separate translation from execution, save the ELM. Only translation requires Java. For example, change both the code and the definition without rebuilding or importing again.

```sh
sed 's/17861-6/718-7/;s/InInitialPopulation/OtherPopulation/' examples/Cohort.cql >build/Other.cql
./cqlbase translate build/Other.cql >build/Other.json
./cqlbase query study.db build/Other.json OtherPopulation
# ["E"]
```

### Supported subset

- Import accepts directories (immediate `.ndjson` and `.ndjson.gz` children) and explicit files in any order. Each UTF-8 line must contain one JSON resource. A Patient needs an ID. An Observation needs an ID, a relative `Patient/id` subject and a nonempty `code.coding` array with a system and code in every entry. IDs use the FHIR character set and length limit. System and code values must be nonempty and contain no control characters. Other resource types are counted and skipped. This is a projection for code queries, without full FHIR validation or resource round trips.
- Duplicate Patient or Observation IDs, unresolved patients, an empty population, invalid JSON, broken gzip streams and unsupported shapes in those two types abort the import. A successful import replaces the entire database by renaming a complete file in the same directory. Allow space beside the database for temporary sort files and the new snapshot. Input is streamed one resource at a time. GNU sort uses a 16 MiB buffer and spills to disk.
- The snapshot retains every patient and stores sorted patient/Observation ID pairs grouped by system and code. Its directory lists byte offsets and row counts. The engine reads the matching group and visits each matching patient once. An individual query also checks the population, including patients with no observations. The format is experimental and has no migration support.
- The resolver accepts the CQFramework 3.29.0 ELM shape for a named Patient-context `exists [Observation: Code '…' from …]` expression over FHIR 4.0.1. The URI comes from the declared code system. `--patient` returns the Boolean value. Listing IDs and `--count` project that predicate over the population. Other operators, terminology expansion, date filters and arbitrary CQL result types are outside this first implementation.

### Reproduce the checks

On Ubuntu 24.04 x86-64 with SBCL 2.2.9, cl-yason 0.7.6, libjansson 2.14, GNU coreutils 9.4, gzip 1.12, JDK 21, Maven 3.8.7 and Node 24.24.0, `./scripts/test-engine` reported `ELM and snapshot tests passed` and `Offline regression passed`. The test deletes the imported copies, disables Java and Maven on PATH, and compares each answer to the fixture and to one Bundle per patient in the reference executor. It also checks failed imports against a byte-for-byte copy of the previous snapshot.

See [the contributor guide](AGENTS.md) and [the Synthea recipe](bench/synthea/README.md) for the shared comparison inputs.
