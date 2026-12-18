# Import from FHIR search and Parquet

Both commands write the source to temporary NDJSON beside the database, then run the same importer as `cqlbase import`. The database is replaced only after the whole source has been read and imported. On failure, the previous database stays unchanged and the temporary files are removed. Allow disk space for the uncompressed resources in addition to the importer's own temporary files.

Both commands run Common Lisp scripts in SBCL. FHIR search uses the system `libcurl.so.4` and the engine's strict JSON reader. The [Parquet decoder](parquet.md) reads one dictionary and one data page at a time. On Ubuntu 24.04 install `libcurl4t64 zlib1g libbrotli1 libzstd1` alongside the engine prerequisites. Python and pyarrow are needed only to create test files and run the independent tests.

```sh
python3 -m venv .venv
.venv/bin/pip install -r scripts/sources/requirements.txt
export CQLBASE_PYTHON=$PWD/.venv/bin/python
```

Counts go to stdout as for `import`. Pages, batches and diagnostics go to stderr.

## FHIR R4 search

```sh
./cqlbase import-fhir study.db https://fhir.example.org/fhir
./cqlbase import-fhir study.db http://localhost:8080/fhir --page-size 500
```

For each type, the command requests `GET [base]/[type]?_count=N&_sort=_id&_total=accurate` and follows the server's `next` links. The default page size is 100. The server may return fewer resources per page. `--types` takes a comma-separated list and defaults to `Patient,Observation`. Other types are not requested, so their absence is not reported.

### Credentials

Set `CQLBASE_FHIR_AUTHORIZATION` to the complete `Authorization` header value. It is never accepted as an argument.

```sh
read -rsp 'Token: ' token && export CQLBASE_FHIR_AUTHORIZATION="Bearer $token"; unset token
./cqlbase import-fhir study.db https://fhir.example.org/fhir
unset CQLBASE_FHIR_AUTHORIZATION
```

- The value is sent only to the scheme, host and port of the base URL. A `next` link to any other origin stops the import before a request is made. If that happens with a trusted server, check the base URL in its configuration.
- Every redirect is refused, including one on the same origin. Pass the final URL.
- Credentials require HTTPS, except for loopback addresses and `localhost`. Proxy environment variables are ignored.
- A base URL with user information, a query or a fragment is rejected. Diagnostics do not quote response bodies, links or arguments.
- Other processes of the same user and root can read the environment of a running command.

### Completeness

The import stops on any status other than 200, an incomplete or invalid response, a Bundle that is not a `searchset`, an unexpected resource, an error outcome, a page loop or a page over 64 MiB. There is no application-level retry. Libcurl can reconnect if a reused connection closes. If the server states a total, it must stay the same on every page and match the number of resources received. The importer rejects repeated IDs. Without a total, a warning says that completeness is unchecked.

**A paginated search is not a consistent snapshot.** Resources can change between pages and between types. The checks above catch some changes, but not all. For example, one deletion and one insertion leave the total unchanged, and an Observation can be updated after its page was read. Import while the server is not being written to, or use an export with snapshot guarantees.

References must be relative, such as `Patient/A`, as in file imports.

## Parquet

```sh
./cqlbase import-parquet study.db export/*.parquet
```

Each file must have exactly one column:

| Column | Parquet type | Content |
| --- | --- | --- |
| `resource` | `BYTE_ARRAY` annotated as `STRING` (or legacy `UTF8`) or `JSON` | One complete FHIR JSON resource per row, not null |

The column may be declared optional. Any other layout is rejected with a list of its columns. This includes flat views, nested columns, unannotated binary and files with additional columns. Select the resource column into a new file first. Rows may be in any order and may mix resource types. Inputs are local files, not directories or URLs.

The reader streams rows individually. `--batch-rows N` groups progress counts into batches of 256 by default. An error names the file and row. Errors from the importer name a temporary file such as `0001-export.parquet.ndjson:6`, where 6 is the row number in the first input.

Create a sample of ten rows in three row groups from the test fixture:

```sh
PYTHONPATH=tests/sources "$CQLBASE_PYTHON" -B -c 'from support import write_parquet; write_parquet("build/sample.parquet")'
./cqlbase import-parquet build/sample.db build/sample.parquet --batch-rows 2
```

## Tests and comparison

After `./scripts/test-engine`, one command runs the integration tests and the comparison. It needs `CQLBASE_PYTHON` with pyarrow and GNU time.

```sh
./tests/sources/run
```

The tests start HTTP servers on 127.0.0.1 and use a synthetic marker as the credential. They check that a failed second page, malformed Bundles, redirects and links to a second origin leave the database unchanged. The second origin must receive no requests, and the marker must not appear in any output.

The comparison imports the same five patients and five Observations from each source. It then deletes the inputs, stops the server and compares patients, counts, answers for both LOINC codes and the snapshot bytes. It exits with an error on any difference. These results use the version 2 snapshot and the five-patient fixture on Ubuntu 24.04 x86-64, restricted to two CPUs of a shared machine. Times are medians of five imports and ten queries.

| Source | Import, median s | Import, peak MiB | Query, median s | Query, peak MiB |
| --- | ---: | ---: | ---: | ---: |
| NDJSON | 0.017 | 30.5 | 0.010 | 19.9 |
| gzip NDJSON | 0.017 | 30.5 | 0.011 | 20.0 |
| FHIR search (local) | 0.399 | 100.4 | 0.010 | 20.0 |
| Parquet | 0.286 | 86.5 | 0.010 | 20.0 |

The [historical live Aidbox check](../../bench/aidbox/README.md) used the earlier Python adapter. The SBCL run above exercised local paginated HTTP.

Peak memory is the resident size of the largest single process, not the sum of concurrent processes. It excludes the test HTTP server. With ten resources, the times mostly reflect process startup and say nothing about throughput.

In a separate check, the Parquet reader peaked at 87 MiB for both 10,000 and 100,000 rows of about 1 KB, each in one row group. FHIR import keeps one page in memory.
