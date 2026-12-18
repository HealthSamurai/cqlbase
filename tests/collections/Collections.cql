library Collections version '1.0.0'
using FHIR version '4.0.1'
include FHIRHelpers version '4.0.1' called FHIRHelpers
codesystem LOINC: 'http://loinc.org'
code Calcium: '17861-6' from LOINC
code Absent: '99999-9' from LOINC
context Patient
define AllObservations: [Observation]
define FinalObservations: [Observation] O where O.status.value = 'final'
define ObservationIds: [Observation] O return all O.id.value
define ObservationStatuses: [Observation] O return all O.status.value
define DistinctStatuses: [Observation] O return distinct O.status.value
define CalciumObservations: [Observation: Calcium]
define AbsentObservations: [Observation: Absent]
