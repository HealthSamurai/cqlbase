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
    const args = ["query", db, file(elm.library.identifier.id + ".json"), name];
    const actual = Object.fromEntries(people.map(({id}) => [id, cli(...args,"--patient","Patient/"+id)]));
    assert.deepEqual(actual, reference, name + " individual");
    if (Number.isInteger(Object.values(wanted)[0])) {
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
  const counts = cli("translate", "tests/clinical/Counts.cql");
  fs.writeFileSync(file("Counts.json"), JSON.stringify(counts));
  await check(counts, people, read("Observation"), file("base.db"), {
    CalciumCount:{A:2,B:0,C:0,D:1,E:0}, RepeatCalcium:answers("A",people),
    IncludesZero:answers("ABCDE",people)
  });
  rejects(["query",file("base.db"),file("Counts.json"),"CalciumCount","--patient","Patient/Unknown"], /Unknown Patient/);
  const write = () => fs.writeFileSync(file("data.ndjson"), [...events,...patients].map(r=>JSON.stringify(r)).join("\n"));
  write();
  const totals = cli("import",file("clinical.db"),file("data.ndjson"));
  assert.equal(totals.conditions,8);
  fs.unlinkSync(file("data.ndjson"));
  await check(elm, patients, events, file("clinical.db"), {
    Diagnosis:answers("ABCFGH"), InPeriod:answers("ADEFIJK"),
    MissingTest:answers("BCGH"), HighResult:answers("ADEK"), NoAbsent:answers("ABCDEFGHIJKL")
  });
  // A second Observation counts. A second matching Coding within it does not.
  const extra = structuredClone(events[0]);
  extra.id = "repeat";
  extra.code.coding.push({...extra.code.coding[0]});
  const repeated = [extra, ...events];
  fs.writeFileSync(file("counts.ndjson"), [...repeated,...patients].map(r=>JSON.stringify(r)).join("\n"));
  cli("import",file("counts.db"),file("counts.ndjson"));
  await check(counts, patients, repeated, file("counts.db"), {
    CalciumCount:{A:3,B:1,C:0,D:1,E:1,F:2,G:1,H:1,I:1,J:1,K:1,L:1},
    RepeatCalcium:answers("AF"),
    TestsInPeriod:{A:2,B:0,C:0,D:1,E:1,F:1,G:0,H:0,I:1,J:1,K:1,L:0},
    HighInPeriod:{A:2,B:0,C:0,D:1,E:1,F:0,G:0,H:0,I:0,J:0,K:1,L:0},
    RepeatHigh:answers("A")
  });
  for (const date of ["2026-01", "2026-02-30T00:00:00Z", "2026-01-01T00:00:00"]) {
    events[0].effectiveDateTime = date;
    write();
    cli("import",file("invalid.db"),file("data.ndjson"));
    // Only A has the malformed date. A direct D lookup must never evaluate it.
    assert.equal(cli("query",file("invalid.db"),file("Clinical.json"),"InPeriod","--patient","Patient/D"),true);
    rejects(["query",file("invalid.db"),file("Clinical.json"),"InPeriod"], /dateTime|calendar date/i);
  }
  console.log("Clinical checks passed");
}
main().catch(e => {console.error(e);process.exitCode=1;})
  .finally(()=>fs.rmSync(temp,{recursive:true,force:true}));
