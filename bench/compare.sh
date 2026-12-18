#!/usr/bin/env bash
# Run in the delegated service described in bench/README.md, from a built checkout.
set -euo pipefail
dataset=${1:?Usage: bash bench/compare.sh SNAPSHOT_DIR NEW_RESULTS_DIR}
out=${2:?Specify a new output directory}
if (( $# > 3 )) || [[ $# == 3 && $3 != --reuse-import ]]; then
    echo "Expected SNAPSHOT_DIR NEW_RESULTS_DIR [--reuse-import]" >&2
    exit 2
fi
input=$dataset/input
mkdir -- "$out"
export TMPDIR="$(realpath "$out")/tmp"
mkdir -m 700 "$TMPDIR"
build=${BUILD:-$(git rev-parse HEAD)}
py=$PWD/.venv/bin/python
original=examples/Cohort.cql
rare=$(jq -er '.queries.rare.code | select(test("^[0-9]+-[0-9]$"))' "$dataset/manifest.json")
sed "s/17861-6/$rare/" "$original" > "$out/rare.cql"

measure() {
    local stage=$1 mode=$2 code=$3
    shift 3
    /usr/bin/python3 bench/measure.py --input "$input" --build "$build" --threads "$threads" \
        --memory-mib 3584 --timeout "${TIMEOUT_SECONDS:-180}" --mode "$mode" --stage "$stage" --query "$code" \
        --out "$dir/$stage-$code" --database "$db" --file-cache uncontrolled --result-cache none -- "$@"
}

for engine in fhir4ds cqlbase; do
    dir=$out/$engine
    db=$dir/study.db
    if [[ $engine == fhir4ds ]]; then
        threads=2
        cli=("$py" bench/fhir4ds/persistent.py)
        format=sql
        prepared=query-sql
        definition=()
    else
        threads=1
        cli=(./cqlbase)
        format=elm
        prepared=query
        definition=(InInitialPopulation)
    fi
    measure import load none "${cli[@]}" import "$db" "$input"
    measure first ids 17861-6 "${cli[@]}" query "$db" "$original" "${definition[@]}"
    measure changed ids "$rare" "${cli[@]}" query "$db" "$out/rare.cql" "${definition[@]}"
    # Validate both first answers against the independent lists before repeating.
    for pair in first-17861-6:original "changed-$rare:rare"; do
        jq -r 'if type == "array" then sort | .[] else error("expected IDs") end' \
            "$dir/${pair%:*}/run-1.out" | diff -u "$dataset/${pair#*:}.ids" -
    done
    measure repeat ids 17861-6 "${cli[@]}" query "$db" "$original" "${definition[@]}"
    if [[ $engine == fhir4ds ]]; then
        measure translate sql 17861-6 "${cli[@]}" translate "$db" "$original"
    else
        measure translate elm 17861-6 ./cqlbase translate "$original"
    fi
    artifact=$dir/cohort.$format
    if [[ $format == elm ]]; then artifact=$dir/cohort.json; fi
    cp "$dir/translate-17861-6/run-1.out" "$artifact"
    measure repeat ids "$format-17861-6" "${cli[@]}" "$prepared" "$db" "$artifact" "${definition[@]}"
    if [[ ${3:-} == --reuse-import ]]; then continue; fi
    db=$dir/whole.db
    if [[ $engine == fhir4ds ]]; then
        measure total ids 17861-6 bash -ec '
          "$1" bench/fhir4ds/persistent.py import "$2" "$3" >&2
          "$1" bench/fhir4ds/persistent.py query "$2" examples/Cohort.cql' _ "$py" "$db" "$input"
    else
        measure total ids 17861-6 bash -ec '
          ./cqlbase import "$1" "$2" >&2
          ./cqlbase query "$1" examples/Cohort.cql InInitialPopulation' _ "$db" "$input"
    fi
done
/usr/bin/python3 bench/verify_samples.py "$dataset/manifest.json" "$out/fhir4ds" "$out/cqlbase" "${@:3}" > "$out/samples.csv"
