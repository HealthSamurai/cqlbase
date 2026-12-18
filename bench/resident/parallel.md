# Parallel population queries

`execute-query-parallel` partitions the population by patient. Each worker opens its own file description on the pinned snapshot and runs indexed queries with `:patient`. For retained-resource expressions, the caller groups records once and shares that read-only input across workers. The caller gets the same result as from `execute-query` with the same mode.

```lisp
(cqlbase:execute-query-parallel db query :workers 3 :memory-budget (* 512 1024 1024))
```

Both limits are required. `:count t` and `:values t` work as in `execute-query`. Boolean cohorts are sorted vectors of IDs. Every other type, including `:list`, returns a table of patient IDs to values and keeps zero, false, null and an empty list distinct.

## Limits and failures

- `:workers` accepts 1 to 64. The call starts at most one thread per patient.
- `:memory-budget` is in bytes. Before starting threads, the call reserves space for the ID and value vectors, the output, thread stacks, read buffers and each worker's copy of the group directory. Workers then add the estimated size of each collection they retain. Exceeding the budget signals `memory-budget-exceeded`.
- The budget is an estimate. It leaves out garbage awaiting collection, temporary evaluator data, buffers grown for oversized events and the separator cache, which can reach about 272 KiB per large group and worker. Use the SBCL heap size or a cgroup for a hard limit. Structure instances count without the objects in their slots.
- The first worker error stops the others after their current patient. The caller joins every thread, closes the streams and receives the original condition. If several patients are invalid, which error arrives first can vary. A timeout in the caller has the same cleanup.
- On Linux the workers reopen the inode through `/proc/self/fd`. Replacing, deleting or updating the database does not change the result. Without `/proc` the call fails. Other systems reopen the path and fail if it now names another file.

## When to expect a gain

The population evaluator reads each coding group once. A parallel run performs an index search per patient and group, which costs more CPU. Extra workers have to make up for that difference. Queries that spend their time evaluating each patient are better candidates than plain code or count lookups.

On the shared four-vCPU Linux VM, only two of seven workloads showed a gain at 10,000 patients. The three-worker `HighInPeriod` run was 1.17 times as fast as the default. The four-worker `RepeatHigh` run was 1.07 times as fast. Both first improved at 10,000 patients with three or four workers. No other parallel arm stayed faster through the largest tested size.

The table reports median wall time in milliseconds over five rounds. [All 525 samples](parallel.csv) cover 100, 1,000 and 10,000 synthetic patients, SBCL 2.2.9 on CPUs 0–3, a 4 GiB Lisp heap and a 1 GiB query budget. These measurements used the indexed evaluator during development on the kernel branch before the retained-resource changes. Other development and smoke tests shared the VM. Small timing differences may disappear under different load.

| Query | Mode | Default | 1 worker | 2 workers | 3 workers | 4 workers |
| --- | --- | ---: | ---: | ---: | ---: | ---: |
| `InInitialPopulation` | default | 0.94 | 29.46 | 14.33 | 15.04 | 14.93 |
| `InInitialPopulation` | count | 0.59 | 24.49 | 13.96 | 14.21 | 14.46 |
| `ObservationCount` | default | 2.99 | 3.20 | 3.25 | 3.59 | 3.98 |
| `NoCalcium` | default | 4.38 | 25.52 | 15.63 | 15.22 | 15.82 |
| `HighResult` | default | 15.11 | 44.05 | 24.01 | 24.65 | 24.95 |
| `HighInPeriod` | default | 20.65 | 46.25 | 26.40 | 17.58 | 17.77 |
| `RepeatHigh` | values | 21.65 | 56.45 | 27.64 | 20.34 | 20.21 |

## Reproduce

Run from the repository root on Linux with several free CPUs and no other benchmark. The arguments are a work directory, patient counts, worker counts, rounds and a memory budget in MiB. The driver generates synthetic data and reuses any snapshot of the same size in that directory, so start with an empty one.

```bash
work=$(mktemp -d)
taskset -c 0-3 sbcl --dynamic-space-size 4GB --script bench/resident/parallel.lisp \
    "$work" 100,1000,10000 1,2,3,4 5 1024 >"$work/samples.csv" 2>"$work/crossover.csv"
```

To measure other queries, append a library and its definitions, for example `tests/clinical/Counts.cql HighInPeriod RepeatHigh`.

Every arm must match the single-thread result before timing and after each sample. Arms rotate within each round and a full collection runs before each sample. Worker count `0` in the samples is `execute-query`. Wall time, process CPU time and SBCL allocation exclude import, compilation and opening the database. Allocation counters update in chunks.

The crossover table gives the smallest tested population from which the median parallel time stays lower at every larger tested size. `none` means the largest size was not faster. `speedup_at_largest` divides the single-thread median by the parallel median.

The [tests](../../tests/parallel.lisp) compare all three result shapes with 1, 2, 3 and 8 workers on the planner fixture. They also cover budgets, worker errors, cancellation, replaced files and store updates.
