# CQLbase

CQLbase is a research project building a general-purpose, embeddable FHIR-native database with Clinical Quality Language (CQL) as its primary query language.

The design goal is to preserve any valid CQL result type. Boolean cohort membership is the first use case. For example, `exists [Observation]` answers whether a patient has any observations, while [`Count([Observation])`](https://github.com/HealthSamurai/hackathon2026-cqlbase/issues/45) returns the number of observations for that patient. A patient with no observations gets `false` for the first expression and the integer `0` for the second.

The first reference workflow uses five synthetic patients. Run it below or follow the [independent FHIR4DS check](bench/fhir4ds/README.md). These examples cover a subset of CQL.

The [first paired benchmark](bench/results/README.md) compares CQLbase and FHIR4DS on 1,000 synthetic patients, including import cost, peak memory and the difference between source CQL and previously translated queries.

The [5,000-patient run](bench/results/scale.md) also checks an integer result for every patient on a newer engine build. Separate runs cover [memory limits](bench/results/limits.md) and [clinical filters](bench/results/clinical.md). Each report identifies the exact engine revision tested.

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

See [AGENTS.md](AGENTS.md) for the planned CLI and the two parallel tasks.
