const assert = require("node:assert/strict");
const fs = require("node:fs");
const cql = require("cql-execution");
const fhir = require("cql-exec-fhir");
const expected = require("./expected.json");
const helpers = require("../build/FHIRHelpers.json");
const elm = require("../build/Cohort.json");

function resources(type) {
  return fs.readFileSync(__dirname + "/data/" + type + ".ndjson", "utf8")
    .trim().split(/\r?\n/).map(line => JSON.parse(line));
}

async function main() {
  const repository = new cql.Repository({FHIRHelpers: helpers});
  const library = new cql.Library(elm, repository);
  const source = fhir.PatientSource.FHIRv401();
  const observations = resources("Observation");
  const bundles = resources("Patient").map(patient => ({
    resourceType: "Bundle", type: "collection",
    entry: [patient, ...observations.filter(o => o.subject.reference === "Patient/" + patient.id)]
      .map(resource => ({resource}))
  }));
  source.loadBundles(bundles);
  const results = await new cql.Executor(library).exec(source);
  const actual = Object.fromEntries(Object.entries(results.patientResults)
    .map(([id, row]) => [id, row.InInitialPopulation]));
  console.log(actual);
  assert.deepEqual(actual, expected);
}

main().catch(error => { console.error(error); process.exitCode = 1; });
