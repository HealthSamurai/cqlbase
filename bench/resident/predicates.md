# Filtering dates and quantities in a snapshot

See the [subsequent patient lookup benchmark](lookup.md) for updated point timings after the reader began reusing the search buffer for filters and counts.

The [reader](../../src/events.lisp) parses the timestamp in place. It checks the calendar by decoding the encoded date only for days 29–31, when a day can roll over into another month. A plain ASCII quantity goes straight into the strict JSON parser's character buffer. Multibyte content still uses UTF-8. A double can be compared directly to an exactly representable nonnegative integer threshold. Fractional thresholds retain the rational comparison. The original experiment below used no value cache. No reimport is needed.

## Results on 5,000 patients

The [5k input](../results/scale.md#reproduce-the-5000-patient-run) contains 1,963,721 Observations. The filters require a 2025 timestamp and optionally an unqualified quantity with the specified system, unit and minimum value on that same Observation. Thresholds here are synthetic workload parameters.

Each cell shows a median over seven passes following one warmup, from `792de38` to `4b88aa1`. Both versions used the same v2 snapshot. The [cohort driver](filter-cost.lisp) verifies every ordered ID vector and every count against answers computed from NDJSON. The [raw samples](predicates/cohorts.csv) separate allocating an ID list from returning its size.

| Query | Patients | List ms | Count ms | Lisp bytes allocated per count |
| --- | ---: | ---: | ---: | ---: |
| Calcium in 2025 | 250 | 4.71 → 2.71 | 4.56 → 2.71 | 509,840 → 66,512 |
| Calcium ≥ 10 mg/dL in 2025 | 100 | 11.24 → 5.66 | 11.28 → 5.68 | 3,775,712 → 1,297,712 |
| Weight in 2025 | 3,771 | 17.25 → 10.08 | 16.66 → 9.66 | 1,710,816 → 68,400 |
| Weight ≥ 90 kg in 2025 | 669 | 40.33 → 24.19 | 41.45 → 24.88 | 17,670,816 → 6,271,040 |

[Point reads](predicates/points.csv) use the [same permutations](mixed.md) of all 5,000 patients. The [optional RocksDB adapter](predicates/rocks.csv) shares the evaluator, so it was rerun on each revision too. Each file build matched 360,000 individual answers, each adapter build 320,000. Point timings are medians of pass means in microseconds per patient. RocksDB still had the lower median on these four filtered cases.

| Query | File µs | RocksDB µs | File Lisp bytes per point |
| --- | ---: | ---: | ---: |
| Calcium in 2025 | 5.81 → 5.30 | 6.22 → 5.19 | 360 → 268 |
| Calcium ≥ 10 mg/dL in 2025 | 7.04 → 6.01 | 7.31 → 5.61 | 1,007 → 517 |
| Weight in 2025 | 11.15 → 9.31 | 9.61 → 7.52 | 655 → 327 |
| Weight ≥ 90 kg in 2025 | 17.37 → 12.93 | 15.61 → 10.44 | 3,844 → 1,562 |

SBCL bytes consed measure allocation traffic. Peak process RSS for the complete file worker barely changed, from 73.88 to 73.51 MiB. Runs were sequential on CPUs 2 and 3 of the shared Linux host, with a 4 GiB limit and swap off. CQL preparation, opening, JSON output and verification are outside the timers. OS file caches were uncontrolled. Each build had a single measured run, so small differences may reflect machine load.

## Reproduce

Follow the [mixed benchmark setup](mixed.md#reproduce). Use absolute paths to the same snapshot in `db`, the generated cases in `cases` and the unmodified Snappy projection in `kv`. Set the RocksDB library path as described there. The saved CSVs label the revisions before and after. Keep the driver from this checkout when running the older revision.

```bash
set -e
out=$(mktemp -d)
driver="$PWD/bench/resident/filter-cost.lisp"
for rev in 792de38 4b88aa1; do
    mkdir "$out/$rev"
    git archive "$rev" | tar xf - -C "$out/$rev"
    (
        cd "$out/$rev"
        sbcl --script "$driver" "$rev" "$db" "$cases" >cohorts.csv
        sbcl --script bench/resident/mixed.lisp ./points
        /usr/bin/time -f 'max_rss_kib=%M' ./points "$rev" "$db" "$cases" >points.csv
        sbcl --script bench/resident/mixed.lisp ./control rocks
        /usr/bin/time -f 'max_rss_kib=%M' ./control rocks "$kv" "$cases" >rocks.csv
    )
done
```

[Boundary tests](../../tests/events.lisp) cover leap days, invalid dates and zones, inclusive endpoints, subsecond precision, escaped and multibyte units, duplicate keys and numeric boundaries. Run `./scripts/test-engine`, `node tests/clinical/check.cjs` and `python3 -B bench/resident/counts.py "$d/input" "$db"` for the engine, JS reference and independent per-patient counts.

## Reusing repeated quantities in one scan

In a filtered population scan of at least 1,024 postings, the reader keeps up to 1,024 decoded quantities. It reuses a value only when the entire serialized quantity matches, including its length. It copies at most 256 bytes per key because the input buffer is refilled in place. Longer quantities and individual lookups take the regular parser path. A collision replaces one entry. No patient IDs or answers are cached. The table goes away when the scan ends.

The [raw results](predicates/quantity.json) compare `49c8c24` with `48480cf` in both execution orders. Each cell gives two warm medians in milliseconds, one for each order. All 576 returned cohorts passed the count, duplicate and sorted ID digest checks.

| Input | Query | Before (ms) | With reuse (ms) |
| --- | --- | ---: | ---: |
| 10k Synthea | Calcium threshold | 9.06 / 8.91 | 7.87 / 8.32 |
| 10k Synthea | Weight threshold | 38.58 / 37.53 | 33.73 / 35.89 |
| 1M short histories | Calcium threshold | 309 / 346 | 175 / 176 |
| 1M short histories | Weight threshold | 2,355 / 2,322 | 1,247 / 1,263 |
| 1M short histories | Calcium date only | 95.6 / 104.9 | 128.8 / 127.9 |
| 1M short histories | Weight date only | 691 / 720 | 713 / 708 |

The wide generator repeats just 41 weight values. Expect smaller gains on high-cardinality data. **Calcium date-only regressed in both mixed runs** even though it never decodes a quantity. These runs do not establish the cause. Peak RSS across all eight queries at 1M fell from 330 / 329 MiB to 312 / 311 MiB. In a separate Linux arm64 allocation check, the median bytes allocated by one 1M weight threshold call fell from 1,055,241,008 to 35,052,944 for patient IDs and from 1,020,678,016 to 309,872 for counts. Allocated bytes are cumulative traffic within the call.

To reproduce, use the [dashboard inputs](../dashboard/README.md#reproduce-a-population-run) and the same v2 snapshot for both revisions. Build the [file worker](../dashboard/worker.lisp) with each revision, then use the dashboard driver with one CPU (3), a 3,584 MiB limit, no swap and uncontrolled file caches. Run all eight CQL files in dashboard order for nine passes. Discard the first two for warm medians. Repeat in reverse build order. For the allocation check use SBCL's `get-bytes-consed` before and after each prepared `execute-query` call on the same open database, one warmup and three measured calls per output mode.
