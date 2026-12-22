# Direct DuckDB SQL control

This is a fixed, parameterized LOINC lookup for [#28](https://github.com/HealthSamurai/cqlbase/issues/28). It bypasses CQL, FHIR4DS and extension registration. It reads the [verified input](../../bench/synthea/1000.json) directly into two tables, retaining all patient IDs and one row per coding with its system, code, subject reference and Observation ID. The rows are ordered by system, code and subject. This query-specific projection assumes validated files. It does not duplicate CQLbase's malformed-input checks, external sorting for reference validation or atomic publication.

On DuckDB 2.0.1 and Python 3.12.3, the projection contained 1,000 patients, 347,693 Observations and 350,804 codings. [Raw samples](../../bench/results/duckdb.csv) used the same host, CPUs 2 and 3, 3,584 MiB per command, no swap, two DuckDB threads, and uncontrolled file cache as the [paired comparison](../../bench/results/README.md). Every sorted result matched the corresponding independent ID list, including duplicate detection. CQLbase on the same input returned the same 129 original IDs, 11 rare IDs and no IDs for the absent sentinel.

| Stage | Wall ms | Peak cgroup MiB | IDs |
| --- | ---: | ---: | ---: |
| Import | 754.51 | 220.52 | — |
| First 17861-6 | 174.11 | 27.31 | 129 |
| Changed 14804-9 | 177.99 | 27.20 | 11 |
| Repeated 17861-6 | 166.85 | 27.29 | 129 |
| Absent control | 167.01 | 24.18 | 0 |

The database occupied 8,925,184 bytes. The repeated query used two warmups followed by seven fresh processes (165.58–194.17 ms). Its median SQL and fetch time after connecting was 8.52 ms. The latter excludes Python startup, database opening and JSON emission. Comparing it to CQLbase's 33.01 ms whole CLI time would use different boundaries. Against the 166.85 ms fresh-process median, the saved ELM CLI used 5.06× less wall time and 3.32× less peak cgroup memory. The direct SQL import was about 38× faster than CQLbase's single measured import. The result combines physical layout, different validation work and different runtimes. It cannot isolate any one factor.

## Reproduce

From the repository root, use the [pinned Python environment](../../bench/fhir4ds/README.md), [Synthea input](../../bench/synthea/README.md) and [scope function](../../bench/README.md). Choose a new output directory. Commands use synthetic data only.

```bash
dataset=data/synthetic
out=results/direct
db=$out/typed.db
measure() {
  local stage=$1 mode=$2 code=$3
  shift 3
  scope /usr/bin/python3 bench/measure.py --input "$dataset/input" --build "$(git rev-parse HEAD)" \
    --threads 2 --memory-mib 3584 --timeout 180 --out "$out/$stage-$code" --stage "$stage" \
    --mode "$mode" --query "$code" --database "$db" --file-cache uncontrolled --result-cache none \
    -- "$PWD/.venv/bin/python" research/duckdb/control.py "$@"
}
measure import load none import "$db" "$dataset/input"
measure first ids 17861-6 query "$db" 17861-6
measure changed ids 14804-9 query "$db" 14804-9
measure repeat ids 17861-6 query "$db" 17861-6
measure changed ids absent-synthetic-control query "$db" absent-synthetic-control
for stage in first-17861-6 changed-14804-9 repeat-17861-6 changed-absent-synthetic-control; do
  case $stage in changed-14804-9) ids=rare;; changed-absent*) ids=absent;; *) ids=original;; esac
  for result in "$out/$stage"/*.out; do
    jq -er 'if type == "array" then . else error("expected IDs") end' "$result" >/dev/null || exit 1
    diff <(jq -r '.[]' "$result" | LC_ALL=C sort) "$dataset/$ids.ids" || exit 1
  done
done
```
