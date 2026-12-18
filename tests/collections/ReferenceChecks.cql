// Evaluated by the references only. It states the code match without a filtered retrieve.
library ReferenceChecks version '1.0.0'
using FHIR version '4.0.1'
include FHIRHelpers version '4.0.1' called FHIRHelpers
context Patient
define CalciumObservations:
  [Observation] O where exists (O.code.coding C
    where C.system.value = 'http://loinc.org' and C.code.value = '17861-6')
