library Clinical version '1.0.0'
using FHIR version '4.0.1'
include FHIRHelpers version '4.0.1' called FHIRHelpers
codesystem LOINC: 'http://loinc.org'
codesystem ICD: 'http://hl7.org/fhir/sid/icd-10-cm'
context Patient

define ObservationCount: Count([Observation])

define NoCalcium:
  not exists [Observation: Code '17861-6' from LOINC]
define NoAbsent:
  not exists [Observation: Code 'absent-synthetic-control' from LOINC]
define Frequent:
  exists [Observation: Code '29463-7' from LOINC]
define Diagnosis:
  exists [Condition: Code 'E11.9' from ICD]
define InPeriod:
  exists ([Observation: Code '17861-6' from LOINC] O
    where (O.effective as FHIR.dateTime).value during Interval[@2026-01-01T00:00:00.000Z, @2026-12-31T23:59:59.999Z])
define MissingTest:
  Diagnosis and not InPeriod
define HighResult:
  exists ([Observation: Code '17861-6' from LOINC] O
    where (O.effective as FHIR.dateTime).value during Interval[@2026-01-01T00:00:00.000Z, @2026-12-31T23:59:59.999Z]
      and (O.value as FHIR.Quantity).system.value = 'http://unitsofmeasure.org'
      and (O.value as FHIR.Quantity).code.value = 'mg/dL'
      and (O.value as FHIR.Quantity).value.value >= 10.0)
