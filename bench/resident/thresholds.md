# Counting patients with repeated observations

For `Count([Observation: Code …]) >= N` with a positive integer literal, the selected code group already orders patients and their events. We can emit the patient on their Nth distinct qualifying event. The scanner remembers the previous accepted key and one running count. Repeated codings in an Observation contribute once. A request for only the size of the cohort skips the ID string for each result. The same reader can also emit the IDs in order.

A zero threshold can include patients with no such Observation. The full evaluator still handles this case, comparisons with null, uncoded counts, compound expressions and `--values`. The latter retains false and null answers. The version 1 guard for missing Observation totals still applies.

## Open database results

Seven timed calls per prepared query after checking a list and a count. Median wall time and median bytes allocated by SBCL per call, measured on the [5,000-patient v2 snapshot](../results/scale.md#reproduce-the-5000-patient-run). The [typed baseline](thresholds/typedbase.csv) is `1d52e33`. The [optimized typed engine](thresholds/live.csv) is `c66e320`. Both ran separately on CPUs 2 and 3 of the same Linux VM, with a 4 GiB limit and no swap. These are warm calls. Startup, translation, opening the file, serialization and writing output are excluded.

| Selection | Patients | Before ms | After ms | Before bytes | After bytes |
| --- | ---: | ---: | ---: | ---: | ---: |
| Any weight 29463-7 | 5,000 | 26.54 | 4.71 | 388,544 | 68,400 |
| At least two calcium tests | 565 | 11.56 | 4.39 | 4,687,904 | 66,512 |
| At least two high calcium tests in 2025 | 44 | 21.82 | 17.34 | 7,979,472 | 6,206,864 |

The first row also benefits from using the importer's existing eight-byte newline search and a specialized comparison for the ID prefix. The filtered case still decodes dates and quantities. A large event can grow the temporary input buffer. Allocation estimates use SBCL's process counters, which update in chunks. They do not measure peak process memory. [Earlier baseline](thresholds/before.csv) and [earlier optimization](thresholds/after.csv) show the same experiment before typed execution, at `8e4e6d5` and `3705aeb`.

## Reproduce

Use the [resident setup](README.md#reproduce) with the same snapshot at an absolute path in `db`. Run from a checkout containing this report. Use a fresh directory for each archive. The [driver](thresholds.lisp) changes the year in the existing test expression to cover the source data. The [separate oracle](counts.py) computes expected counts from synthetic source NDJSON. Across four date and quantity filters, 20,000 integers, all four repeat cohorts after sorting and their sizes matched. The cohorts contained 206, 44, 714 and 104 patients. The clinical suite also compares native source and translated ELM with the JS reference on positive and zero thresholds.

```bash
set -e
out=$(mktemp -d)
driver="$PWD/bench/resident/thresholds.lisp"
for rev in 1d52e33 c66e320; do
    mkdir "$out/$rev"
    git archive "$rev" | tar xf - -C "$out/$rev"
    (cd "$out/$rev" && sbcl --script "$driver" "$rev" "$db") >"$out/$rev.csv"
done
./scripts/test-engine
node tests/clinical/check.cjs
python3 -B bench/resident/counts.py "$d/input" "$db"
```
