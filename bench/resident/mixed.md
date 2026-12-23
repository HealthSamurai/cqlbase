# Looking up one patient on an open database

The [follow-up comparison](lookup.md) repeats this workload after changes to the event predicates and the search buffer. It includes a separate count of read requests.

The [original experiment](../../research/rocks/README.md) compared a population scan with two RocksDB Gets on one patient. Here both file readers use a binary search. We visit **all 5,000 patients** in a permuted order, including patients with no matching events. On the common unfiltered codes the new reader is close to the RocksDB adapter. RocksDB still wins on the weight filters. The single-file engine keeps its existing import, query API, pinned snapshots and dependencies.

## Measurements

Time is the median of seven pass means in microseconds per lookup, after one warmup pass. Each pass makes 5,000 calls per expression. The last two columns show median SBCL bytes allocated per call. They measure allocation traffic, including temporary objects released by GC. Speedup divides the original file time by the new file time.

| Query | Old file µs | New file µs | RocksDB µs | Speedup | Old B | New B |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Calcium 17861-6 | 31.31 | 4.16 | 4.49 | 7.53× | 16,856 | 249 |
| Rare 2857-1 | 16.76 | 3.79 | 4.26 | 4.42× | 16,770 | 242 |
| Frequent 29463-7 | 35.92 | 4.92 | 5.17 | 7.30× | 16,888 | 242 |
| Absent from directory | 1.10 | 1.10 | 4.45 | 1.01× | 223 | 255 |
| Calcium in 2025 | 36.90 | 5.53 | 5.49 | 6.67× | 19,196 | 347 |
| Calcium in 2025 ≥ 10 mg/dL | 40.63 | 7.01 | 6.46 | 5.80× | 20,892 | 994 |
| Weight in 2025 | 59.62 | 11.00 | 8.58 | 5.42× | 25,018 | 688 |
| Weight in 2025 ≥ 90 kg | 79.36 | 17.60 | 13.82 | 4.51× | 33,576 | 3,837 |
| Integer calcium count | 38.58 | 5.78 | — | 6.67× | 20,331 | 589 |

Raw passes for [old](mixed/baseline.csv), [new](mixed/native.csv) and [Snappy RocksDB](mixed/rocks.csv) include round zero. The [worker measurements](mixed/workers.csv) include open time, preparation, answers and the runtime in peak process RSS. All three used prepared CQL and one open handle. Opening is timed separately, once per worker. Time to open the file increased from 6.57 to 7.25 ms in these samples. The RocksDB adapter took 10.08 ms. First calls, OS cache state, process startup, CLI invocation and concurrent queries can have very different costs.

| Worker | Max RSS MiB | Live Lisp heap delta after open | After all queries |
| --- | ---: | ---: | ---: |
| Old file | 128.46 | 924,784 B | 941,008 B |
| New file | 74.21 | 451,936 B | 690,320 B |
| RocksDB | 107.80 | — | — |

The file keeps validated ASCII patient IDs in one-byte strings. Each handle reuses one 8 KiB search buffer under its existing lock. Each touched code group remembers at most 2,047 binary search separators, filled on demand. A separator holds an ID and two byte offsets. The reader still scans the matching events and applies the current predicate on every call. Huge events can require a larger temporary buffer. Live heap deltas compare full collections against the prepared worker before open. These deltas have GC noise and omit native memory, which makes the small negative RocksDB deltas in the CSV uninformative. Process RSS excludes the separate cost of the system file cache. The file stayed at 338,984,816 bytes.

## Correctness and scope

The [generator](mixed.py) checks hashes from the [Synthea manifest](../synthea/5000.json) and computes answers directly from the source NDJSON. The [worker](mixed.lisp) checks every individual result after each timed pass, including integer zeros. Each file version answered 360,000 calls correctly. The optional adapter supports the eight Boolean cases only and answered 320,000 correctly. The weight code matches every patient, the calcium code matches 677 and the rare code matches 48. We also compared all eight cohort ID vectors from the adapter with the new file reader.

The input contains 1,963,721 Observations. Each worker ran separately on CPUs 2 and 3 under a 4 GiB limit with swap disabled on the [shared Linux machine](../results/README.md#reproduce). The OS file cache was uncontrolled. The order was old file, adapter, then new file after tuning. This is a repeatable small-scale workload, with one run per reported build. Small cross-engine differences need more runs to establish a ranking.

## Reproduce

Use the [5k input](../results/scale.md#reproduce-the-5000-patient-run), an existing v2 snapshot from that input, SBCL and Python 3.12. The adapter also requires the [RocksDB dependencies](../../research/rocks/README.md#reproduce). Run from revision `15153b9` with absolute `db` and `d` paths to the snapshot and input directory, respectively. Set `LD_LIBRARY_PATH` for RocksDB if needed. Use the same CPU and memory limits for every worker. The original run reused a verified Snappy projection from the previous experiment.

```bash
set -e
out=$(mktemp -d)
mkdir "$out/old"
git archive 5a9007f | tar xf - -C "$out/old"
python3 -B bench/resident/mixed.py "$d/input" "$out/cases"
sbcl --script research/rocks/load.lisp "$db" "$out/kv"
(cd "$out/old" && sbcl --script bench/resident/mixed.lisp "$out/baseline")
sbcl --script bench/resident/mixed.lisp "$out/native"
sbcl --script bench/resident/mixed.lisp "$out/rocks" rocks
for backend in baseline rocks native; do
    path=$db
    if [ "$backend" = rocks ]; then path="$out/kv"; fi
    /usr/bin/time -f 'max_rss_kib=%M' "$out/$backend" "$backend" "$path" "$out/cases" \
      >"$out/$backend.csv" 2>"$out/$backend.log"
done
```

Revision `5a9007f` adds the harness and restores the adapter's own byte comparison on top of the original engine at `3367173`. Keep the generated cases, resources, databases and individual patient IDs outside Git.
