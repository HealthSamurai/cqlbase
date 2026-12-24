Experimental CQLbase for Linux x86-64, built on Ubuntu 24.04. One executable provides the CLI and local browser console. Use synthetic data only.

Download the archive and checksum, then run these commands in the download directory.

```sh
sha256sum -c cqlbase-linux-x86_64.tar.gz.sha256
tar -xzf cqlbase-linux-x86_64.tar.gz
cd cqlbase
```

The sample is a separate, optional download. You can substitute your own synthetic FHIR R4 NDJSON files.

```sh
curl -fLO https://healthsamurai.github.io/cqlbase/sample.ndjson.gz
./cqlbase create study.store sample.ndjson.gz
./cqlbase query study.store examples/Cohort.cql InInitialPopulation --count
# 200
./cqlbase ui study.store
```

Open http://127.0.0.1:8080/ to run CQL and save live queries. You can also use `./cqlbase ui study.db` on an existing read-only snapshot. Stop the console with Ctrl+C.

Use the source distribution for the embedded Common Lisp API and optional FHIR and Parquet adapters.
