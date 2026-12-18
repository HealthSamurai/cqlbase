#!/usr/bin/env bash
# Reproduce every result in README.md. Needs the repository reference setup (npm ci, ./scripts/translate).
set -euo pipefail
cd "$(dirname "$0")"
results=work/results
python3 -m unittest test_cms130
python3 fetch.py
python3 prepare.py
python3 variants.py
./translate.sh
python3 inventory.py
rm -rf "$results"
mkdir -p "$results"

# The evaluators do not read work/expected. The Java engine compiles the CQL itself.
js() { node reference.cjs --output "$results/$1.json" "${@:2}"; }
(
    js js --input work/input/cqframework
    js js-variants --input work/input/variants
    js js-aidbox --input work/input/aidbox --terminology aidbox
    js js-published-elm --input work/input/cqframework --elm work/elm-published
    js js-strict-profiles --input work/input/cqframework --strict-profiles
    js js-offset --input work/input/cqframework --offset=-08:00
) &
js_runs=$!
./reference-java.sh work/input/cqframework "$results/java.json" work/input/variants "$results/java-variants.json" &
java_runs=$!
failed=0
wait "$js_runs" || failed=1
wait "$java_runs" || failed=1
[ "$failed" = 0 ] || { echo "An evaluator failed" >&2; exit 1; }

for name in js java js-aidbox js-published-elm js-strict-profiles js-offset; do
    echo "== $name"
    python3 compare.py "$results/$name.json" --csv "$results/$name.csv"
done
for name in js-variants java-variants; do
    echo "== $name"
    python3 compare.py "$results/$name.json" --expected work/expected/variants.json --csv "$results/$name.csv"
done

# Beyond the four groups, both evaluators must agree on every intermediate definition.
for pair in "js java" "js-variants java-variants"; do
    set -- $pair
    cmp <(jq -S .values "$results/$1.json") <(jq -S .values "$results/$2.json")
    echo "$1 and $2 agree on $(jq '[.values[] | length] | add' "$results/$1.json") definition values"
done
