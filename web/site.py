"""Build the standalone benchmark site and its optional FHIR download."""
import gzip
import hashlib
import json
from pathlib import Path
import shutil
import sys
import tempfile

from benchmarks import BENCH, bundle
from comparison import comparison

sys.path.insert(0, str(BENCH / "dashboard"))
from wide import generate

site = Path("../build/site")
site.mkdir(parents=True, exist_ok=True)
for path in ("tokens.css", "mark.svg", "icons.svg", "inter.woff2", "jetbrains-mono.woff2",
             "navigation.css", "licenses.txt"):
    shutil.copyfile(Path("public") / path, site / path)
for path in ("benchmarks.css", "benchmarks.js", "clickhouse.css"):
    shutil.copyfile(path, site / path)
(site / "benchmarks.json").write_text(json.dumps(bundle(), separators=(",", ":")) + "\n")

# Reuse the short-history generator without requiring Java or any patient files.
with tempfile.TemporaryDirectory() as work:
    generate(Path(work), 1000)
    with gzip.GzipFile(site / "sample.ndjson.gz", "wb", mtime=0) as out:
        for kind in ("Patient", "Observation"):
            with (Path(work) / f"{kind}.ndjson").open("rb") as source:
                shutil.copyfileobj(source, out)

version = hashlib.sha256(b"".join(p.read_bytes() for p in sorted(site.iterdir())
                                  if p.suffix in (".css", ".js", ".svg", ".json"))).hexdigest()[:16]
navigation = Path("navigation.html").read_text()
for name, html in [("index.html", Path("benchmarks.html").read_text()), ("clickhouse.html", comparison())]:
    page = html.replace("<!-- navigation -->", navigation.replace(f'href="{name}"', f'href="{name}" aria-current="page"'))
    (site / name).write_text(page.replace("icons.svg#", "icons.svg?v=BUILD#").replace("?v=BUILD", "?v=" + version))
