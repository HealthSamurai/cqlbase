library Playground version '1.0.0'
using FHIR version '4.0.1'
include FHIRHelpers version '4.0.1' called FHIRHelpers
codesystem LOINC: 'http://loinc.org'
codesystem ICD: 'http://hl7.org/fhir/sid/icd-10-cm'
context Patient

// Patients with a diagnosis but no calcium test in 2026.
define Diagnosis:
  exists [Condition: Code 'E11.9' from ICD]

define TestedIn2026:
  exists ([Observation: Code '17861-6' from LOINC] O
    where (O.effective as FHIR.dateTime).value during Interval[@2026-01-01T00:00:00.000Z, @2026-12-31T23:59:59.999Z])

define Result:
  Diagnosis and not TestedIn2026
