#!/usr/bin/env bash
# Run in a checkout with 44bebcb and 446cd14, the Linux CLI prerequisites and GNU time.
set -euo pipefail
input=$(realpath "${1:?pass the directory containing Patient.ndjson and Observation.ndjson}")
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
mkdir "$work/sample"
cp "$input/Patient.ndjson" "$work/sample/"
head -n 12000 "$input/Observation.ndjson" >"$work/sample/Observation.ndjson"
for rev in 44bebcb 446cd14; do
    mkdir "$work/$rev"
    git archive "$rev" | tar xf - -C "$work/$rev"
done
for pass in 1 2 3; do
    for rev in 44bebcb 446cd14; do
        (
            cd "$work/$rev"
            if [[ "$pass" == 1 ]]; then
                /usr/bin/time -f "$rev build and import %e s, peak %M KiB" bash -ec \
                    './scripts/build && ./cqlbase import sample.db ../sample'
            else
                /usr/bin/time -f "$rev import %e s, peak %M KiB" ./cqlbase import sample.db ../sample
            fi
        )
    done
    cmp "$work/44bebcb/sample.db" "$work/446cd14/sample.db"
done
