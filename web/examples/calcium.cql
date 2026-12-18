library Playground version '1.0.0'
using FHIR version '4.0.1'
include FHIRHelpers version '4.0.1' called FHIRHelpers
codesystem LOINC: 'http://loinc.org'
context Patient

// Patients with at least one calcium test.
define Result:
  exists [Observation: Code '17861-6' from LOINC]
