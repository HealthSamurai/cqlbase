# Local command measurements

The revision IDs in the reports, samples and scripts refer to the public Git history. Each revision has the same file tree as the original benchmark build. Only the revision labels changed when the history was prepared for publication.

For prepared queries on open databases, see the [resident benchmark](resident/README.md) and [reader improvements](resident/scan.md#directory-lookup-follow-up). The `resident` stage runs one worker per system. Its peak covers the whole worker and its internal samples time each query separately.

The [RocksDB experiment](../research/rocks/README.md) compares the same v2 data with compressed and uncompressed key-value storage, including single-patient reads and synchronous updates.

Use [the same synthetic input](synthea/README.md) for both builds. Verify membership before interpreting speed. Run one engine at a time on the same CPUs, RAM budget and disk. This harness measures local commands with no persistent server. An external server or separately launched container would escape its accounting. It cannot provide a comparable peak for that setup.

## Linux setup

Use Linux with cgroup v2, memory.peak, cgroup.kill, systemd with DelegateSubgroup support and Python 3.11+. A transient unit delegates an isolated subtree. Run the workload as the project user. On a four-CPU test machine the outer service has CPUs 2 and 3, 4 GiB total, and no swap. Each command has a fresh 3,584 MiB limit within it. Choose suitable host CPUs and leave headroom for the parent and OS. Commands below assume the repository root. Set PROJECT_USER to the unprivileged user who owns this checkout.

```bash
scope() {
  sudo systemd-run --quiet --pipe --wait --collect --uid="${PROJECT_USER:?}" \
    --working-directory="$PWD" -p Delegate=memory -p DelegateSubgroup=runner \
    -p MemoryMax=4G -p MemorySwapMax=0 -p AllowedCPUs=2,3 "$@"
}
scope /usr/bin/python3 bench/measure.py --input tests/data --build fixture --threads 1 \
  --mode ids --stage repeat --query smoke --memory-mib 256 --out results/smoke -- /bin/echo OK
```

Expect nine rows in `results/smoke/samples.jsonl`. Exercise failure handling by rerunning with a fresh output directory and replacing the final `-- /bin/echo OK` with `--timeout 0.1 -- /bin/sleep 3`. Expect one timeout row and a nonzero exit. Never put credentials in the command arguments. Keep host metadata, full logs and raw data local.

## Measurement boundaries

- `--stage import` covers the complete import to a new persistent database. Use `--mode load`. `--stage total` runs both import and query as children of one shell with another new database. Its peak is measured, not a sum.
- `first` is the first fresh-process query against the saved database. Use `changed` for another code and `repeat` for two warmups followed by seven measured fresh processes. Run `translate` separately to save a query artifact. Label prepared runs distinctly. Record the input code, parameters and patient ID if applicable in `--query`. Keep `ids`, `count` and `patient` runs separate.
- `--threads` records the engine configuration. Configure the engine itself in the command. The service restricts CPU affinity. `--file-cache` and `--result-cache` are annotations. A new process does not flush the OS cache. This harness never drops host caches. It hashes input files after sampling, which can warm them for later commands.
- Use `--database` for the persistent file or directory and `--index` only for separate index files. Disk counts are logical bytes after exit. Embedded indexes are part of database bytes. Missing paths are null. Host RAM, parent cap and per-command cap are separate from observed peaks.
- `wall_ns` spans child launch, startup, translation if applicable, query, output to a file and process exit. Internal timings belong in engine output, separate from wall time. Every command gets stdout and stderr logs. The driver requires a foreground command that waits for its children.
- `cgroup_peak_bytes` covers the command tree and pages charged to its cgroup, including file cache. Shared pages already charged elsewhere may be absent. Linux wait4 `max_rss_kib` is a high-water mark for a single process including inherited memory, never a sum over processes. It can exceed the cgroup peak. Do not mix the two.
- Inspect `run.json` for build, command, input hashes, limits and host metadata, `samples.jsonl` for raw outcomes and `summary.json` for measured median and range excluding warmups. A timeout, OOM kill or command error stops the series without a successful summary. If cgroup controls are unavailable, setup fails instead of running uncapped.

## FHIR4DS on disk

Use the [pinned environment and private TMPDIR](fhir4ds/README.md). The persistent adapter exists because the initial in-memory check combines import and query and cannot reopen data in a new process. It passes batches of 10,000 resources to the public FHIRDataLoader.load_resources method, uses two DuckDB threads and verifies native extensions. Use a new path after any failed import. Only pass trusted SQL generated by the translator.

```sh
p=bench/fhir4ds/persistent.py
.venv/bin/python "$p" import results/test.db tests/data
.venv/bin/python "$p" query results/test.db examples/Cohort.cql
.venv/bin/python "$p" translate results/test.db examples/Cohort.cql > results/cohort.sql
.venv/bin/python "$p" query-sql results/test.db results/cohort.sql
```

Both queries should emit the JSON array of matching IDs A and D. The timed SQL section includes DuckDB planning and fetching all patient rows. Filtering the Boolean rows into an ID array, JSON output and connection setup are included in wall time. This adapter measures only the Boolean cohort workflow.
