library Playground version '1.0.0'
using FHIR version '4.0.1'
include FHIRHelpers version '4.0.1' called FHIRHelpers
codesystem ICD: 'http://hl7.org/fhir/sid/icd-10-cm'
context Patient

// Patients with a type 2 diabetes diagnosis (E11.9).
define Result:
  exists [Condition: Code 'E11.9' from ICD]
