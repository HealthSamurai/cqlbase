# Fresh CLI processes

The [point benchmark](mixed.md) keeps a handle open and measures individual calls in microseconds. The CLI starts a new process and opens the file for every query. These results include that work, native CQL preparation, serialization and reading stdout. Each invocation uses the normal Bash launcher.

The typed CLI introduced generic JSON encoding for scalar outputs. A first-use cost showed up even for a single Boolean. The [build](../../scripts/build) now exercises the existing JSON encoder on representative values before saving the SBCL image. The binary grew by 65,552 bytes in this build. Query dispatch, the encoder, storage layout and dependencies are unchanged.

| Operation | Before ms | After ms |
| --- | ---: | ---: |
| Boolean for one patient | 28.80 | 16.54 |
| Integer for one patient | 24.53 | 16.57 |
| Null for one patient | 28.73 | 16.76 |
| Count 677 matches | 18.83 | 10.49 |
| List 677 IDs | 21.08 | 11.70 |
| Return all 5,000 Boolean values | 32.34 | 24.45 |
| Translate the calcium example | 17.21 | 8.69 |

[Raw timings](fresh.csv) cover 336 processes. Each cell is the median of 24 runs. The [driver](fresh.py) alternates which build runs first per round. It selects 12 distinct patients with a calcium result and 12 without one. It verifies all patient values, lists and counts against [answers from NDJSON](mixed.py) after stopping the timer. Translation checks the library name. Separate engine tests compare the definitions with CQFramework. All processes ran on CPU 3 on the same Linux VM under a 4 GiB limit with swap disabled. The OS cache was uncontrolled. The file may already be cached even when the process is new.

## Reproduce

Use the [5k database and generated cases](mixed.md#reproduce) with absolute paths in `db` and `cases`. Run from `ffcdcfc` with SBCL 2.2.9 and cl-yason installed. The old build uses `9e70d76`, which already includes typed evaluation, live views and the optimized scans. Choose an available CPU on your own host.

```bash
set -e
old=$(mktemp -d)
git archive 9e70d76 | tar xf - -C "$old"
(cd "$old" && ./scripts/build)
./scripts/build
taskset -c 3 python3 -B bench/resident/fresh.py "$db" "$cases/answers.tsv" \
  "$old/cqlbase" ./cqlbase >"$old/fresh.csv"
```
