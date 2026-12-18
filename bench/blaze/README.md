# Blaze population query check for #29

This runs the repository's CQL on [Blaze](https://blaze-server.org) 1.14.0 and measures the population count and the subject list separately. The checked inputs include the five-patient fixture, 1,000 Synthea patients and 100,000 short synthetic histories.

## Reproduce

Requires Linux x86-64, Python 3.12, curl and about 1.5 GiB of free memory. Follow the [reference setup](../../README.md) first, then run from the repository root. Docker is not needed.

```sh
bash bench/blaze/fetch.sh build/blaze-1.14.0      # new directory, 381 MB
python3.12 -B -m unittest discover -s bench/blaze
python3.12 -B bench/blaze/run.py build/blaze-1.14.0 results/blaze/five
```

The last argument is a new directory for `report.json` (all raw samples) and `server.log`. The temporary database is created there and removed at the end. Any wrong answer, duplicate or unexpected response exits nonzero.

To use a larger snapshot from [bench/synthea](../synthea/README.md), pass the directory that contains `input/`, `manifest.json` and the `.ids` files. Input files and ID lists are checked against the manifest.

```sh
python3 bench/synthea/snapshot.py data/synthea-1000/input 5 data/prefix-5
python3.12 -B bench/blaze/run.py build/blaze-1.14.0 results/blaze/prefix-5 --snapshot data/prefix-5
python3.12 -B bench/blaze/run.py build/blaze-1.14.0 results/blaze/1000 --snapshot data/synthea-1000 --heap 2g --cpus 2,3
```

Run the last command in a dedicated slot. We used a systemd unit with a 5 GiB limit and swap off, including both Java and Python.

## Setup

- **Version.** Current Blaze releases have no standalone jar asset. `fetch.sh` downloads three layers of the official `samply/blaze:1.14.0` image by digest: the jar, its Temurin 25.0.5.1 JRE and jemalloc. It verifies each SHA-256 and the jar's.
- **Loopback only.** Blaze has no listen-address setting and binds every interface. `launcher.clj` replaces its HTTP server component with a copy that adds `127.0.0.1`. The rest of the jar is unchanged. The runner inspects the process's listening sockets during startup and after each measurement, and stops Blaze if one is not on loopback. FHIR uses port 18080 and metrics 18081 (`--port` changes both).
- **Five-patient limits.** `-Xmx1g`, with server and client pinned to CPUs 0 and 1. The heap flag does not bound total memory, and no cgroup limit was applied.
- **Configuration.** Image JVM flags and Blaze defaults, with two exceptions. Referential integrity is off because the shared snapshot omits the Encounters its Observations reference. MeasureReport persistence is off so that repeated requests do not store reports. The CQL expression cache is off by default.

## Wrapper and semantics

Blaze evaluates CQL through a Library and a Measure. The Library holds `examples/Cohort.cql` unchanged. The Measure has `cohort` scoring, subject type Patient and one `initial-population` whose criteria is `InInitialPopulation`. The query has no date filter, so the required period (2000 to 2030) does not affect it. Blaze translates the CQL itself. The reference ELM is not used.

A subject list contains only patients for whom the expression is true. To tell `false`, `null` and a missing patient apart, an untimed check appends three definitions to a copy of the library (`is true`, `is false`, `is null`) and lists each one. Together they must cover every patient exactly as expected.

Blaze returns `Patient/A`. The runner checks for duplicates before removing the prefix.

## Observed answers

| Code | True | False | Null | Count |
| --- | --- | --- | --- | ---: |
| 17861-6 | A, D | B, C, E | none | 2 |
| 718-7 | E | A, B, C, D | none | 1 |

Both match the reference patient by patient, with no duplicates. All five manifest queries also matched on the first five Synthea patients (5,310 Observations). As a negative control, replacing the code system in the CQL made the run fail and name A and D as missing, B and E as unexpected.

## Measurements

Ubuntu 24.04 x86-64, 4-vCPU AMD EPYC-Genoa, 2026-12-18. Raw samples are in [five-patient.json](five-patient.json).

Each query and mode gets a new Blaze process on the imported database: one first request, two warmups, then seven samples. The table shows the median of those seven, with the range for the total. **These are warm-server timings. Do not compare them with CLI measurements that start a process per query.**

| Milliseconds | 17861-6 count | 17861-6 list | 718-7 count | 718-7 list |
| --- | ---: | ---: | ---: | ---: |
| Total | 127.3 (90.8–147.6) | 124.7 (98.2–169.4) | 130.4 (86.3–238.8) | 134.3 (112.2–183.0) |
| CQL translation and compilation | 114.9 | 108.8 | 122.6 | 116.4 |
| Evaluation reported by Blaze | 2.5 | 1.4 | 1.5 | 1.4 |
| Rest of the evaluate request | 6.4 | 10.1 | 5.8 | 10.6 |
| Reading the stored List | n/a | 4.0 | n/a | 3.7 |
| First request after startup | 1,004 | 1,013 | 810 | 880 |

Medians are taken per row, so a column does not add up exactly. Client JSON parsing and ID mapping took under 0.1 ms.

- **Compilation dominates.** Blaze translates and compiles the CQL on every request, 87 to 94% of the median total here. Its reported evaluation duration excludes that step. The runner reads it from Blaze's Prometheus histogram, outside the timers.
- **A list costs more work than a count.** It is a POST that stores a List resource, followed by a GET to read the members. With five patients the difference is within the noise.
- **Server baseline.** Startup took 13.3 to 14.7 s. A health request took 0.6 to 1.2 ms (median per process).
- **Import.** Two sequential transactions (5 Patients, 5 Observations) took 45.6 ms on a newly started server, including client encoding. The Synthea prefix took 2.7 s for 5,315 resources in seven transactions, with other work running on the machine.
- **Memory.** Peak resident memory was 1,142 MiB for the import process and 980 to 1,175 MiB for the query processes. The peak was mostly reached during startup, before any query. This is process RSS from `VmHWM` and excludes page cache outside the process, so it is not comparable with a cgroup peak.
- **Disk.** 30 MiB allocated after the import and answer checks, mostly fixed overhead.

### Contention

Other work on the shared CPUs more than doubled some timings in earlier runs. The runner now records how much of its CPUs other processes used. Above 5% it repeats that mode in a new process, up to five attempts, and keeps rejected attempts in the report. Timing values never decide a repeat. In the published run the share was 0.0% for all four modes and nothing was repeated. CPUs 2 and 3 were busy with another job, so shared cache and memory bandwidth were not controlled.

## Synthea results

The [1,000-patient run](1000.json) used the same two input files as the CLI comparison. The first process took 14.24 s to start. Median health request time was 0.88 ms. Loading 1,000 Patients and 347,693 Observations in 349 sequential transactions took 112.11 s including client work. Peak import RSS was 1,160 MiB. Allocated space after checks was 3,813,117,952 bytes. The two report files replace machine paths with placeholders. The published 1,000-patient report replaces sorted IDs with their SHA-256 digests, verified against the manifest.

| LOINC code or control | Patients | Count, ms | Subject list, ms |
| --- | ---: | ---: | ---: |
| 17861-6 | 129 | 94.02 | 128.72 |
| 718-7 | 1,000 | 115.26 | 152.92 |
| 14804-9 | 11 | 117.76 | 134.55 |
| 29463-7 | 1,000 | 95.49 | 141.89 |
| Absent control | 0 | 114.79 | 111.69 |

All ten modes passed. True and false partitioned every patient with no nulls or duplicates. The table shows medians of seven warm requests after the first request and two warmups. Each mode used a new server, with startup between 13.00 and 24.08 s and peak process RSS between 1,203 and 1,533 MiB. The Java heap limit was 2 GiB and CPU affinity was 2 and 3. No mode crossed the contention threshold.

For 17861-6, median server compilation took 78.95 ms for a count and 94.47 ms for a subject list. Server evaluation took 11.20 and 13.36 ms respectively. The list needed another 3.85 ms for retrieval and 0.12 ms for client parsing and ID mapping. The first requests took 941 ms and 1,033 ms.

## 100,000-patient stress test

The [wide export](../dashboard/results/100000.json) contains 100,000 patients and 891,768 Observations. Loading it took 168.78 s. [Raw measurements](100000.json) include the first request, two warmups and seven timed requests for each mode. Every check matched the expected patient set, with no duplicates or nulls. The table shows warm medians. Peak RSS covers the entire subject-list server process for each query, including JVM startup.

| Query | Matched patients | Count ms | Subject list ms | Peak RSS MiB |
| --- | ---: | ---: | ---: | ---: |
| Calcium | 20,000 | 470.66 | 625.74 | 1,446.89 |
| Rare code | 1,000 | 433.44 | 430.47 | 1,370.35 |
| Weight | 100,000 | 392.01 | 1,913.92 | 1,823.46 |
| Absent code | 0 | 165.24 | 212.09 | 1,326.45 |

The [matrix](https://cqlbase.5-222-102-166.sslip.io/assets/benchmarks.html?size=100000&mode=blaze&case=original) shows the subject-list requests. Blaze compiled and evaluated the measure and the client fetched the stored List. FHIR search uses a different operation and host. The short-history export has a different distribution from Synthea, so the two sizes cannot establish a scaling factor.

Use the same 5 GiB systemd limit and CPU pair as the 1,000-patient run, with swap disabled. The run used revision `9225587`. The published report replaces local paths with placeholders and ID lists with the verified sorted-ID digests.

```bash
python3 bench/dashboard/wide.py data/wide-100000
python3 -B bench/blaze/run.py build/blaze-1.14.0 results/blaze/100000 \
  --snapshot data/wide-100000 --port 19654 --heap 2g --cpus 2,3 \
  --only original --only rare --only frequent --only absent
```

## Limitations

- Blaze imports and indexes complete resources. CQLbase stores a projection for code queries, so import time and storage are not equivalent work.
- Each subject-list request adds a List to the database. The runner does not remove them between samples.
- `$evaluate-measure` returns Boolean population membership. Other result types, such as `Count([Observation])` per patient, are not covered. The beta `$cql` operation was not tested.
- The launcher copies a component from 1.14.0. Check `modules/server/src/blaze/server.clj` before changing the version.
