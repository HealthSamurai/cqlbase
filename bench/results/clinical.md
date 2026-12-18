# Negation and clinical filters

All four queries matched the expected patient IDs and every individual Boolean result on both engines. In these single runs, CQLbase returned the ID lists faster. FHIR4DS used less cgroup memory on the **12-patient** clinical fixture. This small test mainly measures CLI and translator startup. It supplies no estimate of clinical-query throughput at scale.

The [positive code cases](limits.md) used the first build. These additional cases use engine `caeb4a6` and the [Clinical 1.0.0 library](https://github.com/HealthSamurai/hackathon2026-cqlbase/blob/caeb4a6/tests/clinical/Clinical.cql) with FHIR and FHIRHelpers 4.0.1. The library does not pin a separate CQL language revision. The translators are CQFramework 3.29.0 and fhir4ds-v2 0.0.30 with the native CQL and FHIRPath extensions.

## Fresh process, source CQL through JSON IDs

The [negation samples](negation.csv) and [clinical samples](clinical.csv) each include wall time, cgroup peak, maximum process RSS and verified ID digests. Both engines used CPUs 2 and 3 sequentially, a 512 MiB command limit, no swap, a 60-second timeout, uncontrolled file cache and no result cache. Each row is one invocation per engine on saved databases. Ratios divide FHIR4DS by CQLbase. Import and the correctness checks are outside the timer.

| Definition | Hits | CQLbase ms | FHIR4DS ms | Time ratio | CQLbase MiB | FHIR4DS MiB | Peak ratio |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| NoCalcium | 871 / 1,000 | 1,945 | 3,992 | 2.05× | 110.46 | 331.89 | 3.00× |
| NoAbsent | 1,000 / 1,000 | 2,010 | 3,915 | 1.95× | 112.50 | 288.38 | 2.56× |
| MissingTest | 4 / 12 | 2,004 | 3,396 | 1.69× | 110.19 | 80.79 | 0.73× |
| HighResult | 4 / 12 | 1,934 | 3,494 | 1.81× | 116.97 | 76.46 | 0.65× |

The memory metric matters. For MissingTest the maximum process RSS was 132.92 vs 164.23 MiB and for HighResult it was 139.78 vs 160.54 MiB. The [command cgroup](../README.md#measurement-boundaries) can exclude previously charged shared pages. Both measurements are reported because they rank the two engines differently here.

- **NoCalcium and NoAbsent** check for no Observation with LOINC 17861-6 or the absent synthetic control, respectively, without a period filter. They use the original [1,000-patient input](../synthea/1000.json) with 347,693 Observations.
- **MissingTest** requires an ICD-10-CM E11.9 Condition and no LOINC 17861-6 Observation in 2026 UTC. B, C, G and H qualify.
- **HighResult** requires that same Observation code, a date inside 2026 UTC and a value of at least 10.0 with UCUM code `mg/dL` on the same event. A, D, E and K qualify. Both ends of the interval are inclusive to the millisecond.

The last two cases use the shared [12-patient fixture](https://github.com/HealthSamurai/hackathon2026-cqlbase/blob/caeb4a6/tests/clinical/fixture.cjs) with 14 Observations and eight Conditions. The Synthea projection has no Condition coverage. Treating every missing diagnosis as a negative would change the question.

The CLI timing includes startup, translation and emitting a JSON array, including projection from Boolean rows in the FHIR4DS adapter. Before timing, the [checker](../check_membership.py) verified 2,024 answers per engine and four CQLbase counts. Individual calls and counts have no paired timing because the comparison adapter produces population rows. Every successful timed array was also checked for duplicates, hit count and membership.

## Reproduce

First retain the original 1,000-patient [paired snapshots](README.md#reproduce) for negation. Set `snapshot` to the absolute path of that Synthea directory and `paired` to the original results directory containing both database folders. The engine can read the original version 1 database for those two queries. The other cases need a fresh version 2 import with Conditions.

Use the same [prerequisites](README.md#reproduce) and [scope function](../README.md#linux-setup) in a fresh directory. In the clone, fetch the clinical branch and extract the [engine and shared test fixture](https://github.com/HealthSamurai/hackathon2026-cqlbase/commit/caeb4a6) with the [benchmark scripts](https://github.com/HealthSamurai/hackathon2026-cqlbase/commit/d3e9a79).

```bash
git fetch origin engine/clinical-queries
work=$(mktemp -d)
git archive caeb4a6 | tar xf - -C "$work"
git archive d3e9a79 bench | tar xf - -C "$work"
cd "$work"
./scripts/test-engine
node tests/clinical/check.cjs
python3.12 -m venv .venv
.venv/bin/python -m pip install -r bench/fhir4ds/requirements.txt
mkdir -p data/clinical/input results/fixture/{cqlbase,fhir4ds}
export TMPDIR="$PWD/results/tmp"
mkdir -m 700 "$TMPDIR"
node tests/clinical/fixture.cjs > data/clinical/data.ndjson
for kind in Patient Observation Condition; do
  jq -c --arg kind "$kind" 'select(.resourceType == $kind)' data/clinical/data.ndjson > "data/clinical/input/$kind.ndjson"
done
./cqlbase import results/fixture/cqlbase/study.db data/clinical/input
.venv/bin/python bench/fhir4ds/persistent.py import results/fixture/fhir4ds/study.db data/clinical/input
scope env TMPDIR="$TMPDIR" .venv/bin/python bench/clinical.py negation "$snapshot" "$paired" results/negation --build caeb4a6+d3e9a79
scope env TMPDIR="$TMPDIR" .venv/bin/python bench/clinical.py clinical data/clinical results/fixture results/clinical --build caeb4a6+d3e9a79
```

The [driver](../clinical.py) appends `define InInitialPopulation: <name>` to the same full Clinical library for both engines. This lets the existing ID-list adapter select the named expression. For the clinical cases, the expected IDs come from the [CQFramework reference test](https://github.com/HealthSamurai/hackathon2026-cqlbase/blob/caeb4a6/tests/clinical/check.cjs). For negation, the expected sets are the complement of the original oracle and all patients, respectively.
