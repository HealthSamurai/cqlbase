// End-to-end regression of the ./cqlbase CLI against hand-reviewed answers and
// cql-execution. Needs npm ci, ./scripts/translate and ./scripts/build first.
// All files it creates live in one temporary directory.
const assert = require("node:assert/strict");
const {spawnSync} = require("node:child_process");
const fs = require("node:fs");
const os = require("node:os");
const path = require("node:path");
const zlib = require("node:zlib");
const cql = require("cql-execution");
const fhir = require("cql-exec-fhir");

const root = path.resolve(__dirname, "..");
const repo = (...parts) => path.join(root, ...parts);
const tmp = fs.mkdtempSync(path.join(os.tmpdir(), "cqlbase-offline-"));
const temp = (...parts) => path.join(tmp, ...parts);
const readJson = file => JSON.parse(fs.readFileSync(file, "utf8"));
const patientData = fs.readFileSync(repo("tests/data/Patient.ndjson"));
const observationData = fs.readFileSync(repo("tests/data/Observation.ndjson"));

// Java and Maven resolve to stubs that record the call and fail.
const javaCalls = temp("java-calls");
const withoutJava = {
  ...process.env,
  JAVA_HOME: temp("no-java"),
  PATH: temp("no-java/bin") + path.delimiter + process.env.PATH
};

function run(args, env) {
  const result = spawnSync(repo("cqlbase"), args,
    {cwd: root, env, encoding: "utf8", timeout: 120_000});
  if (result.error) throw result.error;
  return result;
}

function succeed(args, env = withoutJava) {
  const {status, stdout, stderr} = run(args, env);
  assert.equal(status, 0, `cqlbase ${args.join(" ")} failed:\n${stderr}`);
  return stdout;
}

// A diagnostic must name the problem, and no answer may reach stdout.
function fail(args, diagnostic) {
  const label = `cqlbase ${args.join(" ")}`;
  const {status, stdout, stderr} = run(args, withoutJava);
  assert.ok(status > 0, `${label}: expected a nonzero exit, got ${status}`);
  assert.equal(stdout, "", `${label}: a failure must not print an answer`);
  assert.match(stderr, diagnostic, `${label}: unclear diagnostic`);
}

const query = (...args) => JSON.parse(succeed(["query", ...args]));

async function reference(elm, definition) {
  const parse = data => data.toString().trim().split(/\r?\n/).map(line => JSON.parse(line));
  const observations = parse(observationData);
  const source = fhir.PatientSource.FHIRv401();
  source.loadBundles(parse(patientData).map(patient => ({
    resourceType: "Bundle", type: "collection",
    entry: [patient, ...observations.filter(o => o.subject.reference === `Patient/${patient.id}`)]
      .map(resource => ({resource}))
  })));
  const helpers = new cql.Repository({FHIRHelpers: readJson(repo("build/FHIRHelpers.json"))});
  const {patientResults} = await new cql.Executor(new cql.Library(elm, helpers)).exec(source);
  return Object.fromEntries(Object.entries(patientResults)
    .map(([id, row]) => [id, row[definition]]));
}

// Strict comparison keeps a missing row, null and false distinct. The sorted
// list is never turned into a set, so a duplicate ID is a mismatch.
function checkAnswers(db, {library, definition, expected}) {
  const ids = Object.keys(expected).filter(id => expected[id]).sort();
  const label = `${path.basename(db)} ${definition}`;
  assert.deepEqual(query(db, library, definition).sort(), ids, `${label}: patient IDs`);
  assert.equal(query(db, library, definition, "--count"), ids.length, `${label}: count`);
  const answers = Object.fromEntries(Object.keys(expected)
    .map(id => [id, query(db, library, definition, "--patient", `Patient/${id}`)]));
  assert.deepEqual(answers, expected, `${label}: individual answers`);
  console.log(label, answers);
}

async function main() {
  fs.mkdirSync(temp("no-java/bin"), {recursive: true});
  for (const tool of ["java", "mvn"])
    fs.writeFileSync(temp("no-java/bin", tool),
      `#!/bin/sh\necho ${tool} >> '${javaCalls}'\necho "${tool} is disabled" >&2\nexit 97\n`,
      {mode: 0o755});

  // Same library with another code and definition name, translated by the CLI.
  const cohort = repo("examples/Cohort.cql");
  const variantCql = fs.readFileSync(cohort, "utf8")
    .replace("17861-6", "718-7").replace("InInitialPopulation", "OtherPopulation");
  assert.match(variantCql, /define OtherPopulation:[^]*'718-7'/);
  fs.writeFileSync(temp("Variant.cql"), variantCql);
  fs.writeFileSync(temp("Variant.json"),
    succeed(["translate", temp("Variant.cql")]));

  const original = {
    library: repo("build/Cohort.json"), definition: "InInitialPopulation",
    expected: readJson(repo("tests/expected.json"))
  };
  const variant = {
    library: temp("Variant.json"), definition: "OtherPopulation",
    expected: {A: false, B: false, C: false, D: false, E: true} // Reviewed by hand.
  };
  for (const {library, definition, expected} of [original, variant])
    assert.deepEqual(await reference(readJson(library), definition), expected,
      `cql-execution ${definition}`);

  // Import every input shape, then delete the inputs before any query.
  const input = (name, data) => {
    fs.mkdirSync(path.dirname(temp(name)), {recursive: true});
    fs.writeFileSync(temp(name), data);
    return temp(name);
  };
  input("plain/Patient.ndjson", patientData);
  input("plain/Observation.ndjson", observationData);
  input("mixed/Patient.ndjson", patientData);
  input("mixed/Observation.ndjson.gz", zlib.gzipSync(observationData));
  const databases = Object.entries({
    "directory.db": [temp("plain")],
    "mixed-directory.db": [temp("mixed")],
    "mixed-files.db": [temp("mixed/Observation.ndjson.gz"), temp("mixed/Patient.ndjson")]
  }).map(([name, inputs]) => {
    succeed(["import", temp(name), ...inputs]);
    return temp(name);
  });
  // No shell, Java, gzip or sort can resolve through PATH in the native process.
  const native = (...args) => {
    const result = spawnSync(repo("build/engine"), args, {
      cwd: root, env: {...withoutJava, PATH: temp("empty")}, encoding: "utf8", timeout: 120_000
    });
    if (result.error) throw result.error;
    assert.equal(result.status, 0, result.stderr);
    return result.stdout;
  };
  const full = temp("full.db");
  const imported = native("import-full", full, temp("mixed"));
  assert.equal(native("inspect", full), imported);
  native("import-full", temp("plain.db"), temp("plain"));
  assert.deepEqual(fs.readFileSync(full), fs.readFileSync(temp("plain.db")));
  assert.deepEqual(JSON.parse(native("translate", cohort)).library.identifier.id, "Cohort");
  for (const name of ["plain", "mixed"]) fs.rmSync(temp(name), {recursive: true});

  assert.deepEqual(JSON.parse(native("query", full, cohort, original.definition)), ["A", "D"]);
  assert.deepEqual(JSON.parse(native("verify", full)), {verifiedResources: 10});
  assert.equal(native("get", full, "Observation/a1"), observationData.toString().split("\n")[0] + "\n");
  assert.equal(native("export", full), Buffer.concat([observationData, patientData]).toString());
  fail(["get", full, "Observation/absent"], /Unknown resource/);
  for (const cmd of [["get", "Patient/A"], ["export"], ["verify"]])
    fail([cmd[0], databases[0], ...cmd.slice(1)], /import-full/);
  checkAnswers(full, original);
  for (const db of databases)
    for (const library of [original, variant]) checkAnswers(db, library);
  assert.ok(!fs.existsSync(javaCalls), "Saved ELM must run without Java");

  // Both source and saved ELM work with failing java and mvn stubs.
  const study = databases[0];
  const cqlQuery = ["query", study, cohort, original.definition];
  assert.deepEqual(JSON.parse(succeed(cqlQuery)).sort(), ["A", "D"]);
  assert.deepEqual(JSON.parse(succeed(["query",study,temp("Variant.cql"),variant.definition])), ["E"]);
  const explain = (...args) => JSON.parse(succeed(["explain", study, ...args]));
  const plan = explain(original.library, original.definition, "--count");
  assert.equal(plan.version, 1);
  assert.equal(plan.mode, "count");
  assert.equal(plan.strategy, "code-group-scan");
  assert.deepEqual(plan.expression, {read: 0});
  assert.equal(plan.reads[0].postings, 3);
  assert.equal(plan.reads[0].access, "driver");
  assert.equal(explain(cohort, original.definition, "--patient", "Patient/A").strategy, "patient-seek");
  const predicates = repo("tests/clinical/Predicates.cql");
  assert.equal(explain(predicates, "RepeatCalcium", "--count").minimumEvents, 2);
  assert.deepEqual(explain(predicates, "UnknownOrHit", "--values").expression,
    {op: "or", operands: [{literal: null}, {read: 0}]});
  fail(["explain", study, cohort, original.definition, "--patient", "Patient/Nobody"], /Nobody/);
  assert.ok(!fs.existsSync(javaCalls), "Native CQL must not start Java or Maven");

  // Errors must not turn into false or an empty cohort.
  const unsupported = readJson(original.library);
  const statement = unsupported.library.statements.def
    .find(({name}) => name === original.definition);
  statement.expression = {type: "IsFalse", operand: statement.expression};
  fs.writeFileSync(temp("Unsupported.json"), JSON.stringify(unsupported));
  fail(["query", study, original.library, "NoSuchDefinition"], /NoSuchDefinition/);
  fail(["query", study, original.library, original.definition, "--patient", "Patient/Nobody"],
    /Nobody/);
  fail(["query", study, temp("Unsupported.json"), original.definition], /IsFalse/);

  // Both bad inputs decode to a full Observation that would make C match.
  // The gzip stream lacks only its last four bytes, so all its data is readable.
  const leak = JSON.stringify({
    resourceType: "Observation", id: "c1", status: "final",
    subject: {reference: "Patient/C"},
    code: {coding: [{system: "http://loinc.org", code: "17861-6"}]}
  }) + "\n";
  const patients = input("bad/Patient.ndjson", patientData);
  const badInputs = [
    [input("bad/malformed.ndjson", leak + '{"resourceType":\n'), /malformed\.ndjson\D+2\b/],
    [input("bad/truncated.ndjson.gz", zlib.gzipSync(leak).subarray(0, -4)),
      /truncated\.ndjson\.gz/]
  ];
  const snapshot = fs.readFileSync(study);
  for (const [file, diagnostic] of badInputs) {
    fail(["import", study, patients, file], diagnostic);
    assert.ok(snapshot.equals(fs.readFileSync(study)), `${file} changed the snapshot`);
    fail(["import", temp("new.db"), patients, file], diagnostic);
    assert.ok(!fs.existsSync(temp("new.db")), `${file} published a partial snapshot`);
  }
  checkAnswers(study, original);
  console.log("Offline regression passed");
}

main()
  .catch(error => { console.error(error); process.exitCode = 1; })
  .finally(() => fs.rmSync(tmp, {recursive: true, force: true}));
