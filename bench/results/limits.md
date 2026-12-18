# Memory limits and code frequency · 1,000 patients

CQLbase returned all 129 correct IDs at each of three memory limits. The kernel killed FHIR4DS at 128 and 256 MiB. Both engines succeeded at 512 MiB. These are individual fresh-process observations. They do not establish a minimum for either engine or the memory needed for a latency target.

## Equal limits

The [raw observations](limits.csv) include unsuccessful commands. Times include process startup, translation from source CQL, execution and writing the complete JSON array. For OOM, elapsed time ends at failure. Peak is Linux cgroup memory.peak for the command tree. Ratios divide FHIR4DS by CQLbase and require two correct results.

| Limit MiB | CQLbase outcome | ms | Peak MiB | FHIR4DS outcome | ms | Peak MiB |
| ---: | --- | ---: | ---: | --- | ---: | ---: |
| 128 | OK | 2,064 | 115.50 | OOM | 3,652 | 128.00 |
| 256 | OK | 1,982 | 113.43 | OOM | 3,819 | 256.00 |
| 512 | OK | 1,928 | 107.48 | OK | 4,316 | 296.88 |

The [baseline run](1000-rerun.csv) used the same saved databases. Its first source query at 3,584 MiB took 2,044 ms / 185.47 MiB for CQLbase and 3,753 ms / 294.94 MiB for FHIR4DS. That run followed import. The sweep reused the files later. File cache was uncontrolled throughout. Shared pages already charged elsewhere help explain why a process can have maximum RSS above the cgroup cap. Do not infer the total RAM a dedicated host would need from these values.

Both engines ran sequentially on CPUs 2 and 3, on the same host and disk as the [paired comparison](README.md). CQLbase used the same single-threaded evaluator and JVM translator throughout. DuckDB used two threads and both native extensions. Each command had 60 seconds, a fresh cgroup with its limits read back from Linux, zero swap and no result cache. There were no timeouts. Both failures recorded an OOM kill and exit by signal 9.

## Different codes at 512 MiB

We used [Cohort 1.0.0](../../examples/Cohort.cql), FHIR R4 and FHIRHelpers 4.0.1, CQFramework 3.29.0 and fhir4ds-v2 0.0.30. The library does not specify a language revision. Only the literal code changed. Each query asks for at least one Observation with that code and system `http://loinc.org` in the same Coding. There is no date filter or terminology expansion. The absent code is a synthetic negative control.

| Code | Hits | CQLbase ms | FHIR4DS ms | Time ratio | CQLbase MiB | FHIR4DS MiB | Peak ratio |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 17861-6 | 129 | 1,928 | 4,316 | 2.24× | 107.48 | 296.88 | 2.76× |
| 14804-9 | 11 | 1,896 | 3,910 | 2.06× | 107.96 | 292.04 | 2.70× |
| 29463-7 | 1,000 | 1,967 | 3,893 | 1.98× | 111.21 | 312.32 | 2.81× |
| absent-synthetic-control | 0 | 1,995 | 4,070 | 2.04× | 112.47 | 289.56 | 2.57× |

Before timing, [check_membership.py](../check_membership.py) checked all 4,000 patient answers per engine against independent [Patient and Observation data](../synthea/1000.json). It used CQLbase's individual evaluator and FHIR4DS population rows. It also checked the four CQLbase CLI counts. Every successful timed ID array matched the expected count and sorted ID hash without duplicates.

Only listing IDs was timed. FHIR4DS computes Boolean rows and the adapter projects the IDs. The individual checks and counts have no paired latency claim. Negation, diagnosis with a missing test, and same-event numeric filtering are outside this build. The [extended query work](https://github.com/HealthSamurai/hackathon2026-cqlbase/issues/35) tracks them separately.

## Reproduce

Follow the [paired run setup](README.md#reproduce) with engine `44bebcb` and replace the benchmark archive with `git archive 54ea7a5 bench | tar xf - -C "$work"`. Use the 1,000-patient snapshot and a new results directory. The private temporary directory created by the first command remains in place for the checks.

```bash
scope env BUILD=44bebcb+54ea7a5 bash bench/compare.sh data/synthetic results/paired
scope env TMPDIR="$PWD/results/paired/tmp" .venv/bin/python bench/check_membership.py data/synthetic results/paired
scope env TMPDIR="$PWD/results/paired/tmp" .venv/bin/python bench/limits.py data/synthetic results/paired results/limits --build 44bebcb+54ea7a5
```

The driver writes `results/limits/limits.csv` and keeps per-process logs in the corresponding subdirectories. Unexpected IDs or input digests abort verification. A failed command is retained with a blank cohort and digest.
