"""Publish the measured queries and warm medians without a database in the web build."""
from html import escape
import json
from pathlib import Path
import re
import runpy
from statistics import median
from textwrap import dedent

from benchmarks import BENCH


def highlight(source):
    tokens = r"'[^']*'|@[\dT:.Z-]+|\b(?:library|version|using|include|called|codesystem|context|define|exists|from|where|as|during|and|SELECT|DISTINCT|FROM|WHERE|AND)\b"
    parts = re.split(f"({tokens})", source)
    for i, token in enumerate(parts):
        tag = "span" if token.startswith(("'", "@")) else "b"
        parts[i] = f"<{tag}>{escape(token)}</{tag}>" if i % 2 else escape(token)
    return "".join(parts)


def comparison():
    folder = BENCH / "dashboard/weight"
    results = json.loads((folder / "results.json").read_text())
    study = json.loads((folder.parent / "results/1000000.json").read_text())
    expected = study["queries"]["weight_high"]
    if any(results[k] != expected[k] for k in ("patients", "ids_sha256", "observations")):
        raise ValueError("The ClickHouse comparison does not match the million-patient input")
    times = {}
    for key in ("cqlbase", "chdb"):
        trials = results[key]["samples_ns"]
        warm = [ns for trial in trials for ns in trial["ids"][1:]]
        if len(warm) != 4 or min(warm) <= 0 or median(warm) != results[key]["warm_median_ns"]["ids"]:
            raise ValueError(f"{key}: inconsistent warm times")
        times[key] = median(warm) / 1e9
    sql = runpy.run_path(str(folder / "click.py"))
    cql = Path("examples/weight.cql").read_text().strip()
    query = re.sub(r"\s+(FROM|WHERE|AND) ", r"\n\1 ", sql["IDS"]).replace("\nAND ", "\n  AND ")
    return Path("clickhouse.html").read_text().format(
        cql=highlight(cql), sql=highlight(query.strip()), schema=escape(dedent(sql["SCHEMA"]).strip()),
        patients=study["files"]["Patient.ndjson"]["rows"], observations=study["files"]["Observation.ndjson"]["rows"],
        matches=results["patients"], ratio=times["cqlbase"] / times["chdb"], maximum=max(times.values()), **times)
