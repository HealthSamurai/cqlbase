"""Spool a Parquet column of FHIR JSON resources as NDJSON, one file per input."""
import os
import re
import sys

from common import Arguments, SourceError, parse_json, positive, run

LAYOUT = ("Expected exactly one top-level string column named resource "
          "with one FHIR JSON resource per row")


def check_schema(schema):
    """Accept only the documented layout. Flat views have no defined mapping to FHIR."""
    columns = [schema.column(index) for index in range(len(schema))]
    if len(columns) == 1:
        column = columns[0]
        if column.path == "resource" and column.physical_type == "BYTE_ARRAY" \
                and column.logical_type.type in ("STRING", "JSON") \
                and column.max_repetition_level == 0:
            return
    names = ", ".join(f"{column.path!a} {column.physical_type}/{column.logical_type.type}"
                      for column in columns[:8]) + (", ..." if len(columns) > 8 else "")
    raise SourceError(f"unsupported Parquet layout ({names or 'no columns'}). {LAYOUT}")


def spool(path, output, batch_rows, pyarrow):
    if not os.path.isfile(path):
        raise SourceError("not a regular file")
    rows = batches = 0
    try:
        # A buffered, single-threaded reader decodes pages on demand, not whole row groups.
        with pyarrow.parquet.ParquetFile(path, buffer_size=1024 * 1024, pre_buffer=False,
                                         page_checksum_verification=True) as source:
            check_schema(source.schema)
            for batch in source.iter_batches(batch_rows, columns=["resource"],
                                             use_threads=False):
                batches += 1
                for value in batch.column(0):
                    rows += 1
                    try:
                        text = value.as_py()
                        if text is None:
                            raise SourceError("the resource is null")
                        resource = parse_json(text)
                        if not isinstance(resource, dict) \
                                or not isinstance(resource.get("resourceType"), str):
                            raise SourceError("expected a JSON object with a resourceType")
                    except UnicodeDecodeError:
                        raise SourceError(f"row {rows}: the resource is not UTF-8") from None
                    except SourceError as cause:
                        raise SourceError(f"row {rows}: {cause}") from None
                    # Valid JSON has raw line breaks only between tokens.
                    output.write(text.replace("\r", " ").replace("\n", " ") + "\n")
            if rows != source.metadata.num_rows:
                raise SourceError("the row count differs from the file metadata")
    except (pyarrow.ArrowException, OSError) as cause:
        detail = str(cause).splitlines()[0] if str(cause) else type(cause).__name__
        raise SourceError(f"cannot read Parquet after row {rows} ({detail})") from None
    print(f"{path}: {rows} resources in {batches} batches", file=sys.stderr)


def main():
    parser = Arguments(prog="cqlbase import-parquet DB", description=__doc__)
    parser.add_argument("output", help="directory for the spooled NDJSON")
    parser.add_argument("inputs", metavar="FILE.parquet", nargs="+")
    parser.add_argument("--batch-rows", type=positive, default=256)
    arguments = parser.parse_args()
    try:
        import pyarrow
        import pyarrow.parquet
    except ImportError:
        raise SourceError("Parquet import needs pyarrow. Install scripts/sources/"
                          "requirements.txt and set CQLBASE_PYTHON to that Python") from None
    os.mkdir(arguments.output, 0o700)
    for number, path in enumerate(arguments.inputs, 1):
        # The importer reports this name with a line number equal to the Parquet row.
        name = re.sub("[^A-Za-z0-9._-]", "_", os.path.basename(path))[:100]
        spooled = os.path.join(arguments.output, f"{number:04}-{name}.ndjson")
        try:
            with open(spooled, "x", encoding="utf-8") as output:
                spool(path, output, arguments.batch_rows, pyarrow)
        except SourceError as cause:
            raise SourceError(f"{path}: {cause}") from None


run(main)
