# CMS130 reference for the original measure

This directory translates the unmodified CMS130 library, reconciles the 64 pinned test cases and evaluates them with two independent CQL engines. The [SBCL experiment](../qi/README.md) runs the original four group definitions using these inputs. The general CLI does not load this measure.

All data is synthetic. The sources and everything derived from them stay in `work/`, which Git ignores.

## Reproduce

Run the [reference setup](../../README.md) first (`npm ci --ignore-scripts --no-audit --no-fund`, `./scripts/translate`, `npm test`). Then, from the repository root:

```sh
bench/cms130/check.sh
```

It needs the same tools as the reference setup plus Python 3.12. The first run downloads 20 MB of pinned sources from GitHub and the CQFramework Java engine from Maven Central. Any checksum, inventory or result that differs stops it with a nonzero exit.

| File | Purpose |
| --- | --- |
| `fetch.py`, `sources.sha256` | Download 325 files at the pinned commits and verify each one |
| `prepare.py`, `manifest.json` | Separate clinical input from expected reports, compare the two copies, record counts and checksums |
| `translate.sh` | Translate the original CQL with CQFramework 3.29.0 |
| `inventory.py`, `inventory.json` | List the ELM nodes, functions, retrieves, fields and codes each group needs |
| `reference.cjs`, `Reference.java` | Evaluate every definition with cql-execution 3.3.2 and with the CQFramework Java engine 3.29.0 |
| `variants.py` | Change one thing at a time in the 2026 reference patient |
| `compare.py` | Compare any evaluator with the expected reports, by patient and group |

## Results

Measured on Ubuntu 24.04 x86-64 with JDK 21.0.13.1, Maven 3.8.7, Node 24.24.0 and Python 3.12.

| Evaluator and input | Patient-group values that match |
| --- | ---: |
| cql-execution, CQFramework input | 256 of 256 |
| Java engine, CQFramework input | 256 of 256 |
| cql-execution, Aidbox input and ValueSets | 256 of 256 |
| cql-execution, published ELM (translator 3.27.0) | 256 of 256 |
| cql-execution, retrieves limited to resources with the exact profile | 256 of 256 |
| cql-execution, evaluation offset -08:00 | 256 of 256 |
| Both engines, 16 variants | 64 of 64 each |

The two engines also agree on all 1,408 definition values for the 64 patients and all 352 for the variants, including intermediate definitions. The Java engine compiles the CQL itself. Both engines use CQFramework's translator, so a translator error would affect both. The evaluators never read `work/expected`.

Expected totals: initial population 57, denominator 57, denominator exclusion 20, numerator 8.

### Reference patient

`Patient/007ec5f1-08cf-474a-a472-f6a92cca4b79`, case `PalliativeCareSurveyOverlapsAfterMP`, period 2026-01-01 to 2026-12-31:

| Group | Raw definition | Reported | Expected | Evidence |
| --- | --- | ---: | ---: | --- |
| Initial population | `true` | 1 | 1 | Born 1980-12-31, so 46 on the last day of the period. Finished telephone encounter `07b648f6-b25b-467e-9748-f7293be5ba8d` on 2026-01-01 |
| Denominator | `true` | 1 | 1 | Same definition |
| Denominator exclusion | `true` | 1 | 1 | Palliative care only. Observation `bd1d7ea8-f53b-4c64-a7e0-79d11d4b1484` (LOINC 71007-9) overlaps the period |
| Numerator | `false` | 0 | 0 | No screening found |

`compare.py` applies proportion scoring to the raw values. A patient in the exclusion does not count in the numerator, even if the raw numerator is true. Use `Patient/2292adf2-3232-43f8-9497-8448349c51a9` as the eligible control: groups 1, 1, 0, 1 from a colonoscopy during the period.

## Source versions (#36)

- CMS130FHIRColorectalCancerScrn 1.0.000 from [cqframework/dqm-content-qicore-2025](https://github.com/cqframework/dqm-content-qicore-2025/tree/c0d733412bcc868feaba91d0f87b2e6e607e57a7) at `c0d7334`, QI-Core 6.0.0 over FHIR 4.0.1. `inventory.json` lists the nine included libraries and their versions. QI-Core 6.0.0 model info comes with the translator.
- Translation succeeds with no errors. The only messages are five warnings about hidden identifiers in FHIRHelpers and QICoreCommon.
- For 8 of 10 libraries, our ELM equals the published ELM after removing metadata. The other two, CumulativeMedicationDuration 6.0.000 and QICoreCommon 4.0.000, have **different CQL under the same version number** in `input/cql` and in the published Library resource. The first difference affects the dementia medication exclusion: the published copy converts the supply duration to days, and the file reads the number as is. No test case is affected.
- The CQL default period is `[2026-01-01T00:00Z, 2027-01-01T00:00Z)`. The reports state the dates 2026-01-01 to 2026-12-31. Every timestamp in the input has the offset `+00:00`, so the cases do not test time zones.
- The "Advanced Illness" ValueSet (`...110.12.1082`) is **truncated in the CQFramework source**: 1,000 codes, although its expansion reports a total of 1,997. Aidbox has 2,030, including all of those 1,000. The other 30 expansions are identical. Use the Aidbox expansion for new data.

## Reconciliation (#37)

- Both sources contain the same 64 patient IDs, so no ID mapping is needed. All 200 clinical resources from CQFramework are in the [Aidbox dataset](https://github.com/Aidbox/examples/blob/24bb4bb16de75d3c4ad9d88c8c360dfa6ace785d/aidbox-custom-operations/measure-evaluate/data/cms130-clinical-data.json) at `24bb4bb`, and 190 are identical.
- Aidbox adds `dosageInstruction` and `dispenseRequest.validityPeriod` to all 9 MedicationRequests. This does not change the original measure: the added start dates equal `authoredOn`, and the supply duration was already present. It matters to an implementation that reads only the added fields.
- Aidbox corrects one malformed Observation profile URL and adds `Practitioner/example`. Nine references to that Practitioner are unresolved in the CQFramework copy. All other references resolve, and each resource belongs to the patient of its case.
- `work/input/` holds NDJSON for the engine. `work/expected/reports.json` maps each patient to the period and expected groups. `prepare.py` rejects a MeasureReport in the input.
- Case names are not answers. `06934496-0ea0-4ccd-af2e-da5b94410b58` is called `DENEXPass`, but its report expects no exclusion, and both engines agree with the report.

## What an engine needs

| Group | ELM node types | Functions | Retrieves | ValueSets | Direct codes |
| --- | ---: | ---: | ---: | ---: | ---: |
| Initial population and denominator | 24 | 2 | 8 | 7 | 0 |
| Denominator exclusion | 58 | 23 | 30 | 15 | 15 |
| Numerator | 39 | 14 | 6 | 5 | 1 |

The general CLI stores a projection for code and event queries. CMS130 needs birth dates, Encounters, additional resource types, included libraries and terminology. The [research evaluator](../qi/README.md) reads those fields from a separate input bundle. It checks QI-Core 6.0.0 against the pinned source because the translator omits the model version in ELM.

### Compare CQLbase

Write the engine's results as `{"evaluator": "CQLbase <commit>", "values": {"<patient>": {"CMS130FHIRColorectalCancerScrn.Initial Population": true}}}`. Leave out definitions that the engine cannot evaluate, or set them to `{"unsupported": "<reason>"}`. Then, from `bench/cms130`:

```sh
python3 compare.py results.json --csv comparison.csv
python3 compare.py variant-results.json --expected work/expected/variants.json
```

The exit code is nonzero while any value is a mismatch or unsupported.

Run the variants as well as the 64 cases. No pinned patient has both an exclusion and a true raw numerator, so an engine that ignores the exclusion in scoring still matches all 256 values. The pinned cases also have nobody older than 68 and nobody without a birth date. The variants cover these, along with the edges of the period, a wrong code system and a second Coding. Without a birth date, the raw Initial Population is `null` if there is a qualifying encounter and `false` otherwise.

## Limits

- The variant answers were derived by hand from the CQL. The expected reports come from the measure authors and are the only external answers.
- Neither evaluator filters by profile by default. Two Observations have malformed profile URLs, and two Conditions use a profile that the measure does not retrieve. None of them decides a group here.
- Stratifiers and supplemental data are not compared. The stratifier sections of the expected reports repeat the same population IDs with conflicting counts.
- For independent checks see [SQL on PostgreSQL](../cms130-sql/README.md) and [the isolated Aidbox instance](../aidbox/README.md). These are correctness checks only.
