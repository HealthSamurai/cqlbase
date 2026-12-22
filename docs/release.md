Experimental CQLbase CLI for Linux x86-64, built on Ubuntu 24.04. Use synthetic data only. The archive includes the executable, five synthetic patients, their observations and a CQL library.

Download both files into the same directory and run the following commands.

```sh
sha256sum -c cqlbase-linux-x86_64.tar.gz.sha256
tar -xzf cqlbase-linux-x86_64.tar.gz
cd cqlbase
./cqlbase import study.db tests/data
./cqlbase query study.db examples/Cohort.cql InInitialPopulation
# ["A","D"]
```

Use the source distribution for the embedded Common Lisp API, optional FHIR and Parquet adapters, and web playground.
