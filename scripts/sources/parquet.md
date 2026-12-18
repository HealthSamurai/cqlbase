# Native Parquet reader

[parquet.lisp](parquet.lisp) reads the [documented layout](README.md#parquet) in SBCL and writes one NDJSON file per input. It needs no Python, pyarrow or Lisp library beyond SBCL's own `sb-posix`.

```sh
sbcl --script scripts/sources/parquet.lisp OUTPUT FILE.parquet... [--batch-rows N]
```

`OUTPUT` must not exist. The command creates it with mode 0700. Inputs must be regular files or links to them. Names are used literally, without patterns or URLs. The exit code is 2 for invalid arguments and 1 for any other failure. To load only the definitions, push `:cqlbase-parquet-library` to `*features*` first.

## Supported files

| Feature | Supported |
| --- | --- |
| Pages | Data page versions 1 and 2, dictionary pages, optional CRC-32 checksums |
| Encodings | Plain, dictionary, delta length, delta byte array |
| Compression | None, Snappy, gzip, Zstandard, Brotli, LZ4 raw |

Snappy and LZ4 are decoded in Lisp. The other codecs use shared libraries from Ubuntu, loaded only when a file needs them: `libz.so.1` (`zlib1g`), `libzstd.so.1` (`libzstd1`, a dependency of `sbcl`) and `libbrotlidec.so.1` (`libbrotli1`). A missing library is named in the error.

Encrypted files, external column files, LZO and the deprecated LZ4 framing are rejected.

## Limits

One dictionary page and one data page are held at a time. A page may have at most 128 MiB before or after decompression, so that all buffers fit in the 1 GiB heap of Ubuntu's SBCL. A footer may describe at most 100,000 row groups. Rows are written one at a time, so `--batch-rows` only affects the reported number of batches.
