"""Integration tests of import-fhir and import-parquet through ./cqlbase."""
import base64
import json
import os
import pathlib
import shutil
import subprocess
import sys
import tempfile
import unittest

import pyarrow
import pyarrow.parquet

from support import ANSWERS, DATA, DEFINITION, ROOT, Endpoint, lines, write_elm, write_parquet

SECRET = "synthetic-marker-7f3a"
AUTHORIZATION = f"Bearer {SECRET}"


class SourceTest(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory(prefix="cqlbase-sources-")
        self.addCleanup(directory.cleanup)
        self.tmp = pathlib.Path(directory.name)
        self.dbs = self.tmp / "db"  # Holds only databases, so leftovers are visible.
        self.dbs.mkdir()
        self.db = self.dbs / "study.db"
        self.expected = self.succeed("import", self.db, DATA)
        self.snapshot = self.db.read_bytes()

    def run_cli(self, *arguments, authorization=None, environment=None, root=ROOT):
        env = {**os.environ, "CQLBASE_PYTHON": sys.executable, **(environment or {})}
        env.pop("CQLBASE_FHIR_AUTHORIZATION", None)
        if authorization is not None:
            env["CQLBASE_FHIR_AUTHORIZATION"] = authorization
        result = subprocess.run([root / "cqlbase", *map(str, arguments)], env=env,
                                capture_output=True, text=True, timeout=60)
        for output in (result.stdout, result.stderr):
            self.assertNotIn(SECRET, output)
            self.assertNotIn("Traceback", output)
        return result

    def succeed(self, *arguments, **options):
        result = self.run_cli(*arguments, **options)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.messages = result.stderr
        return json.loads(result.stdout)

    def reject(self, diagnostic, *arguments, **options):
        """Failure must leave the previous database, or no database, and no scratch files."""
        command, *rest = arguments
        for db in (self.db, self.dbs / "new.db"):
            result = self.run_cli(command, db, *rest, **options)
            self.assertNotEqual(result.returncode, 0, diagnostic)
            self.assertEqual(result.stdout, "")
            self.assertRegex(result.stderr, diagnostic)
            self.assertEqual(self.db.read_bytes(), self.snapshot)
            self.assertEqual(os.listdir(self.dbs), ["study.db"])

    def check_equivalent(self, db, counts):
        self.assertEqual(counts, self.expected)
        self.assertEqual(self.succeed("inspect", db), self.expected)
        self.assertEqual(db.read_bytes(), self.snapshot)
        for code, patients in ANSWERS.items():
            elm = write_elm(code, self.tmp / "query.json")
            self.assertEqual(sorted(self.succeed("query", db, elm, DEFINITION)), patients)
            self.assertEqual(self.succeed("query", db, elm, DEFINITION, "--count"),
                             len(patients))


class FhirTest(SourceTest):
    def reject_search(self, diagnostic, hook, **options):
        with Endpoint(hook=hook) as server:
            self.reject(diagnostic, "import-fhir", server.base, "--page-size", 2,
                        authorization=AUTHORIZATION, **options)
            return server.requests

    def test_multiple_pages_match_the_file_import(self):
        db = self.dbs / "fhir.db"
        with Endpoint() as server:
            counts = self.succeed("import-fhir", db, server.base + "/", "--page-size", 2,
                                  authorization=AUTHORIZATION,
                                  environment={"XDG_CACHE_HOME": str(self.tmp / "fresh-cache")})
        self.assertIn("Patient: 5 resources in 3 pages", self.messages)
        self.assertIn("Observation: 5 resources in 3 pages", self.messages)
        self.assertEqual(len(server.requests), 6)
        for _, headers in server.requests:
            self.assertEqual(headers["Authorization"], AUTHORIZATION)
        self.assertNotEqual(self.run_cli("import-fhir", self.dbs / "gone.db", server.base)
                            .returncode, 0, "the endpoint must be down before the queries")
        self.check_equivalent(db, counts)

    def test_optional_bundle_parts_and_extra_types(self):
        def hook(name, page, bundle, _):
            del bundle["total"]
            if name == "Observation" and page == 1:
                bundle["entry"].append({"search": {"mode": "outcome"}, "resource": {
                    "resourceType": "OperationOutcome",
                    "issue": [{"severity": "warning", "code": "informational"}]}})
            if name == "Encounter":
                del bundle["entry"]
            return bundle

        resources = {name: [json.loads(line) for line in lines(name)]
                     for name in ("Patient", "Observation")}
        resources["Condition"] = [{
            "resourceType": "Condition", "id": "c1", "subject": {"reference": "Patient/C"},
            "code": {"coding": [{"system": "http://snomed.info/sct", "code": "73211009"}]}}]
        resources["Encounter"] = []
        with Endpoint(resources, hook) as server:
            counts = self.succeed("import-fhir", self.dbs / "extra.db", server.base, "--types",
                                  "Patient,Observation,Condition,Encounter")
        self.assertIn("completeness is unchecked", self.messages)
        self.assertIn("skipped 1 informational", self.messages)
        self.assertEqual((counts["patients"], counts["observations"]), (5, 5))
        # Engines that do not index Condition count it as skipped.
        self.assertEqual(counts["skippedOtherTypes"] + counts.get("conditions", 0), 1)
        self.assertNotIn("Authorization", server.requests[0][1])

    def test_unsuccessful_responses(self):
        echo = json.dumps({"diagnostics": AUTHORIZATION}).encode()
        for status in (201, 204, 401, 404, 410, 429, 500, 503):
            with self.subTest(status):
                requests = self.reject_search(
                    f"Patient search, page 2: HTTP {status}",
                    lambda name, page, bundle, _:
                        (status, {}, b"" if status == 204 else echo) if page == 2 else bundle)
                self.assertEqual(len(requests), 4, "no retries and no third page")

    def test_malformed_responses(self):
        def change(**fields):
            return lambda bundle: {**bundle, **fields}

        def outcome(severity):
            return change(entry=[{"search": {"mode": "outcome"}, "resource": {
                "resourceType": "OperationOutcome",
                "issue": [{"severity": severity, "diagnostics": SECRET}]}}])

        following = {"relation": "next", "url": "/fhir?cursor=00"}
        patient = {"resourceType": "Patient", "id": "Z"}
        cases = {
            "malformed JSON": lambda _: f'{{"{SECRET}'.encode(),
            "malformed JSON ": lambda bundle: json.dumps(bundle).encode() + b"{}",
            "malformed JSON  ": lambda _: b"\xff",
            "malformed JSON   ": lambda _: b"[" * 100_000,
            "duplicate key": lambda _: f'{{"{SECRET}":1,"{SECRET}":2}}'.encode(),
            "NaN": change(total=float("nan")),
            "not a Bundle": lambda _: b"[]",
            "type is not searchset": change(type="collection"),
            "entry is not an array": change(entry={}),
            "an entry has no resource": change(entry=[{"fullUrl": "urn:x"}]),
            "not a matching Patient": change(entry=[{"resource": {"resourceType": "Group"}}]),
            "not a matching Patient ": change(
                entry=[{"resource": patient, "search": {"mode": "include"}}]),
            "reported an error": outcome("error"),
            "link is not an array": change(link=None),
            "no relation or url": change(link=[{"relation": "next"}]),
            "no relation or url ": change(link=[{"relation": "next", "url": 5}]),
            "more than one next": change(link=[following, following]),
            "total is not": change(total="5"),
            "total is not ": change(total=-1),
            "total is not  ": change(total=5.0),
            "total changed": change(total=6),
            "received 4 resources.*total of 5": change(link=[]),
            "incomplete HTTP": lambda bundle: (200, {"Content-Length": 99_999},
                                               json.dumps(bundle).encode()),
            "compressed": lambda _: (200, {"Content-Encoding": "gzip"}, b"x"),
        }
        for diagnostic, replace in cases.items():
            with self.subTest(diagnostic):
                self.reject_search(diagnostic.rstrip(),
                                   lambda name, page, bundle, _:
                                       replace(bundle) if page == 2 else bundle)

    def test_lost_and_repeated_pages(self):
        def loop(name, page, bundle, request):
            if page == 2:
                bundle["link"] = [{"relation": "next", "url": request.path}]
            return bundle

        def overlap(name, page, bundle, _):
            bundle.pop("total")
            if page == 2:
                bundle["entry"][0]["resource"]["id"] = "A"
            return bundle

        self.reject_search("form a loop", loop)
        with self.subTest("resource repeated on another page"):
            fresh = {"Patient": [{"resourceType": "Patient", "id": x} for x in "ABCDA"],
                     "Observation": []}
            with Endpoint(fresh) as server:
                self.reject("Duplicate Patient/A", "import-fhir", server.base, "--page-size", 2)

    def test_credentials_stay_on_the_origin(self):
        with Endpoint() as other:
            port = other.server.server_port
            links = {
                "absolute": f"{other.origin}/fhir?cursor=00",
                "scheme-relative": f"//127.0.0.1:{port}/fhir",
                "other host name": f"http://localhost:{port}/fhir",
                "user information": f"http://{SECRET}@127.0.0.1:{port}/fhir",
                "backslash": f"http://127.0.0.1:{port}\\@127.0.0.1/fhir",
                "file": "file:///etc/hostname",
                "bad port": "http://127.0.0.1:x/fhir",
            }
            for name, link in links.items():
                with self.subTest(name):
                    def hook(name, page, bundle, _):
                        bundle["link"] = [{"relation": "next", "url": link}]
                        return bundle
                    self.assertEqual(len(self.reject_search("page 1: .*next link", hook)), 2)
            for status in (301, 302, 303, 307, 308):
                for page in (1, 2):
                    with self.subTest(status=status, page=page):
                        self.reject_search(
                            f"page {page}: refusing HTTP {status} redirect",
                            lambda name, number, bundle, _:
                                (status, {"Location": other.origin + f"/{SECRET}"}, b"")
                                if number == page else bundle)
            with self.subTest("redirect on the same origin"):
                self.reject_search("redirect", lambda name, page, bundle, _:
                                   (302, {"Location": "/fhir/Patient?_count=2"}, b""))
            with self.subTest("https link with the same host and port"):
                def upgrade(name, page, bundle, request):
                    url = "https://" + request.headers["Host"] + "/fhir"
                    bundle["link"] = [{"relation": "next", "url": url}]
                    return bundle
                self.reject_search("different origin", upgrade)
            with self.subTest("proxy from the environment"):
                with Endpoint() as server:
                    self.succeed("import-fhir", self.dbs / "proxy.db", server.base,
                                 authorization=AUTHORIZATION,
                                 environment={"http_proxy": other.origin, "no_proxy": ""})
            self.assertEqual(other.requests, [])

    def test_arguments_and_credential_source(self):
        with Endpoint() as server:
            host = server.origin.removeprefix("http://")
            for diagnostic, arguments in {
                "user information": [f"http://user:{SECRET}@{host}/fhir"],
                "query or fragment": [f"{server.base}?token={SECRET}"],
                "http or https": [f"ftp://{SECRET}/"],
                "invalid arguments": [server.base, "--token", SECRET],
                "invalid arguments ": [server.base, "--page-size", "0"],
                "invalid arguments  ": [server.base, "--types", "Patient,../x"],
            }.items():
                with self.subTest(diagnostic):
                    self.reject(diagnostic.rstrip(), "import-fhir", *arguments)
            self.reject("must be one Authorization", "import-fhir", server.base,
                        authorization=f"{AUTHORIZATION}\r\nX-Other: 1")
            self.assertEqual(server.requests, [])
        # .invalid never resolves, so a connection attempt gives another diagnostic.
        self.reject("over plain HTTP", "import-fhir", "http://fhir.invalid/r4",
                    authorization=AUTHORIZATION)
        self.reject("request failed", "import-fhir", server.base, authorization=AUTHORIZATION)

    def test_engine_does_not_inherit_the_credential(self):
        root = self.tmp / "root"
        (root / "build").mkdir(parents=True)
        shutil.copy(ROOT / "cqlbase", root)
        (root / "scripts").symlink_to(ROOT / "scripts")
        engine = root / "build/engine"
        engine.write_text("#!/bin/sh\nenv >&2\ntouch \"$2\"\necho '{}'\n")
        engine.chmod(0o755)
        with Endpoint() as server:
            self.succeed("import-fhir", self.tmp / "stub.db", server.base, root=root,
                         authorization=AUTHORIZATION)
        self.assertIn("PATH=", self.messages)
        self.assertNotIn("CQLBASE_FHIR_AUTHORIZATION", self.messages)


class SpoolTest(unittest.TestCase):
    def test_numbers_and_text_survive_both_readers(self):
        text = ('{"resourceType":"Observation","id":"n","note":"\\u00e9\\n\\"1.50\\" \U0001f9ea",'
                '"values":[1.50,-0.0,1E+2,12345678901234567890.12345678901234567890,0,true,null]}')
        with tempfile.TemporaryDirectory() as tmp:
            tmp = pathlib.Path(tmp)
            pretty = text.replace(',"', ',\r\n  "')
            sample = write_parquet(tmp / "x.parquet", [pretty])
            subprocess.run(["sbcl", "--script", ROOT / "scripts/sources/parquet.lisp",
                            tmp / "parquet", sample], check=True, capture_output=True)
            spooled = (tmp / "parquet/0001-x.parquet.ndjson").read_text("utf-8")
            self.assertEqual(spooled, text.replace(',"', ',    "') + "\n")

            page = ('{"resourceType":"Bundle","type":"searchset","total":1,"entry":[{"resource":'
                    + text + "}]}").encode()
            with Endpoint({"Observation": []}, lambda *_: page) as server:
                subprocess.run(["sbcl", "--script", ROOT / "scripts/sources/fhir.lisp",
                                tmp / "fhir", server.base, "--types", "Observation"],
                               check=True, capture_output=True)
            spooled = (tmp / "fhir/Observation.ndjson").read_text("utf-8")
            self.assertIn("[1.50,-0.0,1E+2,12345678901234567890.12345678901234567890,0,true,null]",
                          spooled)
            self.assertEqual(json.loads(spooled), json.loads(text))


class ParquetTest(SourceTest):
    def write(self, columns, **options):
        path = self.tmp / "bad.parquet"
        pyarrow.parquet.write_table(pyarrow.table(columns), path, **options)
        return path

    def test_multiple_batches_match_the_file_import(self):
        sample = write_parquet(self.tmp / "sample.parquet")
        self.assertEqual(pyarrow.parquet.ParquetFile(sample).num_row_groups, 3)
        db = self.dbs / "parquet.db"
        counts = self.succeed("import-parquet", db, sample, "--batch-rows", 2)
        self.assertIn("10 resources in 5 batches", self.messages)
        sample.unlink()
        self.check_equivalent(db, counts)

    def test_several_files_and_encodings(self):
        patients = self.tmp / "part *[1].parquet"
        pyarrow.parquet.write_table(pyarrow.table({"resource": pyarrow.array(
            lines("Patient")).dictionary_encode()}), patients, compression="zstd")
        observations = self.tmp / "json.parquet"
        pyarrow.parquet.write_table(pyarrow.table({"resource": pyarrow.array(
            lines("Observation"), pyarrow.json_())}), observations)
        db = self.dbs / "parts.db"
        self.check_equivalent(db, self.succeed("import-parquet", db, patients, observations))

    def test_unknown_layouts(self):
        text = lines("Patient")
        for name, columns in {
            "flat view": {"id": ["A"], "gender": ["female"], "birthDate": ["1980-01-01"]},
            "extra column": {"resource": text, "id": list("ABCDE")},
            "other name": {"Resource": text},
            "binary": {"resource": [line.encode() for line in text]},
            "number": {"resource": [1]},
            "list": {"resource": [[line] for line in text]},
            "struct": {"resource": [{"resourceType": "Patient", "id": "A"}]},
        }.items():
            with self.subTest(name):
                self.reject("unsupported Parquet layout .*Expected exactly one",
                            "import-parquet", self.write(columns))

    def test_bad_rows(self):
        good = lines("Patient")
        for diagnostic, value in {
            "row 6: malformed JSON at line 1": '{"resourceType":',
            "row 6: malformed JSON": "\n".join(good[:2]),
            "row 6: malformed JSON ": '{"resourceType":"Patient","id":"F\n"}',
            "row 6: duplicate key": '{"resourceType":"Patient","id":"F","id":"G"}',
            "row 6: the resource is null": None,
            "row 6: expected a JSON object": "[]",
            "row 6: expected a JSON object ": '{"id":"F"}',
            "row 6: expected a JSON object  ": '{"resourceType":5}',
            "bad.parquet.ndjson:6: .*coding": '{"resourceType":"Observation","id":"x",'
                '"subject":{"reference":"Patient/A"},"code":{"text":"none"}}',
            "Duplicate Patient/A": good[0],
        }.items():
            with self.subTest(diagnostic):
                self.reject(diagnostic.rstrip(), "import-parquet",
                            self.write({"resource": good + [value]}), "--batch-rows", 2)

    def test_unreadable_files(self):
        sample = write_parquet(self.tmp / "sample.parquet").read_bytes()
        broken = self.tmp / "broken.parquet"
        for data in (b"", b"not parquet", sample[:-4], sample[:4] + b"\0" * 40 + sample[44:]):
            broken.write_bytes(data)
            self.reject("broken.parquet: cannot read Parquet", "import-parquet", broken)
        self.reject("not a regular file", "import-parquet", self.tmp / "missing.parquet")
        self.reject("not a regular file", "import-parquet", self.tmp)
        self.reject("No patients imported", "import-parquet",
                    write_parquet(self.tmp / "empty.parquet", []))
        # Production adapters must not need a Python interpreter or pyarrow.
        valid = write_parquet(self.tmp / "native.parquet")
        self.succeed("import-parquet", self.dbs / "native.db", valid,
                     environment={"CQLBASE_PYTHON": "/does/not/exist"})


if __name__ == "__main__":
    unittest.main()
