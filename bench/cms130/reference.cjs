// Evaluate the translated original library with cql-execution, one patient at a time.
// Never reads the expected reports. See README.md for the options.
const fs = require("node:fs");
const path = require("node:path");
const {parseArgs} = require("node:util");
const cql = require("cql-execution");
const fhir = require("cql-exec-fhir");

const MAIN = "CMS130FHIRColorectalCancerScrn";
// Each included library runs on its own so that every contributing definition is visible.
const LIBRARIES = [MAIN, "AdultOutpatientEncounters", "Hospice", "PalliativeCare", "AdvancedIllnessandFrailty"];
const work = path.join(__dirname, "work");

function valueSetResources(terminology) {
  const read = file => JSON.parse(fs.readFileSync(path.join(work, "source", file), "utf8"));
  if (terminology === "aidbox") return read("aidbox/data/cms130-valuesets.json").entry.map(entry => entry.resource);
  if (terminology !== "cqframework") throw new Error(`Unknown terminology ${terminology}`);
  const directory = "cqframework/input/vocabulary/valueset/external";
  return fs.readdirSync(path.join(work, "source", directory)).map(file => read(`${directory}/${file}`));
}

function codeService(terminology) {
  const valueSets = {};
  for (const resource of valueSetResources(terminology)) {
    valueSets[resource.url] = {[resource.version]: resource.expansion.contains
      .map(({code, system, version}) => ({code, system, version}))};
  }
  return new cql.CodeService(valueSets);
}

function bundles(directory) {
  const byPatient = new Map();
  const others = [];
  for (const file of fs.readdirSync(directory).filter(name => name.endsWith(".ndjson"))) {
    for (const line of fs.readFileSync(path.join(directory, file), "utf8").trim().split("\n")) {
      const resource = JSON.parse(line);
      if (resource.resourceType === "MeasureReport") throw new Error("Expected report found in the clinical input");
      if (resource.resourceType === "Patient") byPatient.set("Patient/" + resource.id, [resource]);
      else others.push(resource);
    }
  }
  for (const resource of others) {
    const owner = (resource.subject ?? resource.beneficiary)?.reference;
    if (byPatient.has(owner)) byPatient.get(owner).push(resource);
    else if (resource.resourceType !== "Practitioner") throw new Error(`${resource.resourceType}/${resource.id} has no patient`);
  }
  return [...byPatient.values()].map(resources => ({
    resourceType: "Bundle", type: "collection", entry: resources.map(resource => ({resource}))
  }));
}

// Keep false, null, an empty list and a missing definition distinct.
function plain(value) {
  if (value === undefined) return {undefined: true};
  if (value === null || typeof value !== "object") return value;
  if (Array.isArray(value)) return value.map(plain);
  // cql-exec-fhir keeps the original JSON of each FHIR object in _json.
  if (value._json?.resourceType) return `${value._json.resourceType}/${value._json.id}`;
  throw new Error(`Unexpected result type ${value.constructor.name}`);
}

async function main() {
  const {input, elm: elmDirectory, terminology, output, offset, "strict-profiles": strictProfiles} = parseArgs({options: {
    input: {type: "string"}, output: {type: "string"},
    elm: {type: "string", default: path.join(work, "elm")},
    terminology: {type: "string", default: "cqframework"},
    offset: {type: "string", default: "+00:00"},
    "strict-profiles": {type: "boolean", default: false}
  }}).values;
  const elm = Object.fromEntries(fs.readdirSync(elmDirectory)
    .map(file => [path.basename(file, ".json"), JSON.parse(fs.readFileSync(path.join(elmDirectory, file), "utf8"))]));
  const repository = new cql.Repository(elm);
  const patients = bundles(input);
  const period = new cql.Interval(
    cql.DateTime.parse("2026-01-01T00:00:00.000+00:00"), cql.DateTime.parse("2027-01-01T00:00:00.000+00:00"), true, false);
  // Values without a time zone take the offset of the execution time.
  const executed = cql.DateTime.parse("2026-12-31T12:00:00.000" + offset);
  const values = {};
  for (const name of LIBRARIES) {
    const library = new cql.Library(elm[name], repository);
    const executor = new cql.Executor(library, codeService(terminology), {"Measurement Period": period});
    const source = fhir.PatientSource.FHIRv401({requireProfileTagging: strictProfiles});
    source.loadBundles(patients);
    const results = await executor.exec(source, executed);
    for (const [id, row] of Object.entries(results.patientResults)) {
      values[id] ??= {};
      for (const definition of elm[name].library.statements.def) {
        if (definition.type === "FunctionDef" || definition.name === "Patient" || definition.name.startsWith("SDE ")) continue;
        values[id][`${name}.${definition.name}`] = plain(row[definition.name]);
      }
    }
  }
  fs.mkdirSync(path.dirname(output), {recursive: true});
  fs.writeFileSync(output, JSON.stringify({evaluator: "cql-execution 3.3.2", terminology, offset, strictProfiles, values}, null, 2) + "\n");
}

main().catch(error => { console.error(error); process.exitCode = 1; });
