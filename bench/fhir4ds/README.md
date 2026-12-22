# Independent FHIR4DS cohort check

Run from the repository root with synthetic data only. Follow the [reference setup](../../docs/testing.md) first (`npm ci --ignore-scripts --no-audit --no-fund`, `./scripts/translate`, `npm test`). The reference test and this check share the CQL and input files. FHIR4DS translates the CQL itself and never reads the reference ELM or expected answers to compute a result.

## Reproduce

On Linux x86_64 with Python 3.12 and venv support, create a fresh environment once:

```sh
python3.12 -m venv .venv && .venv/bin/python -m pip install -r bench/fhir4ds/requirements.txt
```

In each shell, use a private, writable extension cache. Run the tests and both codes:

```sh
export TMPDIR="$PWD/.venv/tmp"
mkdir -p -m 700 "$TMPDIR"
.venv/bin/python -m unittest discover -s bench/fhir4ds -v
.venv/bin/python bench/fhir4ds/verify.py
```

The check saves the alternate library and raw answers (columns and rows before ID normalization) in `results/fhir4ds/`. It runs the public population SQL translator and cross-checks the convenience API `fhir4ds.evaluate_measure` on a separate connection. Both use FHIR4DS, so the independent comparison is with the repository's CQFramework reference. A mismatch exits nonzero and identifies the patient, code and API. Duplicate IDs are errors even if one has a `Patient/` prefix. A missing row, null and false are distinct.

## Observed results

Ubuntu 24.04.5 x86_64, Python 3.12.3, fhir4ds-v2 0.0.30, DuckDB 2.0.1, pandas 3.1.2. Both native extensions loaded. The reference ran on Node.js 24.24.0, JDK 21, Maven 3.8.7 and CQFramework 3.29.0.

Both FHIR4DS paths returned columns `["patient_id","InInitialPopulation"]` and the following raw rows. Both matched the reference patient by patient.

```text
17861-6  [["A",true],["B",false],["C",false],["D",true],["E",false]]
718-7    [["A",false],["B",false],["C",false],["D",false],["E",true]]
```

A has two matches but appears once. B has the wrong system. C has no Observations and still returns false. D matches on the second Coding. E's first Coding has the wrong system for 17861-6. Its second has the LOINC system paired with 718-7.

To repeat the alternate CQFramework check after running the commands above, use a temporary copy. This keeps the original fixtures and generated ELM intact.

```sh
(
  set -eu
  scratch=$(mktemp -d)
  trap 'rm -rf "$scratch"' EXIT
  cp -R scripts examples tests package.json "$scratch/"
  ln -s "$PWD/node_modules" "$scratch/node_modules"
  cp results/fhir4ds/Cohort-718-7.cql "$scratch/examples/Cohort.cql"
  cd "$scratch"
  echo '{"A":false,"B":false,"C":false,"D":false,"E":true}' > tests/expected.json
  ./scripts/translate
  npm test
)
```

## Run one library

```sh
.venv/bin/python bench/fhir4ds/run.py tests/data examples/Cohort.cql > results/fhir4ds/one.json
```

Use a directory containing `Patient.ndjson` and `Observation.ndjson` and a CQL library defining `InInitialPopulation`. The loader reads the unchanged files via `FHIRDataLoader.load_ndjson` into an in-memory DuckDB table `resources(id VARCHAR, resourceType VARCHAR, resource JSON, patient_ref VARCHAR)`. The fixture has five Patient and five Observation rows. The loader maps relative subject references like `Patient/A` to `A` in patient_ref and keeps the original resource JSON. Counts are stored rows. This loader batches a file in Python memory, which matters for larger exports.

The runner writes runtime diagnostics to stderr and JSON to stdout. Durations in seconds cover connection and registration (`connect_s`), loading and row counts (`load_s`), CQL reading, parsing and population SQL translation (`translate_s`), and DuckDB execution plus fetching all answers (`execute_fetch_s`). They exclude interpreter startup, imports, diagnostics and output serialization. The high-level API combines translation, execution and DataFrame conversion, so its cross-check is untimed. Use a separate process for end-to-end measurements. These five patients test correctness only.

## Native extension diagnostics

Inspect `native_loaded` on stderr. DuckDB can report `installed=false` for a loaded bundle. The runner checks `loaded` for both cql and fhirpath and stops before timing a query if either falls back to Python. Native loading does not preclude supplemental Python UDFs.

A shared temporary cache caused a permission error on the test host. The private TMPDIR above fixed it. To reproduce a staging failure without modifying shared state, run the following in Bash. Expect both flags false, a Python fallback diagnostic, no rows and nonzero exit.

```sh
(
  bad=$(mktemp -d) || exit 1
  trap 'rm -rf "$bad"' EXIT
  touch "$bad/fhir4ds-ext-cache"
  TMPDIR="$bad" .venv/bin/python bench/fhir4ds/run.py tests/data examples/Cohort.cql
)
```
