# CQLbase

Use English for code, documentation and project discussions. Use synthetic data only. Keep the implementation simple and tie each change to a concrete query or workflow.

## Checks

Start with the [quickstart](README.md#quickstart). Follow the [testing guide](docs/testing.md) for engine changes. Keep expected results independent of the implementation. For a benchmark, record the revision, input hashes, commands and measurement boundaries. Check the answers before comparing timings.

## Query results

The CQL expression determines the result type. Preserve its value through evaluation. Listing or counting patients who match a Boolean predicate is a separate CLI operation. For example, `Count([Observation])` returns an integer per patient, including zero. Keep `0`, `false`, `null`, an empty list and a missing patient distinct. Report unsupported expressions explicitly.

Normalize IDs such as `Patient/A` to `A` before comparing results. Check for duplicate IDs before converting the list to a set.
