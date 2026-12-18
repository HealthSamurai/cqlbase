FROM ubuntu:24.04
RUN apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends sbcl cl-yason cl-hunchentoot && rm -rf /var/lib/apt/lists/*
WORKDIR /work
