# Durable writes across two compaction cycles

In the [earlier implementation](incremental.md), committing one more layer after 64 triggered a full rebuild on the writer. This experiment measured all 160 consecutive writes to the same synthetic database. Both runs started with 1,000 Patients and 347,693 Observations in a 450,951,321-byte v3 base. One Observation was inserted for a patient without a calcium result, then corrected 159 times, alternating between two codes.

| Elapsed time in milliseconds | Synchronous rebuild | Background segments |
| --- | ---: | ---: |
| Median | 3.582 | 3.630 |
| 95th percentile | 4.561 | 4.215 |
| Maximum | 31717.408 | 28.467 |
| Write 65 | 31404.447 | 4.215 |
| Write 130 | 31717.408 | 3.514 |
| Sum of the 160 commit intervals | 63710.141 | 613.468 |

[All 160 paired samples](compaction.csv) include the number of unmerged layers observed immediately after each commit. A worker can advance the cutoff between the end of the timer and that observation. The table uses the CSV values rounded to microsecond precision, so the median can differ from the unrounded timer by 0.001 ms. The 95th percentile misses both full rebuilds. The maximum in the new run occurred on write 1.

The old engine replaced the original base file on write 65. The new engine kept the original inode, size and modification time. During the series, the worker merged through generations 64 and 128. The pending journal peaked at 64 layers. Waiting for outstanding local work at the end took 0.024 ms. Opening the live handle again, including restoring both views, took 1280.034 ms and 1264.538 ms respectively.

## What was measured

- [SBCL harness](compaction.lisp), one open durable handle, materialized calcium membership and count, and a persisted change feed. The monotonic timer covers each `apply-batch`, including validation, both view updates, feed publication and data synchronization. It excludes assembling the request, querying the feed, checking answers and reading the index for the layer count.
- After every commit the script checks the affected patient, both changed values and the membership count. It checks every generation in both feeds, retains the final cursor across the wait and compares both complete result maps before and after reopening with direct queries.
- One run per engine on the same shared Linux x86-64 VM with SBCL 2.2.9. Both runs used `taskset -c 0`, including the background thread. The synchronous run came first. We did not clear the OS page cache or reserve a dedicated disk. The runs used separate timing slots on 2026-12-18. Host activity differed between runs, including synthetic data preparation during the earlier run. These are individual observations on a shared machine.
- This is a repeated hot-key workload. It exercises cancellation of intermediate states in one segment. It does not predict the cost of rewriting many different keys or prove sustained throughput with a growing working set. Opening the database still verifies the full base. See [the operating limits](../../docs/usage.md#incremental-writes-and-compaction).

## Partition isolation

The [segment tests](../../tests/segments.lisp) also create 1,024 Observations with duplicate Codings across all 64 partitions. After 64 corrections to a single key, 63 segment files retain their original inode and only the affected file is superseded. The test compares the merged data with a clean import and verifies patient counts through both a pinned reader and a new one. Run `./scripts/test-engine` at the current revision for these checks.

## Reproduce

From the repository root on Linux, [build the engine](../../README.md#quickstart) and prepare the [pinned Synthea input](../synthea/README.md). Use a temporary directory on a local disk with several GiB free for scratch files. The two runs use the same harness. The old checkout needs a copy of it.

```bash
set -euo pipefail
new=33e30bf148f1c2f4601947acb7a976bdf00ca732
old=ed1a1cb3e95a27c09d8c3e3cf1b63bc80f24fe9c
work=$(mktemp -d)
diff -u bench/synthea/1000.json data/synthea-1000/manifest.json
./build/engine import-full "$work/archive.db" data/synthea-1000/input
sha256sum "$work/archive.db"
for rev in "$old" "$new"; do
  mkdir "$work/$rev"
  git archive "$rev" | tar -xf - -C "$work/$rev"
  git show "$new:bench/resident/compaction.lisp" > "$work/$rev/bench/resident/compaction.lisp"
  (cd "$work/$rev" && TMPDIR="$work/" taskset -c 0 sbcl --script bench/resident/compaction.lisp "$work/archive.db") | tee "$work/$rev.log"
done
```

Measured base SHA-256 `0d1f1974cde6bb18b61799cb2b1c16f81d85064fdb5247c15b2894c9f261c82e`. Both runs ended with `Verified 160 changes per view, both feeds and the reopened results.` The benchmark makes private copies of the input. The scratch directory above retains both source archives, logs and the synthetic input for inspection.
