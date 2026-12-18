# CQLbase

CQLbase is a research project exploring how to query local FHIR R4 data with Clinical Quality Language (CQL). This repository currently contains a reference query, five synthetic patients, and an independent test of the expected results. The CQLbase engine and performance benchmarks are still to come.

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
