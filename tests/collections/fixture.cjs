// Synthetic resources with hand-reviewed answers. Input order deliberately differs from ID order.
const LOINC = "http://loinc.org", OTHER = "https://example.org/codes";
const calcium = {system: LOINC, code: "17861-6"};
const patient = id => ({resourceType: "Patient", id});
const observation = (id, owner, status, coding, more = {}) => ({
  resourceType: "Observation", id, ...(status && {status}),
  subject: {reference: "Patient/" + owner}, ...(coding && {code: {coding}}), ...more
});

const main = {
  resources: [
    // A: duplicate content under different IDs, duplicate and missing statuses, IDs that share a prefix.
    observation("a2", "A", "final", [calcium], {valueQuantity: {value: 9.25, unit: "mg/dL"}}),
    observation("a10", "A", "final", [calcium], {valueQuantity: {value: 9.25, unit: "mg/dL"}}),
    observation("a1", "A", "preliminary", [{system: LOINC, code: "718-7"}]),
    observation("a1-2", "A", undefined, [calcium]),
    // The element exists but has no value.
    observation("a3", "A", undefined, [{system: LOINC, code: "718-7"}], {_status: {extension: [{
      url: "http://hl7.org/fhir/StructureDefinition/data-absent-reason", valueCode: "unknown"}]}}),
    observation("a4", "A", "preliminary", [calcium]),
    // B: the right code from another system, and the right pair split across two Codings.
    observation("b2", "B", "final", [{system: OTHER, code: "17861-6"}, {system: LOINC, code: "718-7"}]),
    observation("b1", "B", "amended", [{system: OTHER, code: "17861-6"}]),
    // D: a match in the second Coding, then two matching Codings in one resource.
    observation("d2", "D", "final", [calcium, {...calcium, display: "Calcium"}]),
    observation("d1", "D", "final", [{system: OTHER, code: "X"}, calcium],
      {note: [{text: "line one\nline \"two\" \u2265 2 \u{1F9EA}"}], valueBoolean: false}),
    // E: only a missing status.
    observation("e1", "E", undefined, [{system: LOINC, code: "718-7"}]),
    // Other types share IDs with Observations and must never be returned.
    {resourceType: "Condition", id: "a1", subject: {reference: "Patient/A"}, code: {coding: [calcium]}},
    {resourceType: "Encounter", id: "c1", status: "finished", class: {code: "AMB"},
      subject: {reference: "Patient/C"}},
    ...["E", "C", "A", "D", "B"].map(patient)
  ],
  // Resources are written as IDs here. C has no Observations.
  expected: {
    AllObservations: {A: ["a1", "a1-2", "a10", "a2", "a3", "a4"], B: ["b1", "b2"], C: [], D: ["d1", "d2"], E: ["e1"]},
    FinalObservations: {A: ["a10", "a2"], B: ["b2"], C: [], D: ["d1", "d2"], E: []},
    ObservationIds: {A: ["a1", "a1-2", "a10", "a2", "a3", "a4"], B: ["b1", "b2"], C: [], D: ["d1", "d2"], E: ["e1"]},
    ObservationStatuses: {A: ["preliminary", null, "final", "final", null, "preliminary"],
      B: ["amended", "final"], C: [], D: ["final", "final"], E: [null]},
    DistinctStatuses: {A: ["preliminary", null, "final"], B: ["amended", "final"], C: [], D: ["final"], E: [null]},
    CalciumObservations: {A: ["a1-2", "a10", "a2", "a4"], B: [], C: [], D: ["d1", "d2"], E: []},
    AbsentObservations: {A: [], B: [], C: [], D: [], E: []}
  }
};

// Retain the sparse Observations. Only the complete pair may enter a posting.
const sparse = {
  resources: [
    observation("s3", "S", "final", [{system: LOINC}]),
    observation("s4", "S", "final", [calcium]),
    observation("s1", "S", "final", undefined),
    observation("s2", "S", "final", [{code: "17861-6"}]),
    patient("S")
  ],
  expected: {
    AllObservations: {S: ["s1", "s2", "s3", "s4"]},
    FinalObservations: {S: ["s1", "s2", "s3", "s4"]},
    ObservationIds: {S: ["s1", "s2", "s3", "s4"]},
    ObservationStatuses: {S: ["final", "final", "final", "final"]},
    DistinctStatuses: {S: ["final"]},
    CalciumObservations: {S: ["s4"]},
    AbsentObservations: {S: []}
  }
};

module.exports = {main, sparse};
