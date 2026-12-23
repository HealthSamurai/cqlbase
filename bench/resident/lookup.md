# Looking up one patient in a database of 5,000 synthetic patients

Prepared CQL ran on one open database. Every pass visited each patient once, in a different order each round. The [driver](mixed.lisp) checked every answer against [independent results from NDJSON](mixed.py). The starting point is `5a9007f` from the [first comparison](mixed.md). The measured reader and the Snappy RocksDB adapter use `17c844c`. Both use the same [event predicates](predicates.md).

## End-to-end lookup on an open handle

Times are microseconds per patient. Each cell is the median of 14 pass means, seven per process after a warmup. Speedup compares the two file readers. Allocations are median SBCL bytes per lookup across the same passes.

| Prepared query | Original file µs | Updated file µs | RocksDB µs | Speedup | File bytes allocated, original → updated |
| --- | ---: | ---: | ---: | ---: | ---: |
| Calcium 17861-6 | 31.16 | 2.95 | 4.65 | 10.56× | 16,856 → 52 |
| Rare 2857-1 | 17.10 | 2.55 | 4.37 | 6.71× | 16,770 → 46 |
| Frequent 29463-7 | 36.63 | 3.52 | 5.43 | 10.41× | 16,888 → 46 |
| Code absent from directory | 1.18 | 0.57 | 4.57 | 2.08× | 223 → 33 |
| Calcium in 2025 | 37.73 | 3.64 | 5.18 | 10.36× | 19,196 → 52 |
| Calcium ≥ 10 mg/dL in 2025 | 41.57 | 4.46 | 5.70 | 9.32× | 20,892 → 301 |
| Weight in 2025 | 60.87 | 6.47 | 7.56 | 9.41× | 25,018 → 92 |
| Weight ≥ 90 kg in 2025 | 80.08 | 10.52 | 10.41 | 7.61× | 33,576 → 1,340 |
| Integer calcium count | 39.24 | 4.26 | — | 9.22× | 20,331 → 52 |

The [six workers](lookup/overall.csv) verified 2,080,000 answers including warmups. Each file worker checked 360,000 results, including the actual integer counts. Each adapter worker checked 320,000 Boolean results. The file had the lower median on seven of eight shared queries. A 1% difference on the weight threshold is too small to rank the two readers. The adapter measures one CFFI implementation and key layout. This result does not generalize to every RocksDB application.

[Peak RSS](lookup/overall-memory.csv) was 128.47 MiB for the original file worker, 73.30 MiB for the updated worker and 108.04–108.22 MiB for RocksDB. RSS includes the runtime and benchmark data. It excludes the separate system file cache. Allocated bytes measure temporary traffic and cannot predict RSS. The same 338,984,816-byte v2 snapshot was used throughout. The [compressed projection](../../research/rocks/README.md#shared-byte-evaluator) still saves disk space.

A separate [file-only run](lookup/repeat.csv) gave 31.48 → 3.33 µs for calcium and 82.23 → 11.75 µs for the weight threshold. Peak RSS [repeated](lookup/repeat-memory.csv) within 0.01 MiB. Opening the original file took 5.99–7.59 ms across both series and opening the updated file took 6.76–7.56 ms. These timings exclude process startup, CQL preparation, database open, output serialization and result verification from each lookup. See the [fresh CLI experiment](fresh.md) for a separate process per query.

## What changed in the last step

The [reader](../../src/seek.lisp) keeps a bounded set of binary search separators and rounds the last level up, still capped at 2,047 separators per accessed group. The final probe can read ahead to the end of the coding group. A filter or count continues inside that same 8 KiB buffer when possible. A probe now uses the resource kind, system and code directly. Temporary keys have stack lifetime. The database caches no patient answers.

To isolate this change, compare `d2bf2aa` with `17e6e69`. The [timings](lookup/samples.csv) and [instrumented reads](lookup/reads.csv) came from separate processes. The table counts calls to `pread` and requested bytes across 5,000 lookups after warmup. The OS may satisfy these from memory.

| Query | µs per patient | Read requests | Requested MB |
| --- | ---: | ---: | ---: |
| Calcium | 3.92 → 2.77 | 6,165 → 5,000 | 39.72 → 40.94 |
| Frequent code | 4.47 → 3.30 | 6,557 → 5,000 | 38.88 → 40.95 |
| Weight in 2025 | 8.51 → 6.08 | 11,621 → 5,129 | 80.34 → 42.01 |
| Weight ≥ 90 kg in 2025 | 12.00 → 9.96 | 11,705 → 5,275 | 81.03 → 43.20 |

Reading ahead requested slightly more bytes on simple lookups. The [live Lisp heap delta](lookup/memory.csv) after all queries grew from 739,552 to 839,200 bytes in this step. Peak worker RSS stayed near 74 MiB. Live deltas are measured after full GC relative to the prepared worker before open. They exclude native allocations and can be negative for the adapter.

## Reproduce

Use the [mixed benchmark setup](mixed.md#reproduce) to prepare absolute paths to the v2 snapshot in `db`, generated cases in `cases` and Snappy projection in `kv`. Set `LD_LIBRARY_PATH` as needed. The input has 1,963,721 Observations. Workers ran sequentially under Linux with SBCL 2.2.9, a 4 GiB limit and swap disabled. The comparison used CPU 3 on the [shared host](../results/README.md#reproduce) without flushing the OS file cache. Each round visits sorted patient IDs at index `(397 × i + 611 × round) mod 5000`. Keep round zero for correctness only.

```bash
set -e
out=$(mktemp -d)
driver="$PWD/bench/resident/reads.lisp"
for rev in 5a9007f 17c844c d2bf2aa 17e6e69; do
    mkdir "$out/$rev"
    git archive "$rev" | tar xf - -C "$out/$rev"
    (cd "$out/$rev" && sbcl --script bench/resident/mixed.lisp ./worker)
done
for rev in 17c844c 17e6e69; do
    (cd "$out/$rev" && sbcl --script bench/resident/mixed.lisp ./control rocks)
done
run_lookup() (
    cd "$out/$1"
    label=$2
    bin=./worker
    path=$db
    case "$label" in rocks*) bin=./control; path=$kv; label=rocks ;; esac
    /usr/bin/time -f 'max_rss_kib=%M' taskset -c 3 "$bin" "$label" "$path" "$cases" \
      >"$out/$2.csv" 2>"$out/$2.log"
)
run_lookup d2bf2aa before1
run_lookup 17e6e69 after1
run_lookup 17e6e69 after2
run_lookup d2bf2aa before2
run_lookup 17e6e69 rocks
for rev in d2bf2aa 17e6e69; do
    (cd "$out/$rev" && sbcl --script "$driver" "$db" "$cases" >reads.csv)
done
run_lookup 5a9007f start1
run_lookup 17c844c rocks1
run_lookup 17c844c end1
run_lookup 17c844c end2
run_lookup 17c844c rocks2
run_lookup 5a9007f start2
```

For the file-only repeat, omit the two adapter calls in the last series. The combined CSVs use the run labels in the first column. The adapter itself always receives `rocks`. Use `sbcl --script bench/resident/check-groups.lisp "$db"` to check every directory entry, group boundary, cohort and count against a line-by-line scan. It also accepts multiple snapshots. The v1, v2 and v3 fixtures checked 240, 248 and 6 groups respectively.
