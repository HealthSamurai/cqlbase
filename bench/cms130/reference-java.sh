#!/usr/bin/env bash
# Run Reference.java. Usage: bench/cms130/reference-java.sh work/input/cqframework work/results/java.json
# Paths are relative to bench/cms130. The first run resolves the engine from Maven Central.
set -euo pipefail
cd "$(dirname "$0")"
if [ ! -s work/java-classpath ]; then
    mvn -q -B -f pom.xml org.apache.maven.plugins:maven-dependency-plugin:3.8.1:build-classpath \
        -Dmdep.outputFile="$PWD/work/java-classpath"
fi
exec java -Xmx1g ${JAVA_ARGS:-} -cp "$(cat work/java-classpath)" Reference.java "$@"
