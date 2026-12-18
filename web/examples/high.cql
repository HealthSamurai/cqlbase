library Playground version '1.0.0'
using FHIR version '4.0.1'
include FHIRHelpers version '4.0.1' called FHIRHelpers
codesystem LOINC: 'http://loinc.org'
context Patient

// Patients with a calcium result of at least 10 mg/dL in 2026.
define Result:
  exists ([Observation: Code '17861-6' from LOINC] O
    where (O.effective as FHIR.dateTime).value during Interval[@2026-01-01T00:00:00.000Z, @2026-12-31T23:59:59.999Z]
      and (O.value as FHIR.Quantity).system.value = 'http://unitsofmeasure.org'
      and (O.value as FHIR.Quantity).code.value = 'mg/dL'
      and (O.value as FHIR.Quantity).value.value >= 10.0)
