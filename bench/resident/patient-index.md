# Repeated point reads on retained resources

The first point query on a retained snapshot scans and validates the base once, then keeps links from each patient to the rows of the resource types in the query. Later point queries read only the requested patient's rows, all `Medication` resources and any rows that could make the query fail. Population queries still use the full scan.

## Measurement

A synthetic snapshot held 1,000 patients with five Observations each. The query returned one patient's Observation IDs. Each process ran one read, then ten for other patients, on SBCL 2.2.9 pinned to CPU 0. Base `11b84d5` and the patched tree alternated twice and returned identical result hashes.

| Build | First read, ms | Later reads, ms each |
| --- | ---: | ---: |
| Base, run 1 | 60 | 63.7 |
| Base, run 2 | 75 | 101.1 |
| Indexed, run 1 | 69 | 0.1 |
| Indexed, run 2 | 143 | 0.4 |

This is a smoke measurement on a shared VM with a load average near 3. Two runs cannot establish the added cost of the first read or a precise speedup. Memory was not measured.

## Behavior and limits

- The links live in memory. The snapshot format is unchanged, and each newly opened database builds them again.
- Handles derived from one base share the links under a separate lock. Edits stay in each handle's overlay and are merged by resource key on every read, so older handles keep their results.
- Every point read still parses all edited resources of the queried types and all current `Medication` resources.
- A query that needs a type not yet linked runs another full base scan.
- Unresolved patients and invalid links are checked against the current edits on every read. The first error matches a full scan.
- After the scan, checksums are verified again only for the rows a query reads. Damage that appears elsewhere later is found by `verify-database` or a full scan.
