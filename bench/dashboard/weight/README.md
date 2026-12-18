# The 90 kg query against a purpose-built ClickHouse table

How quickly can we get the answer if we design a table for this question and write the SQL by hand? This side experiment uses embedded ClickHouse (chDB). It is separate from the [four-product benchmark](../README.md).

The [synthetic export](../wide.py) has 1,000,000 patients and 8,910,746 observations. Both engines use LOINC 29463-7, a timestamp in 2025 UTC and a UCUM value of at least 90 kg on the same observation. Every patient has observations in this fixture. The values have no clinical meaning.

| Warm median, one CPU | ClickHouse SQL via chDB | CQLbase |
| --- | ---: | ---: |
| [List of unique patient IDs](../../../web/examples/weight.cql) | 0.520 s | 1.300 s |
| [Distribution of readings per person](../../../web/examples/distribution.cql) | 0.275 s | 1.961 s |

[Samples in nanoseconds](results.json) · [SQL and schema](click.py) · [CQL runner](native.lisp) · [Verifier](check.py)

Both engines returned the same 620,260 distinct IDs. There were 1,024,273 matching readings. The six bins for zero, one, two, three, four and five or more readings were 379,740 / 344,900 / 179,433 / 69,992 / 20,307 / 5,628. The verifier checks the source hashes, every ID list against the [independent digest](../results/1000000.json), duplicate IDs, totals and bins, including the first pass. The bins were counted separately from the input. To recompute them, use the `weight_high` counter in [count_events](../../resident/filters.py) and count patients by `min(5, counter[patient])` over the entire Patient set.

## What was timed

- CQLbase at `3522827` on SBCL 2.2.9 opened the existing dashboard v2 snapshot. It prepared both CQL files once, then ran the actual ID query and the [playground histogram](../../../web/query.lisp) in process.
- Python 3.12.3 and chDB 4.5.1 (ClickHouse 26.11.1.1) opened a MergeTree with typed columns ordered by coding system, code, UTC year, patient and time. This places one year's weights together. It stores all events. SQL parsing and execution are included on every call. Query and query-condition caches were disabled.
- The ID timer ends with a complete collection of strings. For chDB this includes decoding the TSV response in Python. Its median to the TSV buffer alone was 0.488 s. The chart timer includes assembling counts. Both exclude ingestion, startup, validation, JSON logging, HTTP and rendering.
- On the same shared Linux VM, workers ran sequentially on CPU 0 with a 3,584 MiB cgroup limit and swap disabled. An untimed data import ran on other CPUs. OS file caches were uncontrolled. Each fresh process ran the list followed by the chart three times. The median pools rounds two and three from each of two processes per engine. Four warm samples per cell give a comparison for this fixture and layout only.

## Reproduce

From the repository root, use the [dashboard setup](../README.md#reproduce-a-population-run) to generate the million-patient input and build `study.db` and `typed.db`. The latter is the existing typed projection made by `bench/resident/filters.py`. Install the [web dependencies](../../../web/README.md) for SBCL. Set `input` to the input directory and `out` to the directory holding both databases. Keep the work directory private. Worker output contains synthetic IDs.

```bash
set -e
scope() {
  sudo systemd-run --quiet --pipe --wait --collect --uid="$(id -un)" \
    --working-directory="$PWD" -p MemoryMax=3584M -p MemorySwapMax=0 \
    -p AllowedCPUs=0 env OMP_NUM_THREADS=1 OPENBLAS_NUM_THREADS=1 "$@"
}
work=$(mktemp -d)
d=bench/dashboard/weight
python3 -m venv "$work/env"
py="$work/env/bin/python"
"$py" -m pip install chdb==4.5.1 chdb-core==26.11.1 duckdb==2.0.1
"$py" - "$out/typed.db" "$work/all.parquet" <<'PY'
import duckdb, sys
with duckdb.connect(sys.argv[1], read_only=True, config={"threads": 1, "memory_limit": "1100MB"}) as db:
    db.sql("""SELECT id AS patient_id, system_uri, code, epoch_ms(instant) AS at_ms,
                     unit_system, unit_code, amount
              FROM events JOIN patients ON patient_ref = 'Patient/' || id""").write_parquet(
                  sys.argv[2], compression="snappy")
PY
"$py" "$d/click.py" "$work/ch" load "$work/all.parquet"
for run in sql1 cql1 cql2 sql2; do
  case "$run" in
    sql*) scope "$py" "$d/click.py" "$work/ch" 3 >"$work/$run.jsonl" ;;
    cql*) scope sbcl --dynamic-space-size 640 --noinform --no-userinit --no-sysinit \
            --script "$d/native.lisp" "$out/study.db" 3 >"$work/$run.jsonl" ;;
  esac
done
"$py" "$d/check.py" "$input" "$work"
```

Use a non-root account with permission to start transient units on a [Linux host](../../README.md#linux-setup). Compare the printed results with [results.json](results.json).
