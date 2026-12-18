const obsCode = "17861-6", loinc = "http://loinc.org", icd = "http://hl7.org/fhir/sid/icd-10-cm";
const coding = (system, code) => ({system, code});
const patients = [..."ABCDEFGHIJKL"].map(id => ({resourceType:"Patient", id}));
const events = [];
function event(type, patient, codes) {
  const resource = {resourceType:type, id:"r" + events.length,
    subject:{reference:"Patient/" + patient}, code:{coding:codes}};
  events.push(resource);
  return resource;
}
function obs(patient, date, value, unit="mg/dL", code=obsCode) {
  const resource = event("Observation", patient, [coding(loinc, code)]);
  resource.status = "final";
  if (date) resource.effectiveDateTime = date;
  if (value !== undefined) resource.valueQuantity = {
    value, system:"http://unitsofmeasure.org", code:unit, unit
  };
}
const start = "2026-01-01T00:00:00.000Z";
const before = "2025-12-31T23:59:59.999Z";
const after = "2027-01-01T00:00:00.000Z";
obs("A", start, 10);
obs("A", after, 12);
obs("B", before, 14);
obs("B", start, 12, "mg/dL", "718-7");
// C has a diagnosis and no observations.
obs("D", "2026-12-31T23:59:59.999Z", 11.1);
obs("E", "2026-01-01T01:00:00.000+01:00", 10.1);
obs("F", "2026-01-01T00:00:00.001Z", 9.99);
obs("F", before, 20);
obs("G", null, 11);
obs("H", after, 11);
obs("I", "2026-12-31T23:59:59.998Z", 11, "mmol/L");
obs("J", start);
obs("K", "2025-12-31T22:00:00.000-02:00", 10);
obs("L", "2026-01-01T01:59:59.999+02:00", 10);
for (const id of "AABCGH") event("Condition", id, [coding(icd, "E11.9")]);
event("Condition", "F", [coding("urn:other", "x"), coding(icd, "E11.9")]);
event("Condition", "L", [coding("urn:other", "E11.9"), coding(icd, "x")]);

module.exports = {patients, events};
if (require.main === module) {
  for (const resource of [...events, ...patients]) console.log(JSON.stringify(resource));
}
