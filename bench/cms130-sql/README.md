# CMS130 check with the Aidbox SQL on FHIR example

This runs the published CMS130 SQL from [Aidbox/examples](https://github.com/Aidbox/examples/tree/24bb4bb16de75d3c4ad9d88c8c360dfa6ace785d/aidbox-custom-operations/measure-evaluate) on the 64 synthetic cases of [bench/cms130](../cms130). It is a separate implementation of the measure, so it can disagree with the CQL evaluators.

**This is a SQL check on plain PostgreSQL 18. No Aidbox server takes part.** See the separate [live Aidbox experiment](../aidbox/README.md) for `Measure/$evaluate-measure`.

## Run

You need Docker, Python 3.11 or later and the prepared input in `bench/cms130/work`. Run from this directory.

```sh
python3 -m unittest
python3 run.py ../cms130/work/input/cqframework ../cms130/work/input/aidbox
for input in cqframework aidbox; do
    python3 ../cms130/compare.py work/results/$input/results.json --csv work/results/$input/results.csv
done
```

`run.py` downloads the files in `sources.sha256` at the pinned commit and verifies them. It starts a PostgreSQL container with a random name, no network, no published port and no volume, and removes it at the end. It never reads the expected answers. `compare.py` lists each mismatch and exits with a nonzero status if there is one.

## Result

Period 2026-01-01 to 2026-12-31, PostgreSQL 18.7 on arm64, 2026-12-18.

| Input | Patients | Initial population | Denominator | Exclusions | Numerator | Patient-group values that match the expected reports |
| --- | --- | --- | --- | --- | --- | --- |
| `cqframework` | 64 | 57 | 57 | 20 | 8 | 256 of 256 |
| `aidbox` | 64 | 57 | 57 | 20 | 8 | 256 of 256 |

Patient IDs match the original case IDs. The [SBCL experiment](../qi/README.md) agrees with SQL on all 256 reported memberships on each input. From the repository root, run `python3 bench/qi/check.py --sql bench/cms130-sql/work/results` after reproducing both sets of reference results. The checker saves any differences by ID and group, including those hidden by equal totals.

## Output

Each run replaces `work/results/<input>/`. Git ignores it.

| File | Content |
| --- | --- |
| `results.json` | Membership for `compare.py`, with the commit, source and input checksums, image, server version and adaptations |
| `results-ungated.json` | The same before exclusions and numerator are limited to the population, from the pinned `03-cms130-patient-level.sql`. On these cases it has the same values |
| `per-patient.json`, `summary.json`, `evidence.json`, `ungated.json` | Rows as the SQL returned them. Evidence names the encounter, screening and exclusion resources for each patient in the initial population |
| `*.sql` | The exact statements that ran |

`run.py` fails if a patient is missing or repeated, if the summary differs from the per-patient totals, or if the evidence query reports different membership.

## What runs unchanged and what is replaced

The measure, the four shared exclusions, the typed wrappers, the terminology table and the statement that fills it come from the pinned files. The only edits to measure SQL are the bound period and the leading CTEs. A unit test checks that the per-patient Library has the same CTEs as the published `02-cms130-measure.sql`. The PL/pgSQL functions which that file calls are absent from the pinned commit, so this check uses the Library versions.

Aidbox normally does the rest. `run.py` replaces it as follows and records the list in every result.

- It compiles the pinned ViewDefinitions to PostgreSQL. It accepts only the paths used there and fails on anything else.
- It assembles Library dependencies as leading CTEs.
- `knife_date_bound` is an Aidbox database function. The replacement accepts only complete timestamps with a UTC offset, which is all this input contains, and fails on partial dates.
- Raw tables contain FHIR JSON. The queries read two raw fields. `Encounter.hospitalization` has the same shape in the Aidbox storage format. `medicationReference` does not, so input that contains it is rejected.
- The session uses UTC. The pinned age calculation depends on the session time zone.

## Limits

- Agreement on 64 cases does not show that the SQL and the CQL are equivalent. For example, the SQL checks only the start of an encounter and of a CT colonography, while the CQL requires the whole encounter to fall within the period and uses the end of the colonography. No result in these 64 cases depends on the difference.
- The pinned source contains two concept lists. This check uses `data/cms130-valuesets.json` with 3202 concepts. `00-terminology-data.sql` has 3016, with 455 only in the first and 269 only in the second. Each run repeats the query with the second list. No patient changes.
- The projections here are not evidence about the Aidbox ViewDefinition engine.
