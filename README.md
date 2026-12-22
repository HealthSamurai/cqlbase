# CQLbase

CQLbase is an experimental, embeddable database for FHIR R4. Run Clinical Quality Language (CQL) directly on a local file from the command line or a Common Lisp application.

## Quickstart

From the repository root on Ubuntu 24.04, build the CLI and import five synthetic patients and their observations.

```sh
sudo apt-get install sbcl cl-yason cl-alexandria cl-trivial-gray-streams
./scripts/build
./cqlbase import study.db tests/data
```

Which patients had a calcium test? The [example library](examples/Cohort.cql) looks for LOINC code `17861-6` in each patient's observations.

```cql
define InInitialPopulation:
  exists [Observation: Code '17861-6' from LOINC]
```

Run the same definition for everyone, count the matches, or ask about one patient.

```sh
./cqlbase query study.db examples/Cohort.cql InInitialPopulation
# ["A","D"]
./cqlbase query study.db examples/Cohort.cql InInitialPopulation --count
# 2
./cqlbase query study.db examples/Cohort.cql InInitialPopulation --patient Patient/B
# false
```

![Running the calcium query on five synthetic patients](docs/quickstart.gif)

[User guide](docs/usage.md) | [Playground](web/README.md) | [Benchmarks](bench/dashboard/README.md) | [Tests](docs/testing.md) | [Apache 2.0](LICENSE) | [LOINC notice](LOINC_short_license.txt)
