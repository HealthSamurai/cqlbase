"""Fixture access, a controlled FHIR search endpoint and the Parquet sample writer."""
import http.server
import json
import pathlib
import threading
import urllib.parse

ROOT = pathlib.Path(__file__).resolve().parents[2]
DATA = ROOT / "tests/data"
DEFINITION = "InInitialPopulation"
# The second set of answers follows from replacing the code in the same query.
ANSWERS = {"17861-6": ["A", "D"], "718-7": ["E"]}


def lines(resource_type):
    return (DATA / f"{resource_type}.ndjson").read_text("utf-8").splitlines()


def write_elm(code, path):
    """Change only the code in the prepared ELM, so no test here needs Java."""
    text = (ROOT / "build/Cohort.json").read_text("utf-8")
    assert "17861-6" in text
    path.write_text(text.replace("17861-6", code), "utf-8")
    return path


def write_parquet(path, resources=None, rows_per_group=4):
    """Write the documented layout. Observations precede Patients by default."""
    import pyarrow
    import pyarrow.parquet
    if resources is None:
        resources = lines("Observation") + lines("Patient")
    table = pyarrow.table({"resource": pyarrow.array(resources, pyarrow.string())})
    pyarrow.parquet.write_table(table, path, row_group_size=rows_per_group)
    return path


class Endpoint:
    """Serve pages with opaque next links. A hook may replace any response.

    The hook gets (type, page number, default Bundle, request handler). It returns
    a Bundle, raw bytes, or (status, headers, bytes).
    """

    def __init__(self, resources=None, hook=None):
        self.resources = resources or {name: [json.loads(line) for line in lines(name)]
                                       for name in ("Patient", "Observation")}
        self.hook = hook or (lambda name, page, bundle, request: bundle)
        self.requests = []
        endpoint = self

        class Handler(http.server.BaseHTTPRequestHandler):
            def do_GET(self):
                endpoint.requests.append((self.path, dict(self.headers)))
                answer = endpoint.answer(self)
                if isinstance(answer, dict):
                    answer = json.dumps(answer).encode()
                status, headers, body = answer if isinstance(answer, tuple) \
                    else (200, {}, answer)
                self.send_response(status)
                for name, value in {"Content-Type": "application/fhir+json",
                                    "Content-Length": len(body), **headers}.items():
                    self.send_header(name, str(value))
                self.end_headers()
                self.wfile.write(body)

            def log_message(self, *_):
                pass

        self.server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.origin = f"http://127.0.0.1:{self.server.server_port}"
        self.base = self.origin + "/fhir"
        threading.Thread(target=self.server.serve_forever, kwargs={"poll_interval": 0.01},
                         daemon=True).start()

    def answer(self, request):
        path, _, query = request.path.partition("?")
        fields = dict(urllib.parse.parse_qsl(query))
        if "cursor" in fields:  # A client cannot construct this link from the search.
            name, size, page = bytes.fromhex(fields["cursor"]).decode().split()
        elif path.rpartition("/")[2] in self.resources:
            name, size, page = path.rpartition("/")[2], fields["_count"], 1
        else:
            return 404, {}, b"{}"
        size, page = int(size), int(page)
        found = self.resources[name]
        bundle = {"resourceType": "Bundle", "type": "searchset", "total": len(found),
                  "link": [{"relation": "self", "url": self.origin + request.path}],
                  "entry": [{"resource": resource, "search": {"mode": "match"}}
                            for resource in found[(page - 1) * size:page * size]]}
        if page * size < len(found):
            cursor = f"{name} {size} {page + 1}".encode().hex()
            # Alternate absolute and relative links. Both are valid.
            prefix = self.origin if page % 2 else ""
            bundle["link"].append({"relation": "next", "url": f"{prefix}/fhir?cursor={cursor}"})
        return self.hook(name, page, bundle, request)

    def close(self):
        self.server.shutdown()
        self.server.server_close()

    def __enter__(self):
        return self

    def __exit__(self, *_):
        self.close()
