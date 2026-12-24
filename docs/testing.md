# Testing CQLbase

On Ubuntu 24.04, install [the build prerequisites](../web/README.md#build), JDK 21, Maven, Node.js 24, npm, gzip, jq and unzip. Run the same engine checks as CI from the repository root.

```sh
./scripts/test-engine
sbcl --script tests/compare-cql.lisp
node tests/clinical/check.cjs
node tests/collections/check.cjs
```

The first command includes the reference test below. CI also runs the [source adapter comparison](../scripts/sources/README.md#tests-and-comparison) and the [console and packaging checks](../web/README.md#build).

## Run the reference test

Run these commands from the repository root. The first run downloads dependencies from Maven Central and npm.

```sh
npm ci --ignore-scripts --no-audit --no-fund
./scripts/translate
npm test
```

We tested this setup on Ubuntu 24.04 x86-64 with JDK 21, Maven 3.8.7, Node.js 24, npm, jq, unzip, and Bash.

This independent translation script uses CQFramework 3.29.0 and extracts FHIRHelpers 4.0.1 from the matching `quick` package. It writes the Expression Logical Model (ELM) JSON files and the local Java classpath to `build/`.

The test builds one FHIR Bundle per patient, runs the query with `cql-execution` and `cql-exec-fhir`, and compares each result with [the expected answers](../tests/expected.json). Once the ELM files are ready, you can rerun `npm test` without starting Java.

## Expected results

The [query](../examples/Cohort.cql) selects patients who have at least one Observation with `system` set to `http://loinc.org` and `code` set to `17861-6` in the same Coding. Only **A and D** qualify.

| Patient | Observation data | `InInitialPopulation` |
| --- | --- | --- |
| A | Two Observations match. Count the patient once. | `true` |
| B | The code matches, but the coding system differs. | `false` |
| C | The patient has no Observations. | `false` |
| D | The second Coding contains the matching pair. | `true` |
| E | The system and code match in separate Coding entries. | `false` |

For a second check, replace `17861-6` with `718-7` in a copy of the CQL library. With the same data, only **E** should qualify.

## Reproduce the checks

On Ubuntu 24.04 x86-64 with SBCL 2.2.9, cl-yason 0.7.6, GNU coreutils 9.4, gzip 1.12, JDK 21, Maven 3.8.7 and Node 24.24.0, `./scripts/test-engine` reported `ELM and snapshot tests passed` and `Offline regression passed`. The test deletes the imported copies, disables Java and Maven on PATH, and compares each answer to the fixture and to one Bundle per patient in the reference executor. It also checks failed imports against a byte-for-byte copy of the previous snapshot.

After `./scripts/test-engine`, run `node tests/collections/check.cjs` to compare CQL and ELM against both reference engines. The check needs Maven to prepare the Java classpath and compares complete resources and projections after removing the input files.
