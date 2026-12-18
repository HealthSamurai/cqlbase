# First paired run · 1,000 synthetic patients

The [open-database comparison](../resident/README.md) times prepared queries through ID materialization on the newer clinical build, including the typed DuckDB control.

See also the [5,000-patient comparison and capacity assessment](scale.md), [memory limits and code frequency](limits.md), and [negation and clinical filters](clinical.md).

For the specific question “which patients have an Observation with LOINC 17861-6?”, the CQLbase CLI returned the verified list in 1.877 s versus 4.121 s for FHIR4DS when both started from CQL. Import plus the first query took **longer** with CQLbase (30.93 s versus 26.63 s). Saving the translated artifacts made the largest difference for repeated fresh-process queries.

## What was measured

Both systems read the same [Patient and Observation files](../synthea/1000.json), 364,491,384 bytes with 1,000 patients and 347,693 Observations. The projection had 350,804 codings. The independent oracle found 129 patients for 17861-6 and 11 for 14804-9. All 42 ID arrays across the two engines, including warmups, matched the corresponding sorted ID digest with no duplicates. The separate [five-patient tests](../fhir4ds/README.md) checked individual values, including the patient with no observations. This run does not cover CMS130, larger populations or a persistent query service.

[Raw samples](1000.csv) include two warmups and seven measured fresh processes for each repeated mode. The table uses medians of the seven wall times and medians of their cgroup peaks. Other stages are single measurements. Both ratios divide FHIR4DS by CQLbase. Values above one favor CQLbase. The first query is after import with uncontrolled OS caches, not a cold-disk measurement.

| Stage | CQLbase ms | FHIR4DS ms | Time ratio | CQLbase MiB | FHIR4DS MiB | Peak ratio |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Import | 28,975 | 23,300 | 0.80× | 219.94 | 918.66 | 4.18× |
| First CQL → IDs | 1,748 | 3,843 | 2.20× | 175.45 | 287.04 | 1.64× |
| Changed CQL → IDs | 1,774 | 3,625 | 2.04× | 161.31 | 288.06 | 1.79× |
| Repeated CQL → IDs | 1,877 | 4,121 | 2.20× | 167.29 | 297.96 | 1.78× |
| Saved ELM / SQL → IDs | 33.01 | 3,414 | 103.43× | 8.23 | 292.58 | 35.55× |
| Import + first CQL → IDs | 30,928 | 26,631 | 0.86× | 220.28 | 912.97 | 4.14× |

- Repeated source runs ranged from 1,772–1,999 ms (160.32–180.98 MiB) for CQLbase and 3,460–4,292 ms (293.70–300.20 MiB) for FHIR4DS. Saved artifacts ranged from 32.43–41.81 ms (8.06–8.30 MiB) and 3,241–3,829 ms (291.29–297.29 MiB), respectively.
- Only saved artifacts cleared 10× on both measures. This is a CLI comparison with process startup. The saved ELM path reads an indexed group. FHIR4DS starts Python, opens DuckDB, registers extensions, executes SQL and converts Boolean rows into IDs. Median SQL execution plus fetch inside that process was 258 ms. The 103× ratio cannot be attributed to the query algorithms alone.
- Linux charges shared and cached pages differently across cgroups. The saved-artifact median maximum RSS was 35.13 MiB vs 374.98 MiB (10.68×). Peak cgroup charge and maximum process RSS are separate metrics. No run in the table timed out or hit OOM.
- The CQLbase snapshot occupied 26,005,505 bytes vs 169,619,456 for DuckDB. CQLbase keeps a narrow index of patients and coded events. FHIR4DS retains full JSON. This difference is material to both size and import comparisons.
- Translation alone started from source in each CLI and produced different artifacts. The standalone ELM command took 1,857 ms and 182.72 MiB, the SQL command 3,238 ms and 70.97 MiB. CQLbase used more memory here. The next experiment should profile repeated translator startup and compare reuse within a long-lived process. The slow import also warrants profiling before changing storage.

## Second run and direct SQL control

The [memory limit sweep](limits.md) reuses the saved databases from the second run. It covers three enforced limits, two out-of-memory failures and four different code frequencies.

A [second run](1000-rerun.csv) from a clean archive with the paired script produced the same cohorts in all 42 ID arrays. Median source CQL took 1.934 vs 3.673 s, saved ELM / SQL took 32.77 vs 3,548 ms, and import plus first query took 30.31 vs 26.76 s. The time and cgroup peak ratios for the saved paths were 108.29× and 35.62×. The two runs are separate observations on the same host.

The [direct DuckDB control](../duckdb/README.md) shows why the choice of baseline matters. Querying typed columns with handwritten SQL took 167 ms including Python startup and just 8.5 ms inside the connected process. Loading this projection took 755 ms. This control supports no CQL. It strongly motivates a closer look at ingestion and startup before attributing the CLI difference to the core evaluator.

## Reproduce

The original run used Ubuntu 24.04 x86_64 on an AMD EPYC-Genoa VM, Linux 6.8, four vCPUs and 7.6 GiB host RAM. Both engines used CPUs 2 and 3 in sequence, a 4 GiB outer service, 3,584 MiB per command, no swap and a 180 s timeout. The importer used single-threaded external sort. DuckDB used two threads. The CQLbase launcher starts a JVM for source translation. File cache was uncontrolled, and no CLI result cache was used.

Use the engine from [44bebcb](https://github.com/HealthSamurai/hackathon2026-cqlbase/commit/44bebcb3d6c78b1e43ae3db0375018e649dec193) with the benchmark files from [219d9d0](https://github.com/HealthSamurai/hackathon2026-cqlbase/commit/219d9d0). The original FHIR4DS runs used 4dac9aa for import and source, then e24b9b8 for saved SQL and the whole run. The latter adds translation commands. The paired entry point uses those same commands together. Until [PR #46](https://github.com/HealthSamurai/hackathon2026-cqlbase/pull/46) lands, combine the two trees in a fresh directory as below. Run the Git commands in a clone with both revisions available.

```bash
git fetch origin engine/first-query
work=$(mktemp -d)
git archive 44bebcb | tar xf - -C "$work"
git archive 219d9d0 bench | tar xf - -C "$work"
cd "$work"
./scripts/test-engine
python3.12 -m venv .venv
.venv/bin/python -m pip install -r bench/fhir4ds/requirements.txt
mkdir -p data results
bash bench/synthea/generate.sh data/synthetic 1000
diff -u bench/synthea/1000.json data/synthetic/manifest.json
```

Install the [engine prerequisites](https://github.com/HealthSamurai/hackathon2026-cqlbase/blob/44bebcb3d6c78b1e43ae3db0375018e649dec193/README.md) and define [the scope function](../README.md) in the working directory. We used SBCL 2.2.9, cl-yason 0.7.6, libjansson 2.14, CQFramework 3.29.0, JDK 21.0.13.1, Python 3.12.3, fhir4ds-v2 0.0.30 and DuckDB 2.0.1. Both native extensions were loaded.

```bash
scope env BUILD=44bebcb+219d9d0 bash bench/compare.sh data/synthetic results/paired
```

The [paired script](../compare.sh) holds the commands and arguments. Run it with a new output directory. It saves logs, including per-command timings, and checks inputs, limits, sample completeness, duplicate IDs and cohort membership before writing the portable CSV. Keep raw databases, host-specific paths and patient data outside Git.
