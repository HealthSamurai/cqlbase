"""Run the pinned Aidbox CMS130 SQL on FHIR queries in a disposable PostgreSQL 18 container.

This is a SQL check, not an Aidbox check. The measure, exclusion and wrapper SQL run unchanged. Everything
that Aidbox would do around them is listed in ADAPTATIONS. The expected answers are never read here.
"""
import argparse
import ast
import base64
import hashlib
import json
import re
import secrets
import signal
import subprocess
import sys
import time
import urllib.request
from pathlib import Path

HERE = Path(__file__).resolve().parent
LOCK = HERE / "sources.sha256"
REPOSITORY = "https://github.com/Aidbox/examples"
COMMIT = "24bb4bb16de75d3c4ad9d88c8c360dfa6ace785d"
ROOT = "aidbox-custom-operations/measure-evaluate"
RAW = f"https://raw.githubusercontent.com/Aidbox/examples/{COMMIT}/{ROOT}/"
IMAGE = "postgres:18@sha256:64c8b0d31e4ab6ea665e8426ea406a94bf52de3c05b3a4a8bf713704eefa9328"
CANONICAL = "https://health-samurai.io/fhir/"
PERIOD = {"period_start": "2026-01-01", "period_end": "2026-12-31"}
MAIN = "CMS130FHIRColorectalCancerScrn."
# Types that the CMS130 ViewDefinitions read. The other two exist in the input but no query uses them.
VIEWED = ["Condition", "DeviceRequest", "Encounter", "MedicationRequest", "Observation", "Patient",
          "Procedure", "ServiceRequest"]
UNUSED = ["Coverage", "Practitioner"]

ADAPTATIONS = [
    "ViewDefinition columns are compiled to PostgreSQL by run.py, not by Aidbox. Only the FHIRPath "
    "subset in the pinned files is accepted. All projected columns are text.",
    "Dependencies become leading CTEs, as scripts/build_sqlquery_libraries.py in the pinned source "
    "describes. run.py assembles the final query instead of $sqlquery-run.",
    "knife_date_bound is an Aidbox database function. The replacement accepts only a full dateTime with "
    "a UTC offset, where it equals a timestamptz cast, and raises an error for a partial date.",
    "The raw encounter and medicationrequest tables hold FHIR JSON, not the Aidbox storage format. "
    "Their only use in these queries is Encounter.hospitalization, which has the same shape in both, "
    "and MedicationRequest.medicationReference, which the input must not contain.",
    "far.valueset is a plain table filled from the pinned CMS130 ValueSet bundle. The pinned statement "
    "in app/catalog.py flattens it into sof.concept.",
    "The session time zone is UTC. Age in the pinned SQL depends on it.",
    "The Library returns no denominator. As in the pinned sqlquery_transport.py, it equals the initial population.",
]

SETUP = """
CREATE SCHEMA far;
CREATE SCHEMA sof;
CREATE SCHEMA bench;
CREATE TABLE far.valueset (resource jsonb NOT NULL);
CREATE TABLE medication (id text PRIMARY KEY, resource jsonb NOT NULL);

-- A column without `collection` must hold at most one value.
CREATE FUNCTION bench.single(items jsonb) RETURNS text LANGUAGE plpgsql IMMUTABLE AS $$
BEGIN
    IF jsonb_array_length(items) > 1 THEN RAISE EXCEPTION 'More than one value in %', items; END IF;
    RETURN items ->> 0;
END $$;

CREATE FUNCTION bench.reference_key(reference text, kind text) RETURNS text LANGUAGE sql IMMUTABLE AS $$
    SELECT CASE WHEN reference ~ ('^' || kind || '/[A-Za-z0-9.-]{1,64}$') THEN split_part(reference, '/', 2) END
$$;

CREATE FUNCTION knife_date_bound(value text, bound text) RETURNS timestamptz LANGUAGE plpgsql STRICT STABLE AS $$
BEGIN
    IF bound <> 'min' OR value !~ '^\\d{4}-\\d\\d-\\d\\dT\\d\\d:\\d\\d:\\d\\d(\\.\\d+)?(Z|[+-]\\d\\d:\\d\\d)$' THEN
        RAISE EXCEPTION 'knife_date_bound replacement does not support (%, %)', value, bound;
    END IF;
    RETURN value::timestamptz;
END $$;
"""


def sha256(data):
    return hashlib.sha256(data.encode() if isinstance(data, str) else data).hexdigest()


def fetch(dest):
    """Download the pinned files that are absent or changed. Return {path: sha256}."""
    pinned = {path: checksum for checksum, path in (line.split("  ", 1) for line in LOCK.read_text().splitlines())}
    for path, checksum in pinned.items():
        target = dest / path
        if target.is_file() and sha256(target.read_bytes()) == checksum:
            continue
        with urllib.request.urlopen(RAW + path, timeout=60) as response:
            data = response.read()
        if sha256(data) != checksum:
            raise ValueError(f"{path}: checksum mismatch")
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_bytes(data)
    return pinned


# ViewDefinition to SQL

STEP = re.compile(r"""(?P<name>[A-Za-z]\w*)(?:\((?P<argument>'[^']*'|\w*)\))?(?:\.|$)""")


def steps(path):
    position, result = 0, []
    while position < len(path):
        match = STEP.match(path, position)
        if not match:
            raise ValueError(f"Unsupported path {path!r}")
        result.append((match["name"], match["argument"]))
        position = match.end()
    return result


def query(source, jsonpath):
    return f"jsonb_path_query_array({source}, '{jsonpath}')"


def collection(path, source):
    """Compile a path to a jsonb array. `source` is the jsonb focus."""
    sql, todo = f"jsonb_build_array({source})", steps(path)
    while todo:
        name, argument = todo.pop(0)
        if argument is None:
            following = todo[0] if todo else (None, None)
            if following[0] == "ofType":  # FHIR JSON joins the choice name and its type: onsetDateTime
                todo.pop(0)
                name += following[1][0].upper() + following[1][1:]
            elif following == ("exists", "") and name == "value":  # value[x] of any type
                todo.pop(0)
                if todo:
                    raise ValueError(f"Unsupported path {path!r}")
                found = query(sql, '$[*].keyvalue() ? (@.key like_regex "^value[A-Z]")')
                return f"jsonb_build_array(jsonb_array_length({found}) > 0)"
            sql = query(sql, f'$[*]."{name}"[*]')
        elif (name, argument) == ("first", ""):
            sql = query(sql, "$[0]")
        elif (name, argument) == ("exists", "") and not todo:
            return f"jsonb_build_array(jsonb_array_length({sql}) > 0)"
        elif name == "extension" and argument.startswith("'"):
            sql = query(sql, f'$[*].extension[*] ? (@.url == "{argument[1:-1]}")')
        else:
            raise ValueError(f"Unsupported path {path!r}")
    return sql


def column(path, source):
    if path == "getResourceKey()":
        return f"{source} ->> 'id'"
    reference = re.fullmatch(r"(\w+)\.getReferenceKey\((\w+)\)", path)
    if reference:
        items = collection(f"{reference[1]}.reference", source)
        return f"bench.reference_key(bench.single({items}), '{reference[2]}')"
    return f"bench.single({collection(path, source)})"


def compile_view(view):
    unknown = view.keys() - {"resourceType", "id", "url", "name", "status", "resource", "description", "select"}
    if unknown:
        raise ValueError(f'{view["name"]}: unsupported {sorted(unknown)}')
    columns, joins = [], []
    for number, select in enumerate(view["select"]):
        if select.keys() - {"column", "forEachOrNull"}:
            raise ValueError(f'{view["name"]}: unsupported select {sorted(select)}')
        source = "r.resource"
        if "forEachOrNull" in select:
            source = f"each{number}.item"
            items = collection(select["forEachOrNull"], "r.resource")
            joins.append(f"\nLEFT JOIN LATERAL jsonb_array_elements({items}) AS each{number}(item) ON true")
        for spec in select["column"]:
            if spec.keys() - {"name", "path", "description"}:
                raise ValueError(f'{view["name"]}: unsupported column {spec}')
            columns.append(f'    {column(spec["path"], source)} AS "{spec["name"]}"')
    return "SELECT\n" + ",\n".join(columns) + f'\nFROM {view["resource"].lower()} r' + "".join(joins)


# SQLQuery Library to SQL

def library_sql(library):
    if [content["contentType"] for content in library["content"]] != ["application/sql"]:
        raise ValueError(f'{library["id"]}: expected one SQL attachment')
    return base64.b64decode(library["content"][0]["data"]).decode()


def bind(sql):
    """Replace :period_start and :period_end. Comments can contain colons, so skip them."""
    def replace(match):
        if match[0].startswith(("--", "'", "::")):
            return match[0]
        return f"DATE '{PERIOD[match[1]]}'"
    return re.sub(r"--[^\n]*|'[^']*'|::|:([A-Za-z_]\w*)", replace, sql)


def compose(library, resources):
    """Put each dependency before the Library SQL as a CTE with the declared label."""
    parts = []
    for artifact in library.get("relatedArtifact", []):
        if artifact["type"] != "depends-on" or not re.fullmatch(r"[a-z_]+", artifact["label"]):
            raise ValueError(f'{library["id"]}: unsupported dependency {artifact}')
        target = resources[artifact["resource"]]
        body = (f'SELECT * FROM sof.{target["name"]}' if target["resourceType"] == "ViewDefinition"
                else compose(target, resources))
        parts.append(f'"{artifact["label"]}" AS (\n{body}\n)')
    sql = bind(library_sql(library)).strip().rstrip(";")
    if not parts:
        return sql
    # Measure and exclusion SQL starts with a comma that continues this list.
    return "WITH " + ",\n".join(parts) + "\n" + sql


def flatten_statement(source):
    """Take the terminology statement from app/catalog.py without running that file."""
    for node in ast.parse(source).body:
        if isinstance(node, ast.Assign) and node.targets[0].id == "FLATTEN_CONCEPTS_SQL":
            return ast.literal_eval(node.value)
    raise ValueError("FLATTEN_CONCEPTS_SQL not found")


class Source:
    def __init__(self, root):
        self.root = root
        self.sha256 = fetch(root)
        loaded = [json.loads((root / path).read_text()) for path in self.sha256
                  if path.startswith(("sqlquery/", "sqlview/", "viewdefinitions/"))]
        self.resources = {resource["url"]: resource for resource in loaded}

    def text(self, path):
        return (self.root / path).read_text()

    def library(self, name):
        return compose(self.resources[f"{CANONICAL}Library/{name}"], self.resources)

    def ungated(self):
        """Apply sql/measures/cms130/03-cms130-patient-level.sql as its header instructs.

        It replaces the final SELECT and shows exclusion and numerator before they are limited to the population.
        """
        sql = self.library("cms130-per-patient")
        return sql[:sql.rindex("\nSELECT\n")] + "\n" + self.text(
            "sql/measures/cms130/03-cms130-patient-level.sql").strip().rstrip(";")


class Database:
    """A PostgreSQL container with no network, no published port and no volume."""
    def __init__(self):
        self.name = "cqlbase-cms130-sql-" + secrets.token_hex(6)

    def __enter__(self):
        try:
            subprocess.run(["docker", "run", "--detach", "--name", self.name, "--network", "none",
                            "--memory", "1g", "--tmpfs", "/var/lib/postgresql", "--env",
                            "POSTGRES_HOST_AUTH_METHOD=trust", IMAGE], check=True, stdout=subprocess.DEVNULL)
            # The image runs a temporary server during setup. Only the final one listens on TCP.
            deadline = time.monotonic() + 60
            while subprocess.run(["docker", "exec", self.name, "pg_isready", "-qh", "127.0.0.1"]).returncode:
                if time.monotonic() > deadline:
                    raise TimeoutError("PostgreSQL did not start")
                time.sleep(0.2)
        except BaseException:
            self.__exit__()
            raise
        return self

    def __exit__(self, *_):
        subprocess.run(["docker", "rm", "--force", "--volumes", self.name], check=True, stdout=subprocess.DEVNULL)

    def run(self, sql):
        result = subprocess.run(
            ["docker", "exec", "-i", "-e", "PGTZ=UTC", "-e", "PGOPTIONS=-c client_min_messages=warning", self.name,
             "psql", "-XqAt", "-v", "ON_ERROR_STOP=1", "-U", "postgres"], input=sql, capture_output=True, text=True)
        if result.returncode or result.stderr:
            raise RuntimeError(result.stderr)
        return result.stdout

    def rows(self, sql):
        return json.loads(self.run(f"SELECT coalesce(json_agg(q), '[]') FROM (\n{sql}\n) q;"))


def copy(table, columns, rows):
    """COPY text format. JSON text has no raw tab or newline, so only backslashes need escaping."""
    lines = ("\t".join(value.replace("\\", "\\\\") for value in row) + "\n" for row in rows)
    return f"COPY {table} ({columns}) FROM stdin;\n{''.join(lines)}\\.\n"


def compact(resource):
    return json.dumps(resource, ensure_ascii=False, separators=(",", ":"))


def load_resources(database, source, resources):
    """Replace the resource tables and rebuild every projection that the CMS130 queries read."""
    script = ["BEGIN;", "DROP SCHEMA sof CASCADE;", "CREATE SCHEMA sof;"]
    for kind in VIEWED:
        table = kind.lower()
        script.append(f"DROP TABLE IF EXISTS {table};\n"
                      f"CREATE TABLE {table} (id text PRIMARY KEY, resource jsonb NOT NULL);")
        script.append(copy(table, "id, resource", [(r["id"], compact(r)) for r in resources
                                                   if r["resourceType"] == kind]))
    for resource in source.resources.values():
        if resource["resourceType"] == "ViewDefinition" and resource["name"] != "concept":
            script.append(f'CREATE TABLE sof.{resource["name"]} AS\n{compile_view(resource)};')
    database.run("\n".join(script) + "\nCOMMIT;")


def load_terminology(database, source):
    bundle = json.loads(source.text("data/cms130-valuesets.json"))
    database.run("TRUNCATE far.valueset;\n"
                 + copy("far.valueset", "resource", [(compact(e["resource"]),) for e in bundle["entry"]])
                 + source.text("sql/00-terminology.sql") + flatten_statement(source.text("app/catalog.py")) + ";")


def check_terminology(database, source, sql, gated):
    """Repeat the query with the other concept list in the pinned source and report what changes."""
    output = database.run(
        "BEGIN;\nCREATE TEMP TABLE bundled AS SELECT valueset_url, system, code FROM concepts;\n"
        + source.text("sql/measures/cms130/00-terminology-data.sql") + f"""
        SELECT json_build_object('bundle', (SELECT count(*) FROM bundled), 'sqlFile', (SELECT count(*) FROM concepts),
            'onlyBundle', (SELECT count(*) FROM (TABLE bundled EXCEPT SELECT valueset_url, system, code FROM concepts) a),
            'onlySqlFile', (SELECT count(*) FROM (SELECT valueset_url, system, code FROM concepts EXCEPT TABLE bundled) b));
        SELECT json_agg(q) FROM (\n{sql}\n) q;
        ROLLBACK;""")
    counts, rows = output.split("\n", 1)
    other = by_patient(json.loads(rows), gated.keys(), "terminology check")
    return dict(used="data/cms130-valuesets.json", other="sql/measures/cms130/00-terminology-data.sql",
                concepts=json.loads(counts),
                patientsChangedByOther={p: other[p] for p in sorted(gated) if other[p] != gated[p]})


def read_input(directory):
    resources, files = [], {}
    for path in sorted(directory.glob("*.ndjson")):
        data = path.read_bytes()
        files[path.name] = sha256(data)
        resources += [json.loads(line) for line in data.decode().splitlines()]
    keys = [(r["resourceType"], r["id"]) for r in resources]
    if len(set(keys)) != len(keys):
        raise ValueError(f"{directory}: duplicate resource IDs")
    unexpected = {kind for kind, _ in keys} - set(VIEWED) - set(UNUSED)
    if unexpected:
        raise ValueError(f"{directory}: unexpected {sorted(unexpected)}")
    if any("medicationReference" in r for r in resources):
        raise ValueError(f"{directory}: medicationReference needs the Aidbox storage format")
    return resources, files


def by_patient(rows, patients, name):
    result = {row["patient_id"]: row for row in rows}
    if len(result) != len(rows) or result.keys() != patients:
        raise ValueError(f"{name}: expected one row for each of {len(patients)} patients, got {len(rows)}")
    return result


def evaluate(database, source, directory, output):
    resources, files = read_input(directory)
    patients = {r["id"] for r in resources if r["resourceType"] == "Patient"}
    if len(patients) != 64:
        raise ValueError(f"{directory}: expected the 64 CMS130 cases, got {len(patients)} patients")
    load_resources(database, source, resources)
    load_terminology(database, source)
    sql = {name: source.library("cms130-" + name) for name in ("per-patient", "summary", "evidence")}
    sql["ungated"] = source.ungated()
    output.mkdir(parents=True, exist_ok=True)
    for stale in output.iterdir():  # a failed run must not leave the previous answers
        stale.unlink()
    rows = {}
    for name, text in sql.items():
        (output / f"{name}.sql").write_text(text + "\n")
        rows[name] = database.rows(text)
        (output / f"{name}.json").write_text(json.dumps(rows[name], indent=1) + "\n")

    gated = by_patient(rows["per-patient"], patients, "per-patient")
    ungated = by_patient(rows["ungated"], patients, "ungated")
    totals = dict(total=len(gated), ip=sum(r["in_ip"] for r in gated.values()), den=sum(r["in_ip"] for r in gated.values()),
                  exc=sum(r["in_exc"] for r in gated.values()), num=sum(r["in_num"] for r in gated.values()))
    if rows["summary"] != [totals]:
        raise ValueError(f'summary {rows["summary"]} differs from per-patient totals {totals}')
    # The evidence Library must explain the same membership.
    for row in rows["evidence"]:
        member = gated[row["patient_id"]]
        if [row[k] for k in ("ip", "den", "exc", "num")] != [1, 1, member["in_exc"], member["in_num"]]:
            raise ValueError(f"evidence disagrees with per-patient: {row}")
    if {r["patient_id"] for r in rows["evidence"]} != {p for p, r in gated.items() if r["in_ip"]}:
        raise ValueError("evidence does not cover the initial population")

    def values(read):
        return {p: {MAIN + name: value for name, value in zip(
            ("Initial Population", "Denominator", "Denominator Exclusions", "Numerator"), read(p))}
            for p in sorted(patients)}

    provenance = dict(
        check="SQL only, no Aidbox server", command=[Path(sys.argv[0]).name, *sys.argv[1:]],
        source=dict(repository=REPOSITORY, commit=COMMIT, path=ROOT, sha256=source.sha256),
        image=IMAGE, server=database.run("SELECT version();").strip(), timezone=database.run("SHOW timezone;").strip(),
        period=PERIOD, patientIdMapping="identity", input=dict(name=directory.name, sha256=files),
        composedSqlSha256={name: sha256(text) for name, text in sql.items()},
        terminology=check_terminology(database, source, sql["per-patient"], gated), totals=totals, adaptations=ADAPTATIONS)
    label = f"Aidbox CMS130 SQL on PostgreSQL 18, {directory.name} input"
    for name, title, read in (
            ("results", label, lambda p: (gated[p]["in_ip"], gated[p]["in_ip"], gated[p]["in_exc"], gated[p]["in_num"])),
            ("results-ungated", label + ", before population limits",
             lambda p: tuple(bool(ungated[p][k]) for k in ("ip", "den", "exc", "num")))):
        (output / f"{name}.json").write_text(json.dumps(
            dict(evaluator=title, provenance=provenance, values=values(read)), indent=1) + "\n")
    print(f"{label}: {len(patients)} patients, {totals}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("input", type=Path, nargs="+", help="directory with one NDJSON file per resource type")
    parser.add_argument("--source", type=Path, default=HERE / "work/source")
    parser.add_argument("--output", type=Path, default=HERE / "work/results")
    args = parser.parse_args()
    if len({path.name for path in args.input}) != len(args.input):
        parser.error("input directory names must differ")
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(143))  # so that the container is removed
    source = Source(args.source)
    with Database() as database:
        database.run(SETUP)
        for directory in args.input:
            evaluate(database, source, directory.resolve(), args.output / directory.name)


if __name__ == "__main__":
    main()
