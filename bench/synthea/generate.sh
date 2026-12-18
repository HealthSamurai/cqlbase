#!/usr/bin/env bash
# Run from the repository root. Never append to an existing Synthea export.
set -euo pipefail
dest=${1:?Usage: bash bench/synthea/generate.sh NEW_DIRECTORY [PATIENTS]}
size=${2:-1000}
[[ $size =~ ^[1-9][0-9]*$ ]] || exit 2
mkdir -- "$dest"
work=$(mktemp -d "$dest/staging.XXXXXXXX")
jar="$work/synthea.jar"
curl -fsSL --retry 2 -o "$jar" https://github.com/synthetichealth/synthea/releases/download/v4.0.0/synthea-with-dependencies.jar
echo "ed43c20ad40ba5c3bc724503a5af032715fe3c491620b766148e7c2361e6ecc1  $jar" | sha256sum -c -
java -Xmx2g -XX:ActiveProcessorCount=2 -Duser.timezone=UTC -Duser.language=en -Duser.country=US \
    -jar "$jar" -s 20261218 -cs 42 -p "$size" -r 20260101 -e 20260101 -o false \
    --generate.thread_pool_size=1 --exporter.years_of_history=10 \
    --exporter.fhir.bulk_data=true --exporter.fhir.included_resources=Patient,Observation \
    --exporter.hospital.fhir.export=false --exporter.practitioner.fhir.export=false \
    --exporter.baseDirectory="$work" Massachusetts > "$dest/generator.log" 2>&1
python3 bench/synthea/snapshot.py "$work/fhir" "$size" "$dest"
rm -r -- "$work"
