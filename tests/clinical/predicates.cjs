// Run from the repository root after scripts/test-engine.
// CQFramework produces the reference ELM. The JS executor reads one Bundle per patient.
const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");
const os = require("node:os");
const { execFileSync, spawnSync } = require("node:child_process");
const cql = require("cql-execution");
const fhir = require("cql-exec-fhir");

const temp = fs.mkdtempSync(path.join(os.tmpdir(), "cqlbase-predicates-"));
const source = "tests/clinical/Predicates.cql";
const oracle = path.join(temp, "Predicates.json");
const db = path.join(temp, "study.db");
const cli = (...args) => JSON.parse(execFileSync("./build/engine", args, {encoding:"utf8"}));
const read = name => fs.readFileSync("tests/data/" + name + ".ndjson", "utf8").trim().split("\n").map(JSON.parse);

async function main() {
  execFileSync("java", ["-cp", fs.readFileSync("build/classpath","utf8").trim(),
    "org.cqframework.cql.cql2elm.cli.Main", "--input", source, "--output", oracle, "--format", "JSON"]);
  const translated = JSON.parse(fs.readFileSync(oracle));
  const people = read("Patient"), events = read("Observation");
  const input = fhir.PatientSource.FHIRv401();
  input.loadBundles(people.map(p => ({resourceType:"Bundle",type:"collection",
    entry:[p,...events.filter(r => r.subject.reference === "Patient/" + p.id)].map(resource => ({resource}))
  })));
  const helpers = new cql.Repository({FHIRHelpers:require("../../build/FHIRHelpers.json")});
  const {patientResults} = await new cql.Executor(new cql.Library(translated, helpers)).exec(input);
  cli("import",db,"tests/data");
  let checked = 0;
  for (const {name} of translated.library.statements.def) {
    if (name === "Patient") continue;
    const expected = Object.fromEntries(people.map(({id}) => [id,patientResults[id][name]]));
    for (const library of [source,oracle]) {
      const args = ["query",db,library,name];
      assert.deepEqual(cli(...args,"--values"), expected, name + " values");
      for (const {id} of people)
        assert.equal(cli(...args,"--patient","Patient/"+id), expected[id], name + " " + id);
      if (["N","AlwaysNull"].includes(name)) {
        assert.deepEqual(cli(...args), expected);
        assert.equal(spawnSync("./build/engine",[...args,"--count"]).status, 1);
      } else {
        const ids = Object.keys(expected).filter(id => expected[id] === true);
        assert.deepEqual(cli(...args), ids, name + " cohort");
        assert.equal(cli(...args,"--count"), ids.length);
      }
    }
    checked += people.length;
  }
  assert.equal(checked, 100);
  assert.equal(patientResults.C.N, 0);
  assert.equal(patientResults.C.Ca, false);
  assert.equal(patientResults.C.UnknownOrHit, null);
  const missing = spawnSync("./build/engine",["query",db,source,"AlwaysNull","--patient","Patient/Z"],{encoding:"utf8"});
  assert.equal(missing.status,1);
  assert.match(missing.stderr,/Unknown Patient\/Z/);
  console.log(checked + " predicate results matched CQFramework + cql-execution for native CQL and ELM");
}
main().catch(e => { console.error(e); process.exitCode = 1; })
  .finally(() => fs.rmSync(temp,{recursive:true,force:true}));
