// Run from the repository root after npm ci, ./scripts/translate and ./scripts/build:
//   node tests/collections/check.cjs [--reference-only]
// CQLBASE_ENGINE selects another executable. --reference-only does not need the engine.
const assert = require("node:assert/strict");
const fs = require("node:fs");
const os = require("node:os");
const path = require("node:path");
const {execFileSync, spawnSync} = require("node:child_process");
const cql = require("cql-execution");
const fhir = require("cql-exec-fhir");
const fixtures = require("./fixture.cjs");

const root = path.resolve(__dirname, "../..");
process.chdir(root);
const temp = fs.mkdtempSync(path.join(os.tmpdir(), "cqlbase-collections-"));
const file = name => path.join(temp, name);
const readJson = name => JSON.parse(fs.readFileSync(name, "utf8"));
const source = name => path.join(__dirname, name + ".cql");
const libraries = ["Collections", "ReferenceChecks"];
const engine = process.env.CQLBASE_ENGINE ?? "./build/engine";
const referenceOnly = process.argv.includes("--reference-only");
assert.ok(process.argv.slice(2).every(arg => arg === "--reference-only"), "Unknown option");

const key = r => r.resourceType + "/" + r.id;
const byKey = (a, b) => key(a) < key(b) ? -1 : 1; // ASCII IDs, so this is byte order.
const ndjson = resources => resources.map(r => JSON.stringify(r)).join("\n") + "\n";
const resourceResult = name => name.endsWith("Observations");

// Replace the IDs in the reviewed answers with complete resources.
function wanted({resources, expected}) {
  const observations = new Map(resources.filter(r => r.resourceType === "Observation").map(r => [r.id, r]));
  return Object.fromEntries(Object.entries(expected).map(([name, rows]) => [name,
    !resourceResult(name) ? rows : Object.fromEntries(Object.entries(rows)
      .map(([id, list]) => [id, list.map(o => observations.get(o))]))]));
}

function classpath() {
  const output = path.join(root, "build/collections-classpath");
  if (!fs.existsSync(output) || !fs.statSync(output).size)
    execFileSync("mvn", ["-q", "-B", "-f", "bench/cms130/pom.xml",
      "org.apache.maven.plugins:maven-dependency-plugin:3.8.1:build-classpath", "-Dmdep.outputFile=" + output],
      {stdio: "inherit"});
  return fs.readFileSync(output, "utf8").trim();
}

function translate(name) {
  execFileSync("java", ["-cp", fs.readFileSync("build/classpath", "utf8").trim(),
    "org.cqframework.cql.cql2elm.cli.Main", "--input", source(name), "--output", file(name + ".json"),
    "--format", "JSON"], {stdio: ["ignore", "pipe", "inherit"]});
  const elm = readJson(file(name + ".json"));
  assert.ok(elm.library.statements.def.length > 1, name + " translation");
  return elm;
}

function plain(value) {
  assert.notEqual(value, undefined, "A reference must not return undefined");
  if (value === null || typeof value === "string") return value;
  if (Array.isArray(value)) return value.map(plain);
  if (value._json?.resourceType) return value._json;
  throw new Error("Unexpected reference value " + value?.constructor?.name);
}

async function javascript(elm, resources) {
  const helpers = new cql.Repository({FHIRHelpers: readJson("build/FHIRHelpers.json")});
  const values = {};
  for (const name of libraries) {
    const patients = fhir.PatientSource.FHIRv401();
    patients.loadBundles(resources.filter(r => r.resourceType === "Patient").map(p => ({
      resourceType: "Bundle", type: "collection",
      entry: [p, ...resources.filter(r => r.subject?.reference === "Patient/" + p.id)].map(resource => ({resource}))
    })));
    const {patientResults} = await new cql.Executor(new cql.Library(elm[name], helpers)).exec(patients);
    for (const {name: definition} of elm[name].library.statements.def)
      if (definition !== "Patient")
        values[name + "." + definition] = Object.fromEntries(Object.entries(patientResults)
          .map(([id, row]) => [id, plain(row[definition])]));
  }
  return values;
}

function run(...args) {
  const result = spawnSync(engine, args, {encoding: "utf8", timeout: 120_000});
  if (result.error) throw result.error;
  return result;
}
function answer(...args) {
  const {status, stdout, stderr} = run(...args);
  assert.equal(status, 0, `${args.join(" ")} failed:\n${stderr}`);
  return JSON.parse(stdout);
}
function rejects(args, diagnostic) {
  const {status, stdout, stderr} = run(...args);
  assert.ok(status > 0, args.join(" ") + ": expected a nonzero exit");
  assert.equal(stdout, "", args.join(" ") + ": a failure must not print an answer");
  assert.match(stderr, diagnostic);
}

function compareEngine(db, expected) {
  let checked = 0;
  for (const library of [source("Collections"), file("Collections.json")])
    for (const [name, rows] of Object.entries(expected)) {
      const args = ["query", db, library, name], label = path.basename(library) + " " + name;
      assert.deepEqual(answer(...args), rows, label);
      for (const id of Object.keys(rows)) {
        assert.deepEqual(answer(...args, "--patient", "Patient/" + id), rows[id], label + " " + id);
        checked++;
      }
    }
  return checked;
}

async function main() {
  const elm = Object.fromEntries(libraries.map(name => [name, translate(name)]));
  const sorted = Object.fromEntries(Object.entries(fixtures)
    .map(([name, {resources}]) => [name, resources.toSorted(byKey)]));
  for (const [name, resources] of Object.entries(sorted)) fs.writeFileSync(file(name + ".sorted.ndjson"), ndjson(resources));
  execFileSync("java", ["-Xmx1g", "-cp", classpath(), path.join(__dirname, "Reference.java"),
    __dirname, libraries.join(), ...Object.keys(fixtures).flatMap(name =>
      [file(name + ".sorted.ndjson"), file(name + ".java.json")])], {stdio: "inherit"});

  const failures = [];
  for (const [name, fixture] of Object.entries(fixtures)) {
    const answers = wanted(fixture);
    const expected = {...Object.fromEntries(Object.entries(answers).map(([d, rows]) => ["Collections." + d, rows])),
      "ReferenceChecks.CalciumObservations": answers.CalciumObservations};
    for (const [reference, actual] of [["cql-execution", await javascript(elm, sorted[name])],
      ["CQFramework", readJson(file(name + ".java.json"))]]) {
      assert.deepEqual(Object.keys(actual).sort(), Object.keys(expected).sort(), reference + " definitions");
      for (const definition of Object.keys(expected))
        try { assert.deepEqual(actual[definition], expected[definition], `${reference} ${name} ${definition}`); }
        catch (error) { failures.push(error); console.error(error.message, JSON.stringify(actual[definition])); }
    }
  }
  assert.equal(failures.length, 0, "Reference mismatches");
  console.log("cql-execution and CQFramework matched the reviewed answers");
  if (referenceOnly) return;

  // Import in fixture order, which differs from ID order. Query only after deleting the input.
  const load = (command, name) => {
    const input = file(name + ".ndjson"), db = file(`${name}.${command}.db`);
    fs.writeFileSync(input, ndjson(fixtures[name].resources));
    const result = run(command, db, input);
    fs.rmSync(input);
    return {db, ...result};
  };
  const full = load("import-full", "main");
  assert.equal(full.status, 0, full.stderr);
  const answers = wanted(fixtures.main);
  let checked = compareEngine(full.db, answers);
  const compact = load("import", "main");
  assert.equal(compact.status, 0, compact.stderr);
  for (const library of [source("Collections"), file("Collections.json")]) {
    const args = ["query", full.db, library];
    rejects([...args, "ObservationStatuses", "--patient", "Patient/Unknown"], /Unknown Patient/);
    rejects([...args, "ObservationStatuses", "--count"], /Boolean/); // A list is not a cohort.
    // A compact snapshot has no resources, so an empty or null answer would be wrong.
    for (const name of ["AllObservations", "ObservationStatuses"])
      rejects(["query", compact.db, library, name], /\S/);
  }
  const sparse = load("import-full", "sparse");
  assert.equal(sparse.status, 0, sparse.stderr);
  checked += compareEngine(sparse.db, wanted(fixtures.sparse));
  console.log(checked + " patient results matched for CQL source and ELM, plus population maps");
}

main().catch(error => { console.error(error); process.exitCode = 1; })
  .finally(() => fs.rmSync(temp, {recursive: true, force: true}));
