# CQLbase

CQLbase is an experimental, embeddable database for FHIR R4. Run Clinical Quality Language (CQL) on local data from the command line, the built-in browser console or a Common Lisp application.

## Quickstart

Unpack the [Linux x86-64 release](https://github.com/HealthSamurai/cqlbase/releases) and open the extracted `cqlbase` directory. The executable includes the console. Use synthetic data only.

Download the optional [sample](https://healthsamurai.github.io/cqlbase/sample.ndjson.gz) with 1,000 synthetic patients and 9,202 observations, or supply your own FHIR R4 NDJSON files to `create`.

```sh
curl -fLO https://healthsamurai.github.io/cqlbase/sample.ndjson.gz
./cqlbase create study.store sample.ndjson.gz
./cqlbase ui study.store
```

Open [127.0.0.1:8080](http://127.0.0.1:8080/), choose **Examples → Calcium test** and click **Run query**. The sample has 200 patients with a calcium test. Use **Save live query** to track changes as new records arrive.

```cql
define Result:
  exists [Observation: Code '17861-6' from LOINC]
```

To run the [same predicate](examples/Cohort.cql) from another terminal in the same directory, use the CLI directly.

```sh
./cqlbase query study.store examples/Cohort.cql InInitialPopulation --count
# 200
```

[Build from source](web/README.md#build) | [User guide](docs/usage.md) | [Local console](web/README.md) | [Benchmarks](https://healthsamurai.github.io/cqlbase/) | [Tests](docs/testing.md) | [Apache 2.0](LICENSE) | [LOINC notice](LOINC_short_license.txt)
