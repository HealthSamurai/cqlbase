"""Exercise the unpacked executable with no source tree or programs in its path."""
from contextlib import contextmanager
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
from urllib.error import HTTPError
from urllib.parse import urlencode
from urllib.request import Request, urlopen

root = Path(__file__).resolve().parents[1]
binary = Path(sys.argv[1]).resolve()
base = "http://127.0.0.1:8080"
env = dict(os.environ, PATH="/nonexistent")
library = root / "examples/Cohort.cql"
form = dict(source=library.read_text(), definition="InInitialPopulation")


def cli(*args):
    return json.loads(subprocess.check_output([binary, *args], env=env, text=True, timeout=30))


@contextmanager
def serve(path):
    with subprocess.Popen([binary, "ui", path], stdout=subprocess.PIPE, text=True, env=env) as server:
        try:
            assert base in server.stdout.readline()
            yield
        finally:
            server.terminate()
            server.wait(timeout=5)


def request(route, data=None, origin=base):
    body = urlencode(data).encode() if data else None
    with urlopen(Request(base + route, body, {"Origin": origin}), timeout=5) as response:
        return response.read().decode()


def check():
    assert cli("import", "test.db", root / "tests/data")["patients"] == 5
    with serve("test.db"):
        assert "Read-only snapshot" in request("/")
        assert "Save live query" not in request("/")
        assert "This snapshot is read-only" in request("/live")
        assert "class='badge'>2<" in request("/query", form)
    store = "test.store"
    counts = cli("create", store, root / "build/site/sample.ndjson.gz")
    assert counts["patients"] == 1000 and counts["observations"] == 9202
    query = ["query", store, library, form["definition"], "--count"]
    assert cli(*query) == 200
    with serve(store):
        assert "Live Queries" in request("/")
        assert "Benchmarks" not in request("/")
        assert ".workspace" in request("/assets/console.css")
        assert "class='badge'>200<" in request("/query", form)
        save = dict(form, name="calcium")
        try:
            request("/views", save, "https://example.org")
        except HTTPError as error:
            assert error.code == 403
        else:
            raise AssertionError("Unexpected cross-origin write")
        assert "No live queries yet" in request("/live")
        assert request("/views", save) == ""
        assert "already exists" in request("/views", save)
        cursor = re.search("data-cursor='([^']+)'", request("/live"))[1]
        assert not json.loads(request("/changes", dict(name="calcium", cursor=cursor)))["batches"]
        record = {"resourceType": "Observation", "id": "new", "status": "final",
                  "subject": {"reference": "Patient/p000001"},
                  "code": {"coding": [{"system": "http://loinc.org", "code": "17861-6"}]}}
        Path("update.ndjson").write_text(json.dumps(record) + "\n")
        assert cli("insert", store, "update.ndjson") == 1
        page = json.loads(request("/changes", dict(name="calcium", cursor=cursor)))
        assert page["batches"] == [{"generation": 1, "matches": 201, "changes": [["p000001", False, True]]}]
        assert "class='badge'>201<" in request("/query", form)
        assert cli(*query) == 201
    with serve(store):
        assert "id='matches'>201<" in request("/live")
        assert "9,203" in request("/")


with tempfile.TemporaryDirectory() as work:
    os.chdir(work)
    check()
print("Snapshots, named live queries, incremental inserts and restart passed.")
