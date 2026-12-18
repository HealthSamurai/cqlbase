#!/usr/bin/env bash
# Extract the official Blaze jar, its JRE and jemalloc from the pinned image.
# Needs no Docker. Every layer is addressed and verified by SHA-256.
set -euo pipefail

# samply/blaze:1.14.0, linux/amd64 manifest
# sha256:a63809007496d26664e875e20baa1cc2f438b1370feb66542e732babc92c747a
repo=samply/blaze
jre=142ba19a8f6f32a05831ca10b5489b5cc0e4c20b1ebde54b98c893b0f4980678
jemalloc=d8b98ae44e0306cfaf98708d7029d53e3487ba56b207d93353c22101ba5cec47
app=7de21b9d36ca3e8f85e979d725bf8dc25980abda08cd2d730d30a2a8dfc7c68c
jar_sha256=994a711970836390a3c546e7e46f8bc0dcea4594c207209ff1435da242e1be35

dest=${1:?usage: fetch.sh NEW_DIRECTORY}
mkdir "$dest"
cd "$dest"
token=$(curl -fsS "https://auth.docker.io/token?service=registry.docker.io&scope=repository:$repo:pull" |
  python3 -I -c 'import json, sys; print(json.load(sys.stdin)["token"])')

layer() {
  curl -fsSL --retry 3 -H "Authorization: Bearer $token" \
    "https://registry-1.docker.io/v2/$repo/blobs/sha256:$1" -o "$1.tgz"
  echo "$1  $1.tgz" | sha256sum -c - >&2
  tar -xzf "$1.tgz" --no-same-owner "${@:2}"
  rm "$1.tgz"
}

layer "$jre" opt/java/openjdk
layer "$jemalloc" --wildcards 'usr/lib/x86_64-linux-gnu/libjemalloc.so*'
layer "$app" app/blaze-standalone.jar
echo "$jar_sha256  app/blaze-standalone.jar" | sha256sum -c - >&2
opt/java/openjdk/bin/java -version
