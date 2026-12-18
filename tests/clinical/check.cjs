// Run from the repository root after scripts/test-engine.
process.env.TZ = "UTC";
const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");
const os = require("node:os");
const { execFileSync, spawnSync } = require("node:child_process");
const cql = require("cql-execution");
const fhir = require("cql-exec-fhir");

const temp = fs.mkdtempSync(path.join(os.tmpdir(), "cqlbase-clinical-"));
const file = name => path.join(temp, name);
const {patients, events} = require("./fixture.cjs");

const cli = (...args) => JSON.parse(execFileSync("./cqlbase", args, {encoding:"utf8",stdio:["ignore","pipe","pipe"]}));
function rejects(args, re) {
  const r = spawnSync("./cqlbase", args, {encoding:"utf8"});
  assert.ok(r.status > 0);
  assert.equal(r.stdout, "");
  assert.match(r.stderr, re);
}
function answers(ids, list=patients) {
  return Object.fromEntries(list.map(({id}) => [id, ids.includes(id)]));
}
async function check(elm, people, resources, db, expected) {
  const source = fhir.PatientSource.FHIRv401();
  source.loadBundles(people.map(patient => ({
    resourceType:"Bundle", type:"collection",
    entry:[patient, ...resources.filter(r => r.subject.reference === "Patient/" + patient.id)]
      .map(resource => ({resource}))
  })));
  const helpers = new cql.Repository({FHIRHelpers:require("../../build/FHIRHelpers.json")});
  const lib = new cql.Library(elm, helpers);
  const {patientResults} = await new cql.Executor(lib).exec(source);
  for (const [name, wanted] of Object.entries(expected)) {
    const reference = Object.fromEntries(Object.entries(patientResults).map(([id,row]) => [id,row[name]]));
    assert.deepEqual(reference, wanted, "reference " + name);
    const args = ["query", db, file("Clinical.json"), name];
    const actual = Object.fromEntries(people.map(({id}) => [id, cli(...args,"--patient","Patient/"+id)]));
    assert.deepEqual(actual, reference, name + " individual");
    if (name === "ObservationCount") {
      assert.deepEqual(cli(...args), reference);
      rejects([...args,"--count"], /Boolean/);
    } else {
      const ids = Object.keys(wanted).filter(id => wanted[id]).sort();
      assert.deepEqual(cli(...args).sort(), ids, name + " population");
      assert.equal(cli(...args,"--count"), ids.length);
    }
    console.log(name, JSON.stringify(actual));
  }
}
async function main() {
  const elm = cli("translate", "tests/clinical/Clinical.cql");
  fs.writeFileSync(file("Clinical.json"), JSON.stringify(elm));
  const read = kind => fs.readFileSync("tests/data/"+kind+".ndjson","utf8").trim().split("\n").map(JSON.parse);
  const people = read("Patient");
  cli("import", file("base.db"), "tests/data");
  await check(elm, people, read("Observation"), file("base.db"), {
    ObservationCount:{A:2,B:1,C:0,D:1,E:1}, NoCalcium:answers("BCE",people), NoAbsent:answers("ABCDE",people)
  });
  rejects(["query",file("base.db"),file("Clinical.json"),"Diagnosis"],/Condition coverage/);
  const write = () => fs.writeFileSync(file("data.ndjson"), [...events,...patients].map(r=>JSON.stringify(r)).join("\n"));
  write();
  const totals = cli("import",file("clinical.db"),file("data.ndjson"));
  assert.equal(totals.conditions,8);
  fs.unlinkSync(file("data.ndjson"));
  await check(elm, patients, events, file("clinical.db"), {
    Diagnosis:answers("ABCFGH"), InPeriod:answers("ADEFIJK"),
    MissingTest:answers("BCGH"), HighResult:answers("ADEK"), NoAbsent:answers("ABCDEFGHIJKL")
  });
  for (const date of ["2026-01", "2026-02-30T00:00:00Z", "2026-01-01T00:00:00"]) {
    events[0].effectiveDateTime = date;
    write();
    cli("import",file("invalid.db"),file("data.ndjson"));
    rejects(["query",file("invalid.db"),file("Clinical.json"),"InPeriod"], /dateTime|calendar date/i);
  }
  console.log("Clinical checks passed");
}
main().catch(e => {console.error(e);process.exitCode=1;})
  .finally(()=>fs.rmSync(temp,{recursive:true,force:true}));
