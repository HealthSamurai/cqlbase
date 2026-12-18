library Predicates version '1.0.0'
using FHIR version '4.0.1'
include FHIRHelpers version '4.0.1' called FHIRHelpers
codesystem LOINC: 'http://loinc.org'
context Patient

define N: Count([Observation])
define Ca: exists [Observation: Code '17861-6' from LOINC]
define Empty: N = 0
define Sparse: N < 2
define Lower: N <= 1
define Many: N > 1
define AtLeastOne: N >= 1
define Nonempty: N != 0
define Either: Empty or Ca
define UnknownOrHit: null or Ca
define UnknownAndHit: null and Ca
define Inverted: not UnknownOrHit
define Missing: UnknownOrHit is null
define Known: UnknownAndHit is not null
define NotMissingZero: N is null
define AlwaysNull: null
define UnknownComparison: N = null
define Opposite: Ca != true
define Mixed: N > 1 or N = 1 and Ca
define Smaller: Count([Observation: Code '17861-6' from LOINC]) < N
define RepeatCalcium: Count([Observation: Code '17861-6' from LOINC]) >= 2
define ZeroCalciumThreshold: Count([Observation: Code '17861-6' from LOINC]) >= 0
