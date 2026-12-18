library Playground version '1.0.0'
using FHIR version '4.0.1'
include FHIRHelpers version '4.0.1' called FHIRHelpers
context Patient

// Number of Observations for each patient, including zero.
define Result:
  Count([Observation])
