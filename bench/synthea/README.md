# Shared Synthea input for #17

From the repository root on Linux with JDK 21, Python 3.12, curl and sha256sum:

```sh
mkdir -p data
bash bench/synthea/generate.sh data/synthea-1000 1000
diff -u bench/synthea/1000.json data/synthea-1000/manifest.json
```

Use a new directory. Give both engines only `data/synthea-1000/input`. It contains the same unmodified Patient and Observation NDJSON lines in generator order. The generator also exports Encounters, which this workload excludes. Only Observation.subject references to Patient are validated. This is a query projection, not a complete clinical record. Keep the synthetic export, log and ID lists out of Git.

The [script](generate.sh) verifies the Synthea v4.0.0 JAR SHA-256. It uses Massachusetts, seed 20261218, clinician seed 42, reference and end date 2026-01-01 UTC, ten years of history, one generator thread and no extra patients to replace deaths. It requests R4 bulk data with hospital and practitioner exports disabled. The reference run used Ubuntu 24.04 x86_64 and OpenJDK 21.0.13.1. The 2 GiB Java heap setting is not a bound on total memory.

## Independent answers

[1000.json](1000.json) records the exact input sizes, file hashes, cohort counts and ID digests. The measured export contained 1,000 patients and 347,693 Observations. Each Coding contributes its own (system, code) pair. A patient counts at most once per pair. The two query engines do not participate in this calculation.

| LOINC lookup | Patients | Choice |
| --- | ---: | --- |
| 17861-6 | 129 | Unchanged Cohort.cql |
| 718-7 | 1,000 | Alternate fixture query |
| 14804-9 | 11 | Closest to 1% prevalence |
| 29463-7 | 1,000 | Most common |
| absent-synthetic-control | 0 | Synthetic sentinel verified absent, not a clinical code |

`distribution.csv` lists distinct patient counts for all 240 observed pairs. Ties use lexical code order. Each `*.ids` file contains sorted unique bare IDs, UTF-8, one LF after each ID. SHA-256 of an empty file represents no matches. Check query outputs for duplicates before comparing them with these lists. Do not select codes or read expected answers inside the timed query.

## Extending the sample

The [5,000-patient manifest](5000.json) records the inputs and expected answers for the [larger comparison](../results/scale.md). Its 1,000-patient prefix matched the original manifest.

The [10,000-patient manifest](10000.json) records 3,899,891 Observations and 4,079,796,172 uncompressed input bytes. The Patient and Observation file prefixes reproduced the recorded 1,000 and 5,000 inputs byte for byte. Run `bash bench/synthea/generate.sh data/synthea-10000 10000` and compare the manifest with `diff -u bench/synthea/10000.json data/synthea-10000/manifest.json`. The [population comparison](../dashboard/README.md) also has a separate 100,000-patient stress case with shorter histories.

For nested workloads, generate the largest dataset once. Use the first N Patient lines and every Observation referring to one of them. For example, after generating 5,000 into a new directory, run:

```sh
python3 bench/synthea/snapshot.py data/synthea-5000/input 1000 data/prefix-1000
diff -u bench/synthea/1000.json data/prefix-1000/manifest.json
```

A fresh five-patient export matched the prefix of this 1,000-patient run byte for byte. Always verify the manifest before comparing across exports. If a larger export changes the prefix, give both engines the same new prefix and report its new hashes. The preparation step holds IDs and code membership sets in memory. Budget separately before increasing the population.
