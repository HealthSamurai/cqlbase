# Small durable writes on 1,000 synthetic patients

A single new Observation changed the calcium cohort from 129 to 130 patients. The same [benchmark](incremental.lisp) used two private copies of a 450,951,321-byte v3 snapshot, one full-rewrite directory (`CQL1`) and one incremental directory (`CQL2`). Each had a materialized Boolean query, a materialized count and a change feed.

| Operation | Wall time | Bytes submitted to write calls |
| --- | ---: | ---: |
| Insert, full rewrite | 32.485 s | 2,796,639,557 |
| Insert, incremental | 4 ms | 800 |
| Incremental correction, 10 trials | 3 ms median, 2–3 ms range | 931–934 |
| Reopen after full rewrite | 1.253 s | 0 |
| Reopen with eleven layers | 1.246 s | 0 |
| Manual compaction | 32.544 s | 2,796,639,206 |

The incremental insert left the base file in place. Ten successive corrections alternated between LOINC 718-7 and 17861-6 on the same Observation, ending with its original code. All eleven layers together took 5,731 bytes. The two stores then held the same logical records. The test checked the change feed, reopened both stores, compared each view with a fresh query and verified byte-for-byte equality of the full and compacted snapshots.

The write timings start on an open live handle and include `apply-batch`, view maintenance, feed publication and synchronization. Reopens include checksum verification of the full base, catalog creation and layer replay. Manual compaction rebuilds the full snapshot, preserves the generation and includes opening the store. A batch that would exceed 64 layers or 16 MiB of layers also triggers a synchronous full rebuild. Budget for that occasional pause and for scratch disk space.

## Reproduce

From the repository root on Linux, follow the [build instructions](../../README.md#run-cqlbase) and the [pinned Synthea recipe](../synthea/README.md). The [input manifest](../synthea/1000.json) covers 1,000 Patients and 347,693 Observations. Use a fresh directory with several GiB free for scratch files.

```sh
./scripts/build
diff -u bench/synthea/1000.json data/synthea-1000/manifest.json
./build/engine import-full archive.db data/synthea-1000/input
sha256sum archive.db
taskset -c 0 sbcl --script bench/resident/incremental.lisp archive.db
```

The measured base had SHA-256 `0d1f1974cde6bb18b61799cb2b1c16f81d85064fdb5247c15b2894c9f261c82e`. The benchmark reuses the full snapshot prepared during earlier storage tests. The benchmark does not modify the source snapshot.

## Run log

Engine and harness `c19477a6f1f787be0c0060568634b7cbba7056e9` on 2026-12-18, SBCL 2.2.9 on a shared Linux VM, one logical CPU. A separate Synthea generation job ran on CPU 2. The full rewrite ran first. The OS page cache was left in place. SBCL's clock has about 1 ms resolution here. Linux `/proc/self/io` reports `wchar`, which includes temporary files and excludes filesystem write amplification. These numbers describe this run only. The insert comparison is a single sample for each path. It cannot establish a typical latency or a percentile.

```text
Base snapshot 450951321 B
full 1000 patients 348693 resources 129 initial matches
full insert 32485.113 ms 2796639557 B
full reopen 1253.005 ms 0 B
incremental 1000 patients 348693 resources 129 initial matches
incremental insert 4.000 ms 800 B
incremental correction 3.000 ms 931 B
incremental correction 2.999 ms 933 B
incremental correction 3.000 ms 931 B
incremental correction 2.000 ms 933 B
incremental correction 3.000 ms 931 B
incremental correction 3.000 ms 933 B
incremental correction 3.000 ms 931 B
incremental correction 3.000 ms 933 B
incremental correction 3.000 ms 932 B
incremental correction 3.000 ms 934 B
11 layers 5731 B
incremental reopen 1246.004 ms 0 B
manual compaction 32544.113 ms 2796639206 B
Full and compacted snapshots are byte-identical.
```
