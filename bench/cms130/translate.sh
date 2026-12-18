#!/usr/bin/env bash
# Translate the unmodified pinned CQL with CQFramework 3.29.0 into work/elm.
# Run ./scripts/translate once first. It resolves build/classpath.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
classpath=$(cat "$here/../../build/classpath")
grep -q '/cql-to-elm-cli-3.29.0.jar' <<<"$classpath" || { echo "Expected CQFramework 3.29.0" >&2; exit 1; }
input=$here/work/source/cqframework/input/cql
output=$here/work/elm
rm -rf "$output"
mkdir -p "$output"
# These are the options recorded in the published Library resource (contained Parameters "options").
java -Xmx1g -cp "$classpath" org.cqframework.cql.cql2elm.cli.Main \
    --input "$input" --output "$output" --format JSON \
    --annotations --locators --result-types \
    --disable-list-demotion --disable-list-promotion \
    --signatures All --validate-units --error-level Info --compatibility-level 1.5 \
    >"$output.log" 2>&1 || { cat "$output.log" >&2; exit 1; }
# The CLI can write a library that contains translation errors, so check each one.
for source in "$input"/*.cql; do
    elm=$output/$(basename "$source" .cql).json
    jq -e '(.library.statements.def | length > 0)
        and ([.library.annotation[]? | select(.type == "CqlToElmError" and .errorSeverity == "error")] | length == 0)' \
        "$elm" >/dev/null || { echo "Translation errors in $elm" >&2; exit 1; }
done
echo "$(find "$output" -name '*.json' | wc -l | tr -d ' ') libraries translated without errors"
