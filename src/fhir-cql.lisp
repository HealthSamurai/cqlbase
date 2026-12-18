(in-package #:cqlbase)

;;; Translate extended FHIR 4.0.1 CQL to ELM.
;;;
;;; COMPILE-CQL covers the expressions that have specialized plans. This
;;; compiler also returns resources, scalars and lists, follows property paths
;;; and refers to named codes, value sets and included libraries. It emits the
;;; ELM shapes of CQFramework 3.29.0 and adds source locators. Included libraries
;;; are not read, so their expressions have an unknown type here. The binder has
;;; to check that each qualified name exists and has the expected kind.
;;; Load this file after cql.lisp. It shares the lexer, parser state and limits.

;;; FHIR model, derived from the fhir-modelinfo-4.0.1.xml of CQFramework 3.29.0

(defparameter +fhir-cql-retrievable+
  "Account:type ActivityDefinition:topic AdverseEvent:event AllergyIntolerance:code
Appointment:serviceType AppointmentResponse AuditEvent Basic:code Binary
BiologicallyDerivedProduct BodyStructure:location Bundle CapabilityStatement CarePlan:category
CareTeam:category CatalogEntry ChargeItem:code ChargeItemDefinition:code Claim:type
ClaimResponse ClinicalImpression:code CodeSystem Communication:reasonCode
CommunicationRequest:category CompartmentDefinition Composition:type ConceptMap Condition:code
Consent:category Contract Coverage:type CoverageEligibilityRequest CoverageEligibilityResponse
DetectedIssue:code Device:type DeviceDefinition DeviceMetric:type DeviceRequest:code
DeviceUseStatement:device.code DiagnosticReport:code DocumentManifest DocumentReference
EffectEvidenceSynthesis Encounter:type Endpoint EnrollmentRequest EnrollmentResponse
EpisodeOfCare:type EventDefinition Evidence EvidenceVariable ExampleScenario
ExplanationOfBenefit:type FamilyMemberHistory Flag:code Goal:category GraphDefinition Group:code
GuidanceResponse:module HealthcareService:type ImagingStudy Immunization:vaccineCode
ImmunizationEvaluation ImmunizationRecommendation ImplementationGuide InsurancePlan Invoice
Library:topic Linkage List:code Location:type Measure:topic MeasureReport:type Media
Medication:code MedicationAdministration:medication MedicationDispense:medication
MedicationKnowledge:code MedicationRequest:medication MedicationStatement:medication
MedicinalProduct MedicinalProductAuthorization MedicinalProductContraindication
MedicinalProductIndication MedicinalProductIngredient MedicinalProductInteraction
MedicinalProductManufactured MedicinalProductPackaged MedicinalProductPharmaceutical
MedicinalProductUndesirableEffect MessageDefinition:event MessageHeader MolecularSequence
NamingSystem NutritionOrder Observation:code ObservationDefinition:code OperationDefinition:code
OperationOutcome:issue.code Organization OrganizationAffiliation Parameters Patient
PaymentNotice PaymentReconciliation Person PlanDefinition Practitioner PractitionerRole:code
Procedure:code Provenance Questionnaire:name QuestionnaireResponse RelatedPerson:relationship
RequestGroup:code ResearchDefinition ResearchElementDefinition ResearchStudy ResearchSubject
Resource RiskAssessment:code RiskEvidenceSynthesis Schedule SearchParameter:target
ServiceRequest:code Slot Specimen:type SpecimenDefinition StructureDefinition StructureMap
Subscription Substance:code SubstanceNucleicAcid SubstancePolymer SubstanceProtein
SubstanceReferenceInformation SubstanceSourceMaterial SubstanceSpecification SupplyDelivery:type
SupplyRequest:category Task:code TerminologyCapabilities TestReport TestScript ValueSet
VerificationResult VisionPrescription"
  "Types that a retrieve accepts, each with its primary code path.")

(defparameter +fhir-cql-model+
  '("Address use:$AddressUse type:$AddressType text:string line:*string city:string district:string
state:string postalCode:string country:string period:Period"
    "AdverseEvent identifier:Identifier actuality:$AdverseEventActuality category:*CodeableConcept
event:CodeableConcept subject:Reference encounter:Reference date:dateTime detected:dateTime
recordedDate:dateTime resultingCondition:*Reference location:Reference
seriousness:CodeableConcept severity:CodeableConcept outcome:CodeableConcept
recorder:Reference contributor:*Reference suspectEntity:*AdverseEvent.SuspectEntity
subjectMedicalHistory:*Reference referenceDocument:*Reference study:*Reference"
    "AdverseEvent.SuspectEntity instance:Reference causality:*AdverseEvent.SuspectEntity.Causality"
    "AdverseEvent.SuspectEntity.Causality assessment:CodeableConcept productRelatedness:string
author:Reference method:CodeableConcept"
    "Age<Quantity"
    "AllergyIntolerance identifier:*Identifier clinicalStatus:CodeableConcept
verificationStatus:CodeableConcept type:$AllergyIntoleranceType
category:*$AllergyIntoleranceCategory criticality:$AllergyIntoleranceCriticality
code:CodeableConcept patient:Reference encounter:Reference
onset:dateTime|Age|Period|Range|string recordedDate:dateTime recorder:Reference
asserter:Reference lastOccurrence:dateTime note:*Annotation
reaction:*AllergyIntolerance.Reaction"
    "AllergyIntolerance.Reaction substance:CodeableConcept manifestation:*CodeableConcept
description:string onset:dateTime severity:$AllergyIntoleranceSeverity
exposureRoute:CodeableConcept note:*Annotation"
    "Annotation author:Reference|string time:dateTime text:markdown"
    "Appointment identifier:*Identifier status:$AppointmentStatus cancelationReason:CodeableConcept
serviceCategory:*CodeableConcept serviceType:*CodeableConcept specialty:*CodeableConcept
appointmentType:CodeableConcept reasonCode:*CodeableConcept reasonReference:*Reference
priority:unsignedInt description:string supportingInformation:*Reference start:instant
end:instant minutesDuration:positiveInt slot:*Reference created:dateTime comment:string
patientInstruction:string basedOn:*Reference participant:*Appointment.Participant
requestedPeriod:*Period"
    "Appointment.Participant type:*CodeableConcept actor:Reference required:$ParticipantRequired
status:$ParticipationStatus period:Period"
    "Attachment contentType:$MimeType language:code data:$base64Binary url:url size:unsignedInt
hash:$base64Binary title:string creation:dateTime"
    "BackboneElement modifierExtension:*Extension"
    "CarePlan identifier:*Identifier instantiatesCanonical:*canonical instantiatesUri:*uri
basedOn:*Reference replaces:*Reference partOf:*Reference status:$CarePlanStatus
intent:$CarePlanIntent category:*CodeableConcept title:string description:string
subject:Reference encounter:Reference period:Period created:dateTime author:Reference
contributor:*Reference careTeam:*Reference addresses:*Reference supportingInfo:*Reference
goal:*Reference activity:*CarePlan.Activity note:*Annotation"
    "CarePlan.Activity outcomeCodeableConcept:*CodeableConcept outcomeReference:*Reference
progress:*Annotation reference:Reference detail:CarePlan.Activity.Detail"
    "CarePlan.Activity.Detail kind:$CarePlanActivityKind instantiatesCanonical:*canonical
instantiatesUri:*uri code:CodeableConcept reasonCode:*CodeableConcept
reasonReference:*Reference goal:*Reference status:$CarePlanActivityStatus
statusReason:CodeableConcept doNotPerform:boolean scheduled:Timing|Period|string
location:Reference performer:*Reference product:CodeableConcept|Reference
dailyAmount:SimpleQuantity quantity:SimpleQuantity description:string"
    "CareTeam identifier:*Identifier status:$CareTeamStatus category:*CodeableConcept name:string
subject:Reference encounter:Reference period:Period participant:*CareTeam.Participant
reasonCode:*CodeableConcept reasonReference:*Reference managingOrganization:*Reference
telecom:*ContactPoint note:*Annotation"
    "CareTeam.Participant role:*CodeableConcept member:Reference onBehalfOf:Reference period:Period"
    "CodeableConcept coding:*Coding text:string"
    "Coding system:uri version:string code:code display:string userSelected:boolean"
    "Communication identifier:*Identifier instantiatesCanonical:*canonical instantiatesUri:*uri
basedOn:*Reference partOf:*Reference inResponseTo:*Reference status:$CommunicationStatus
statusReason:CodeableConcept category:*CodeableConcept priority:$CommunicationPriority
medium:*CodeableConcept subject:Reference topic:CodeableConcept about:*Reference
encounter:Reference sent:dateTime received:dateTime recipient:*Reference sender:Reference
reasonCode:*CodeableConcept reasonReference:*Reference payload:*Communication.Payload
note:*Annotation"
    "Communication.Payload content:string|Attachment|Reference"
    "Condition identifier:*Identifier clinicalStatus:CodeableConcept
verificationStatus:CodeableConcept category:*CodeableConcept severity:CodeableConcept
code:CodeableConcept bodySite:*CodeableConcept subject:Reference encounter:Reference
onset:dateTime|Age|Period|Range|string abatement:dateTime|Age|Period|Range|string
recordedDate:dateTime recorder:Reference asserter:Reference stage:*Condition.Stage
evidence:*Condition.Evidence note:*Annotation"
    "Condition.Evidence code:*CodeableConcept detail:*Reference"
    "Condition.Stage summary:CodeableConcept assessment:*Reference type:CodeableConcept"
    "ContactDetail name:string telecom:*ContactPoint"
    "ContactPoint system:$ContactPointSystem value:string use:$ContactPointUse rank:positiveInt
period:Period"
    "Contributor type:$ContributorType name:string contact:*ContactDetail"
    "Count<Quantity"
    "Coverage identifier:*Identifier status:$CoverageStatus type:CodeableConcept
policyHolder:Reference subscriber:Reference subscriberId:string beneficiary:Reference
dependent:string relationship:CodeableConcept period:Period payor:*Reference
class:*Coverage.Class order:positiveInt network:string
costToBeneficiary:*Coverage.CostToBeneficiary subrogation:boolean contract:*Reference"
    "Coverage.Class type:CodeableConcept value:string name:string"
    "Coverage.CostToBeneficiary type:CodeableConcept value:SimpleQuantity|Money
exception:*Coverage.CostToBeneficiary.Exception"
    "Coverage.CostToBeneficiary.Exception type:CodeableConcept period:Period"
    "DataRequirement type:$FHIRAllTypes profile:*canonical subject:CodeableConcept|Reference
mustSupport:*string codeFilter:*DataRequirement.CodeFilter
dateFilter:*DataRequirement.DateFilter limit:positiveInt sort:*DataRequirement.Sort"
    "DataRequirement.CodeFilter<Element path:string searchParam:string valueSet:canonical
code:*Coding"
    "DataRequirement.DateFilter<Element path:string searchParam:string
value:dateTime|Period|Duration"
    "DataRequirement.Sort<Element path:string direction:$SortDirection"
    "Device identifier:*Identifier definition:Reference udiCarrier:*Device.UdiCarrier
status:$FHIRDeviceStatus statusReason:*CodeableConcept distinctIdentifier:string
manufacturer:string manufactureDate:dateTime expirationDate:dateTime lotNumber:string
serialNumber:string deviceName:*Device.DeviceName modelNumber:string partNumber:string
type:CodeableConcept specialization:*Device.Specialization version:*Device.Version
property:*Device.Property patient:Reference owner:Reference contact:*ContactPoint
location:Reference url:uri note:*Annotation safety:*CodeableConcept parent:Reference"
    "Device.DeviceName name:string type:$DeviceNameType"
    "Device.Property type:CodeableConcept valueQuantity:*Quantity valueCode:*CodeableConcept"
    "Device.Specialization systemType:CodeableConcept version:string"
    "Device.UdiCarrier deviceIdentifier:string issuer:uri jurisdiction:uri
carrierAIDC:$base64Binary carrierHRF:string entryType:$UDIEntryType"
    "Device.Version type:CodeableConcept component:Identifier value:string"
    "DeviceRequest identifier:*Identifier instantiatesCanonical:*canonical instantiatesUri:*uri
basedOn:*Reference priorRequest:*Reference groupIdentifier:Identifier
status:$DeviceRequestStatus intent:$RequestIntent priority:$RequestPriority
code:Reference|CodeableConcept parameter:*DeviceRequest.Parameter subject:Reference
encounter:Reference occurrence:dateTime|Period|Timing authoredOn:dateTime requester:Reference
performerType:CodeableConcept performer:Reference reasonCode:*CodeableConcept
reasonReference:*Reference insurance:*Reference supportingInfo:*Reference note:*Annotation
relevantHistory:*Reference"
    "DeviceRequest.Parameter code:CodeableConcept value:CodeableConcept|Quantity|Range|boolean"
    "DeviceUseStatement identifier:*Identifier basedOn:*Reference status:$DeviceUseStatementStatus
subject:Reference derivedFrom:*Reference timing:Timing|Period|dateTime recordedOn:dateTime
source:Reference device:Reference reasonCode:*CodeableConcept reasonReference:*Reference
bodySite:CodeableConcept note:*Annotation"
    "DiagnosticReport identifier:*Identifier basedOn:*Reference status:$DiagnosticReportStatus
category:*CodeableConcept code:CodeableConcept subject:Reference encounter:Reference
effective:dateTime|Period issued:instant performer:*Reference resultsInterpreter:*Reference
specimen:*Reference result:*Reference imagingStudy:*Reference media:*DiagnosticReport.Media
conclusion:string conclusionCode:*CodeableConcept presentedForm:*Attachment"
    "DiagnosticReport.Media comment:string link:Reference"
    "Distance<Quantity"
    "DocumentReference masterIdentifier:Identifier identifier:*Identifier
status:$DocumentReferenceStatus docStatus:$ReferredDocumentStatus type:CodeableConcept
category:*CodeableConcept subject:Reference date:instant author:*Reference
authenticator:Reference custodian:Reference relatesTo:*DocumentReference.RelatesTo
description:string securityLabel:*CodeableConcept content:*DocumentReference.Content
context:DocumentReference.Context"
    "DocumentReference.Content attachment:Attachment format:Coding"
    "DocumentReference.Context encounter:*Reference event:*CodeableConcept period:Period
facilityType:CodeableConcept practiceSetting:CodeableConcept sourcePatientInfo:Reference
related:*Reference"
    "DocumentReference.RelatesTo code:$DocumentRelationshipType target:Reference"
    "DomainResource<Resource text:Narrative contained:*Resource extension:*Extension
modifierExtension:*Extension"
    "Dosage<BackboneElement sequence:integer text:string additionalInstruction:*CodeableConcept
patientInstruction:string timing:Timing asNeeded:boolean|CodeableConcept site:CodeableConcept
route:CodeableConcept method:CodeableConcept doseAndRate:*Dosage.DoseAndRate
maxDosePerPeriod:Ratio maxDosePerAdministration:SimpleQuantity
maxDosePerLifetime:SimpleQuantity"
    "Dosage.DoseAndRate<Element type:CodeableConcept dose:Range|SimpleQuantity
rate:Ratio|Range|SimpleQuantity"
    "Duration<Quantity"
    "Element id:!String extension:*Extension"
    "Encounter identifier:*Identifier status:$EncounterStatus
statusHistory:*Encounter.StatusHistory class:Coding classHistory:*Encounter.ClassHistory
type:*CodeableConcept serviceType:CodeableConcept priority:CodeableConcept subject:Reference
episodeOfCare:*Reference basedOn:*Reference participant:*Encounter.Participant
appointment:*Reference period:Period length:Duration reasonCode:*CodeableConcept
reasonReference:*Reference diagnosis:*Encounter.Diagnosis account:*Reference
hospitalization:Encounter.Hospitalization location:*Encounter.Location
serviceProvider:Reference partOf:Reference"
    "Encounter.ClassHistory class:Coding period:Period"
    "Encounter.Diagnosis condition:Reference use:CodeableConcept rank:positiveInt"
    "Encounter.Hospitalization preAdmissionIdentifier:Identifier origin:Reference
admitSource:CodeableConcept reAdmission:CodeableConcept dietPreference:*CodeableConcept
specialCourtesy:*CodeableConcept specialArrangement:*CodeableConcept destination:Reference
dischargeDisposition:CodeableConcept"
    "Encounter.Location location:Reference status:$EncounterLocationStatus
physicalType:CodeableConcept period:Period"
    "Encounter.Participant type:*CodeableConcept period:Period individual:Reference"
    "Encounter.StatusHistory status:$EncounterStatus period:Period"
    "EpisodeOfCare identifier:*Identifier status:$EpisodeOfCareStatus
statusHistory:*EpisodeOfCare.StatusHistory type:*CodeableConcept
diagnosis:*EpisodeOfCare.Diagnosis patient:Reference managingOrganization:Reference
period:Period referralRequest:*Reference careManager:Reference team:*Reference
account:*Reference"
    "EpisodeOfCare.Diagnosis condition:Reference role:CodeableConcept rank:positiveInt"
    "EpisodeOfCare.StatusHistory status:$EpisodeOfCareStatus period:Period"
    "Expression description:string name:id language:code expression:string reference:uri"
    "Extension url:uri
value:$base64Binary|boolean|canonical|code|date|dateTime|decimal|id|instant|integer|markdown|oid|positiveInt|string|time|unsignedInt|uri|url|uuid|Address|Age|Annotation|Attachment|CodeableConcept|Coding|ContactPoint|Count|Distance|Duration|HumanName|Identifier|Money|Period|Quantity|Range|Ratio|Reference|SampledData|Signature|Timing|ContactDetail|Contributor|DataRequirement|Expression|ParameterDefinition|RelatedArtifact|TriggerDefinition|UsageContext|Dosage|Meta"
    "FamilyMemberHistory identifier:*Identifier instantiatesCanonical:*canonical
instantiatesUri:*uri status:$FamilyHistoryStatus dataAbsentReason:CodeableConcept
patient:Reference date:dateTime name:string relationship:CodeableConcept sex:CodeableConcept
born:Period|date|string age:Age|Range|string estimatedAge:boolean
deceased:boolean|Age|Range|date|string reasonCode:*CodeableConcept reasonReference:*Reference
note:*Annotation condition:*FamilyMemberHistory.Condition"
    "FamilyMemberHistory.Condition code:CodeableConcept outcome:CodeableConcept
contributedToDeath:boolean onset:Age|Range|Period|string note:*Annotation"
    "Flag identifier:*Identifier status:$FlagStatus category:*CodeableConcept code:CodeableConcept
subject:Reference period:Period encounter:Reference author:Reference"
    "Goal identifier:*Identifier lifecycleStatus:$GoalLifecycleStatus
achievementStatus:CodeableConcept category:*CodeableConcept priority:CodeableConcept
description:CodeableConcept subject:Reference start:date|CodeableConcept target:*Goal.Target
statusDate:date statusReason:string expressedBy:Reference addresses:*Reference
note:*Annotation outcomeCode:*CodeableConcept outcomeReference:*Reference"
    "Goal.Target measure:CodeableConcept
detail:Quantity|Range|CodeableConcept|string|boolean|integer|Ratio due:date|Duration"
    "HumanName use:$NameUse text:string family:string given:*string prefix:*string suffix:*string
period:Period"
    "Identifier use:$IdentifierUse type:CodeableConcept system:uri value:string period:Period
assigner:Reference"
    "ImagingStudy identifier:*Identifier status:$ImagingStudyStatus modality:*Coding
subject:Reference encounter:Reference started:dateTime basedOn:*Reference referrer:Reference
interpreter:*Reference endpoint:*Reference numberOfSeries:unsignedInt
numberOfInstances:unsignedInt procedureReference:Reference procedureCode:*CodeableConcept
location:Reference reasonCode:*CodeableConcept reasonReference:*Reference note:*Annotation
description:string series:*ImagingStudy.Series"
    "ImagingStudy.Series uid:id number:unsignedInt modality:Coding description:string
numberOfInstances:unsignedInt endpoint:*Reference bodySite:Coding laterality:Coding
specimen:*Reference started:dateTime performer:*ImagingStudy.Series.Performer
instance:*ImagingStudy.Series.Instance"
    "ImagingStudy.Series.Instance uid:id sopClass:Coding number:unsignedInt title:string"
    "ImagingStudy.Series.Performer function:CodeableConcept actor:Reference"
    "Immunization identifier:*Identifier status:$ImmunizationStatus statusReason:CodeableConcept
vaccineCode:CodeableConcept patient:Reference encounter:Reference occurrence:dateTime|string
recorded:dateTime primarySource:boolean reportOrigin:CodeableConcept location:Reference
manufacturer:Reference lotNumber:string expirationDate:date site:CodeableConcept
route:CodeableConcept doseQuantity:SimpleQuantity performer:*Immunization.Performer
note:*Annotation reasonCode:*CodeableConcept reasonReference:*Reference isSubpotent:boolean
subpotentReason:*CodeableConcept education:*Immunization.Education
programEligibility:*CodeableConcept fundingSource:CodeableConcept
reaction:*Immunization.Reaction protocolApplied:*Immunization.ProtocolApplied"
    "Immunization.Education documentType:string reference:uri publicationDate:dateTime
presentationDate:dateTime"
    "Immunization.Performer function:CodeableConcept actor:Reference"
    "Immunization.ProtocolApplied series:string authority:Reference targetDisease:*CodeableConcept
doseNumber:positiveInt|string seriesDoses:positiveInt|string"
    "Immunization.Reaction date:dateTime detail:Reference reported:boolean"
    "Location identifier:*Identifier status:$LocationStatus operationalStatus:Coding name:string
alias:*string description:string mode:$LocationMode type:*CodeableConcept
telecom:*ContactPoint address:Address physicalType:CodeableConcept position:Location.Position
managingOrganization:Reference partOf:Reference hoursOfOperation:*Location.HoursOfOperation
availabilityExceptions:string endpoint:*Reference"
    "Location.HoursOfOperation daysOfWeek:*$DaysOfWeek allDay:boolean openingTime:time
closingTime:time"
    "Location.Position longitude:decimal latitude:decimal altitude:decimal"
    "Medication identifier:*Identifier code:CodeableConcept status:$MedicationStatus
manufacturer:Reference form:CodeableConcept amount:Ratio ingredient:*Medication.Ingredient
batch:Medication.Batch"
    "Medication.Batch lotNumber:string expirationDate:dateTime"
    "Medication.Ingredient item:CodeableConcept|Reference isActive:boolean strength:Ratio"
    "MedicationAdministration identifier:*Identifier instantiates:*uri partOf:*Reference
status:$MedicationAdministrationStatus statusReason:*CodeableConcept category:CodeableConcept
medication:CodeableConcept|Reference subject:Reference context:Reference
supportingInformation:*Reference effective:dateTime|Period
performer:*MedicationAdministration.Performer reasonCode:*CodeableConcept
reasonReference:*Reference request:Reference device:*Reference note:*Annotation
dosage:MedicationAdministration.Dosage eventHistory:*Reference"
    "MedicationAdministration.Dosage text:string site:CodeableConcept route:CodeableConcept
method:CodeableConcept dose:SimpleQuantity rate:Ratio|SimpleQuantity"
    "MedicationAdministration.Performer function:CodeableConcept actor:Reference"
    "MedicationDispense identifier:*Identifier partOf:*Reference status:$MedicationDispenseStatus
statusReason:CodeableConcept|Reference category:CodeableConcept
medication:CodeableConcept|Reference subject:Reference context:Reference
supportingInformation:*Reference performer:*MedicationDispense.Performer location:Reference
authorizingPrescription:*Reference type:CodeableConcept quantity:SimpleQuantity
daysSupply:SimpleQuantity whenPrepared:dateTime whenHandedOver:dateTime destination:Reference
receiver:*Reference note:*Annotation dosageInstruction:*Dosage
substitution:MedicationDispense.Substitution detectedIssue:*Reference eventHistory:*Reference"
    "MedicationDispense.Performer function:CodeableConcept actor:Reference"
    "MedicationDispense.Substitution wasSubstituted:boolean type:CodeableConcept
reason:*CodeableConcept responsibleParty:*Reference"
    "MedicationRequest identifier:*Identifier status:$MedicationRequestStatus
statusReason:CodeableConcept intent:$MedicationRequestIntent category:*CodeableConcept
priority:$MedicationRequestPriority doNotPerform:boolean reported:boolean|Reference
medication:CodeableConcept|Reference subject:Reference encounter:Reference
supportingInformation:*Reference authoredOn:dateTime requester:Reference performer:Reference
performerType:CodeableConcept recorder:Reference reasonCode:*CodeableConcept
reasonReference:*Reference instantiatesCanonical:*canonical instantiatesUri:*uri
basedOn:*Reference groupIdentifier:Identifier courseOfTherapyType:CodeableConcept
insurance:*Reference note:*Annotation dosageInstruction:*Dosage
dispenseRequest:MedicationRequest.DispenseRequest substitution:MedicationRequest.Substitution
priorPrescription:Reference detectedIssue:*Reference eventHistory:*Reference"
    "MedicationRequest.DispenseRequest initialFill:MedicationRequest.DispenseRequest.InitialFill
dispenseInterval:Duration validityPeriod:Period numberOfRepeatsAllowed:unsignedInt
quantity:SimpleQuantity expectedSupplyDuration:Duration performer:Reference"
    "MedicationRequest.DispenseRequest.InitialFill quantity:SimpleQuantity duration:Duration"
    "MedicationRequest.Substitution allowed:boolean|CodeableConcept reason:CodeableConcept"
    "MedicationStatement identifier:*Identifier basedOn:*Reference partOf:*Reference
status:$MedicationStatementStatus statusReason:*CodeableConcept category:CodeableConcept
medication:CodeableConcept|Reference subject:Reference context:Reference
effective:dateTime|Period dateAsserted:dateTime informationSource:Reference
derivedFrom:*Reference reasonCode:*CodeableConcept reasonReference:*Reference note:*Annotation
dosage:*Dosage"
    "Meta versionId:id lastUpdated:instant source:uri profile:*canonical security:*Coding
tag:*Coding"
    "Money value:decimal currency:$CurrencyCode"
    "Narrative status:$NarrativeStatus div:$xhtml"
    "Observation identifier:*Identifier basedOn:*Reference partOf:*Reference
status:$ObservationStatus category:*CodeableConcept code:CodeableConcept subject:Reference
focus:*Reference encounter:Reference effective:dateTime|Period|Timing|instant issued:instant
performer:*Reference
value:Quantity|CodeableConcept|string|boolean|integer|Range|Ratio|SampledData|time|dateTime|Period
dataAbsentReason:CodeableConcept interpretation:*CodeableConcept note:*Annotation
bodySite:CodeableConcept method:CodeableConcept specimen:Reference device:Reference
referenceRange:*Observation.ReferenceRange hasMember:*Reference derivedFrom:*Reference
component:*Observation.Component"
    "Observation.Component code:CodeableConcept
value:Quantity|CodeableConcept|string|boolean|integer|Range|Ratio|SampledData|time|dateTime|Period
dataAbsentReason:CodeableConcept interpretation:*CodeableConcept
referenceRange:*Observation.ReferenceRange"
    "Observation.ReferenceRange low:SimpleQuantity high:SimpleQuantity type:CodeableConcept
appliesTo:*CodeableConcept age:Range text:string"
    "Organization identifier:*Identifier active:boolean type:*CodeableConcept name:string
alias:*string telecom:*ContactPoint address:*Address partOf:Reference
contact:*Organization.Contact endpoint:*Reference"
    "Organization.Contact purpose:CodeableConcept name:HumanName telecom:*ContactPoint
address:Address"
    "ParameterDefinition name:code use:$ParameterUse min:integer max:string documentation:string
type:$FHIRAllTypes profile:canonical"
    "Patient identifier:*Identifier active:boolean name:*HumanName telecom:*ContactPoint
gender:$AdministrativeGender birthDate:date deceased:boolean|dateTime address:*Address
maritalStatus:CodeableConcept multipleBirth:boolean|integer photo:*Attachment
contact:*Patient.Contact communication:*Patient.Communication generalPractitioner:*Reference
managingOrganization:Reference link:*Patient.Link"
    "Patient.Communication language:CodeableConcept preferred:boolean"
    "Patient.Contact relationship:*CodeableConcept name:HumanName telecom:*ContactPoint
address:Address gender:$AdministrativeGender organization:Reference period:Period"
    "Patient.Link other:Reference type:$LinkType"
    "Period start:dateTime end:dateTime"
    "Practitioner identifier:*Identifier active:boolean name:*HumanName telecom:*ContactPoint
address:*Address gender:$AdministrativeGender birthDate:date photo:*Attachment
qualification:*Practitioner.Qualification communication:*CodeableConcept"
    "Practitioner.Qualification identifier:*Identifier code:CodeableConcept period:Period
issuer:Reference"
    "PractitionerRole identifier:*Identifier active:boolean period:Period practitioner:Reference
organization:Reference code:*CodeableConcept specialty:*CodeableConcept location:*Reference
healthcareService:*Reference telecom:*ContactPoint
availableTime:*PractitionerRole.AvailableTime notAvailable:*PractitionerRole.NotAvailable
availabilityExceptions:string endpoint:*Reference"
    "PractitionerRole.AvailableTime daysOfWeek:*$DaysOfWeek allDay:boolean availableStartTime:time
availableEndTime:time"
    "PractitionerRole.NotAvailable description:string during:Period"
    "Procedure identifier:*Identifier instantiatesCanonical:*canonical instantiatesUri:*uri
basedOn:*Reference partOf:*Reference status:$ProcedureStatus statusReason:CodeableConcept
category:CodeableConcept code:CodeableConcept subject:Reference encounter:Reference
performed:dateTime|Period|string|Age|Range recorder:Reference asserter:Reference
performer:*Procedure.Performer location:Reference reasonCode:*CodeableConcept
reasonReference:*Reference bodySite:*CodeableConcept outcome:CodeableConcept report:*Reference
complication:*CodeableConcept complicationDetail:*Reference followUp:*CodeableConcept
note:*Annotation focalDevice:*Procedure.FocalDevice usedReference:*Reference
usedCode:*CodeableConcept"
    "Procedure.FocalDevice action:CodeableConcept manipulated:Reference"
    "Procedure.Performer function:CodeableConcept actor:Reference onBehalfOf:Reference"
    "Quantity value:decimal comparator:$QuantityComparator unit:string system:uri code:code"
    "QuestionnaireResponse identifier:Identifier basedOn:*Reference partOf:*Reference
questionnaire:canonical status:$QuestionnaireResponseStatus subject:Reference
encounter:Reference authored:dateTime author:Reference source:Reference
item:*QuestionnaireResponse.Item"
    "QuestionnaireResponse.Item linkId:string definition:uri text:string
answer:*QuestionnaireResponse.Item.Answer item:*QuestionnaireResponse.Item"
    "QuestionnaireResponse.Item.Answer
value:boolean|decimal|integer|date|dateTime|time|string|uri|Attachment|Coding|Quantity|Reference
item:*QuestionnaireResponse.Item"
    "Range low:SimpleQuantity high:SimpleQuantity"
    "Ratio numerator:Quantity denominator:Quantity"
    "Reference reference:string type:uri identifier:Identifier display:string"
    "RelatedArtifact type:$RelatedArtifactType label:string display:string citation:markdown
url:url document:Attachment resource:canonical"
    "RelatedPerson identifier:*Identifier active:boolean patient:Reference
relationship:*CodeableConcept name:*HumanName telecom:*ContactPoint
gender:$AdministrativeGender birthDate:date address:*Address photo:*Attachment period:Period
communication:*RelatedPerson.Communication"
    "RelatedPerson.Communication language:CodeableConcept preferred:boolean"
    "Resource id:id meta:Meta implicitRules:uri language:code"
    "RiskAssessment identifier:*Identifier basedOn:Reference parent:Reference
status:$RiskAssessmentStatus method:CodeableConcept code:CodeableConcept subject:Reference
encounter:Reference occurrence:dateTime|Period condition:Reference performer:Reference
reasonCode:*CodeableConcept reasonReference:*Reference basis:*Reference
prediction:*RiskAssessment.Prediction mitigation:string note:*Annotation"
    "RiskAssessment.Prediction outcome:CodeableConcept probability:decimal|Range
qualitativeRisk:CodeableConcept relativeRisk:decimal when:Period|Range rationale:string"
    "SampledData origin:SimpleQuantity period:decimal factor:decimal lowerLimit:decimal
upperLimit:decimal dimensions:positiveInt data:string"
    "ServiceRequest identifier:*Identifier instantiatesCanonical:*canonical instantiatesUri:*uri
basedOn:*Reference replaces:*Reference requisition:Identifier status:$ServiceRequestStatus
intent:$ServiceRequestIntent category:*CodeableConcept priority:$ServiceRequestPriority
doNotPerform:boolean code:CodeableConcept orderDetail:*CodeableConcept
quantity:Quantity|Ratio|Range subject:Reference encounter:Reference
occurrence:dateTime|Period|Timing asNeeded:boolean|CodeableConcept authoredOn:dateTime
requester:Reference performerType:CodeableConcept performer:*Reference
locationCode:*CodeableConcept locationReference:*Reference reasonCode:*CodeableConcept
reasonReference:*Reference insurance:*Reference supportingInfo:*Reference specimen:*Reference
bodySite:*CodeableConcept note:*Annotation patientInstruction:string
relevantHistory:*Reference"
    "Signature type:*Coding when:instant who:Reference onBehalfOf:Reference targetFormat:$MimeType
sigFormat:$MimeType data:$base64Binary"
    "SimpleQuantity<Quantity"
    "Specimen identifier:*Identifier accessionIdentifier:Identifier status:$SpecimenStatus
type:CodeableConcept subject:Reference receivedTime:dateTime parent:*Reference
request:*Reference collection:Specimen.Collection processing:*Specimen.Processing
container:*Specimen.Container condition:*CodeableConcept note:*Annotation"
    "Specimen.Collection collector:Reference collected:dateTime|Period duration:Duration
quantity:SimpleQuantity method:CodeableConcept bodySite:CodeableConcept
fastingStatus:CodeableConcept|Duration"
    "Specimen.Container identifier:*Identifier description:string type:CodeableConcept
capacity:SimpleQuantity specimenQuantity:SimpleQuantity additive:CodeableConcept|Reference"
    "Specimen.Processing description:string procedure:CodeableConcept additive:*Reference
time:dateTime|Period"
    "Timing<BackboneElement event:*dateTime repeat:Timing.Repeat code:CodeableConcept"
    "Timing.Repeat<Element bounds:Duration|Range|Period count:positiveInt countMax:positiveInt
duration:decimal durationMax:decimal durationUnit:$UnitsOfTime frequency:positiveInt
frequencyMax:positiveInt period:decimal periodMax:decimal periodUnit:$UnitsOfTime
dayOfWeek:*$DayOfWeek timeOfDay:*time when:*$EventTiming offset:unsignedInt"
    "TriggerDefinition type:$TriggerType name:string timing:Timing|Reference|date|dateTime
data:*DataRequirement condition:Expression"
    "UsageContext code:Coding value:CodeableConcept|Quantity|Range|Reference"
    "boolean value:!Boolean"
    "canonical<uri value:!String"
    "code<string value:!String"
    "date value:!Date"
    "dateTime value:!DateTime"
    "decimal value:!Decimal"
    "id<string value:!String"
    "instant value:!DateTime"
    "integer value:!Integer"
    "markdown<string value:!String"
    "oid<uri value:!String"
    "positiveInt<integer value:!Integer"
    "string value:!String"
    "time value:!Time"
    "unsignedInt<integer value:!Integer"
    "uri value:!String"
    "url<uri value:!String"
    "uuid<uri value:!String")
  "Elements of common clinical resources and their data types. Each entry is
\"Name<Base element:type ...\". * marks a list, | a choice, $ a code with a required
binding and ! a System type. Resources extend DomainResource, nested types
BackboneElement and other types Element unless a base is given.")

(defparameter +fhir-cql-other-elements+
  "account:Reference action:*? action:*CodeableConcept action:code activity:CodeableConcept
actor:*? actor:*Reference additive:*? additive:Reference address:string address:url
addresses:*CodeableConcept alias:string allowed:boolean amount:? amount:?|? amount:Money
amount:Quantity amount:SimpleQuantity amount:decimal answer:*? answer:?|? appointment:Reference
author:*? author:*ContactDetail authority:*Reference authority:CodeableConcept authority:uri
availableTime:*? basis:string careTeam:*? category:*Coding category:code class:*Coding
class:CodeableConcept code:*? code:string code:uri collection:*CodeableConcept collection:?
comment:*string comment:markdown comparator:*code component:*? condition:*? condition:*id
condition:string contact:*? contact:*Reference contact:ContactPoint container:?
content:*Attachment content:*Reference content:Attachment content:code context:*?
context:CodeableConcept context:id count:integer count:unsignedInt country:*CodeableConcept
country:CodeableConcept created:?|? created:date data:*? date:?|? date:date definition:*markdown
definition:? definition:?|? definition:canonical definition:markdown definition:string
dependent:*? derivedFrom:*canonical derivedFrom:canonical description:*CodeableConcept
description:markdown destination:*? destination:integer detail:*? detail:string detail:uri
deviceName:*? deviceName:string diagnosis:*? diagnosis:?|? document:*?
documentation:*RelatedArtifact documentation:markdown dosage:*? due:Duration duration:Period
duration:Quantity duration:SimpleQuantity end:integer endpoint:*? endpoint:url event:*?
event:?|? evidence:*? expression:*string expression:Expression family:CodeableConcept focus:*?
focus:*CodeableConcept focus:Reference form:Attachment format:*code frequency:Timing
gender:CodeableConcept goal:*? identifier:id identifier:uri ingredient:*? ingredient:*Reference
instance:*? instance:*Reference instance:boolean instantiates:*canonical
instantiatesCanonical:Reference instantiatesCanonical:canonical instantiatesUri:uri insurance:*?
intent:CodeableConcept issued:dateTime item:*? item:*Reference item:Reference
jurisdiction:*CodeableConcept jurisdiction:CodeableConcept language:*CodeableConcept
language:*code language:string lastUpdated:dateTime length:integer limit:*? link:*? link:*uri
linkId:*string location:*CodeableConcept location:*string location:?|? location:CodeableConcept
location:uri manufacturer:*Reference manufacturer:?|? measure:canonical media:Coding member:*?
method:code min:unsignedInt mitigation:*? modality:CodeableConcept mustSupport:boolean name:*?
name:?|? name:CodeableConcept network:*Reference network:? network:CodeableConcept
notAvailable:*? number:*unsignedInt number:positiveInt number:string offset:?|? offset:integer
operationalStatus:code order:CodeableConcept organization:*Reference origin:*? origin:*integer
origin:integer other:*string outcome:*Reference outcome:Reference outcome:Resource outcome:code
parameter:*? parameter:*ParameterDefinition parent:*canonical partOf:*canonical participant:*?
participant:*Reference payload:*? payload:code performer:*? performerType:*CodeableConcept
period:*Period period:Duration period:Quantity photo:Attachment prefix:string primarySource:*?
priority:positiveInt procedure:*? procedure:? procedure:?|? processing:*? product:*?
product:CodeableConcept profile:*Reference profile:Coding property:*? property:*code
property:code property:uri purpose:*Coding purpose:*code purpose:markdown
qualification:CodeableConcept quantity:Quantity quantity:Ratio quantity:integer
quantity:unsignedInt rationale:markdown reason:*string reason:Coding reason:string
reasonCode:CodeableConcept reasonReference:Reference receiver:Reference receiver:string
recipient:Reference recorded:instant reference:*Reference reference:Identifier referenceRange:?
related:*? relatesTo:*? relationship:*? relationship:Coding relationship:code repeat:*?
replaces:*canonical request:? requester:*Reference required:boolean resource:*? resource:*code
resource:Reference resource:Resource resource:code result:Reference result:code role:Coding
role:code searchParam:*? security:? securityLabel:*? securityLabel:*Coding sequence:positiveInt
sequence:string site:*Reference site:string source:*? source:*Reference source:? source:?|?
source:canonical source:string specialization:*? start:CodeableConcept start:code start:integer
state:code status:CodeableConcept status:string statusDate:dateTime strength:*? strength:code
study:Reference subject:*? subject:*Reference substance:? substance:?|? substitution:*?
substitution:CodeableConcept summary:string supportingInfo:*? supportingInformation:string
system:boolean system:canonical systemType:string target:*? target:*Reference target:*code
target:?|? target:Identifier target:uri targetDisease:CodeableConcept time:instant
topic:*CodeableConcept topic:?|? topic:Reference type:*? type:Coding type:boolean type:string
unit:CodeableConcept url:canonical url:string use:Coding vaccineCode:*CodeableConcept
value:*string value:CodeableConcept value:Quantity value:dateTime valueSet:*canonical version:*?
version:*string versionId:string"
  "Other types in the full model of elements that are also named above. ? is a type
left out of the tables. They keep inference for included expressions sound.")

;;; Types
;;;
;;; System types are keywords, as in cql.lisp. A FHIR type is its name.
;;; (:LIST type), (:CHOICE type...) and (:ANY type...) combine them, where :ANY
;;; holds the possible types of an element below an expression of :UNKNOWN type.

(defvar *fhir-cql-types* (make-hash-table :test #'equal)
  "FHIR type name -> (base . ((element . type) ...)).")
(defvar *fhir-cql-elements* (make-hash-table :test #'equal)
  "Element name -> its types in the whole FHIR model.")
(defvar *fhir-cql-code-paths* (make-hash-table :test #'equal)
  "Retrievable type name -> primary code path or NIL.")

(defun fhir-cql-split (text separators)
  (remove "" (uiop:split-string text :separator separators) :test #'string=))

(defun fhir-cql-words (text) (fhir-cql-split text '(#\Space #\Newline)))

(defun fhir-cql-read-type (text)
  "Read a type of the tables below."
  (case (char text 0)
    (#\* (list :list (fhir-cql-read-type (subseq text 1))))
    (#\! (intern (string-upcase (subseq text 1)) :keyword))
    (#\? (if (find #\| text) '(:choice) :unknown))
    (t (if (find #\| text)
           (cons :choice (mapcar #'fhir-cql-read-type (fhir-cql-split text '(#\|))))
           (let ((name (string-left-trim "$" text)))
             (unless (or (string= name text) (gethash name *fhir-cql-types*))
               (setf (gethash name *fhir-cql-types*) '("Element" ("value" . :string))))
             name)))))

(defun fhir-cql-load-model ()
  (mapc #'clrhash (list *fhir-cql-types* *fhir-cql-elements* *fhir-cql-code-paths*))
  (dolist (entry (fhir-cql-words +fhir-cql-retrievable+))
    (destructuring-bind (name &optional path) (fhir-cql-split entry '(#\:))
      (setf (gethash name *fhir-cql-code-paths*) path
            ;; The model below adds elements to some of these types.
            (gethash name *fhir-cql-types*)
            (list (if (member name '("Binary" "Bundle" "Parameters") :test #'string=)
                      "Resource"
                      "DomainResource")))))
  (flet ((element (text)
           (destructuring-bind (name type) (fhir-cql-split text '(#\:))
             (let ((type (fhir-cql-read-type type)))
               (pushnew type (gethash name *fhir-cql-elements*) :test #'equal)
               (cons name type)))))
    (dolist (entry +fhir-cql-model+)
      (destructuring-bind (head . elements) (fhir-cql-words entry)
        (destructuring-bind (name &optional base) (fhir-cql-split head '(#\<))
          (setf (gethash name *fhir-cql-types*)
                (cons (cond (base)
                            ((member name '("Element" "Resource") :test #'string=) nil)
                            ((find #\. name) "BackboneElement")
                            ((nth-value 1 (gethash name *fhir-cql-code-paths*)) "DomainResource")
                            (t "Element"))
                      (mapcar #'element elements))))))
    (mapc #'element (fhir-cql-words +fhir-cql-other-elements+))))

(fhir-cql-load-model)

(defun fhir-cql-kind-p (type kind)
  (and (consp type) (eq (first type) kind)))

(defun fhir-cql-type-name (type)
  (cond ((stringp type) (format nil "FHIR.~A" type))
        ((eq type :null) "null")
        ((eq type :unknown) "an expression of unknown type")
        ((keywordp type)
         (case type (:date "Date") (:time "Time") (:code "Code") (:concept "Concept")
           (t (cql-type-name type))))
        ((eq (first type) :list) (format nil "a list of ~A" (fhir-cql-type-name (second type))))
        ((eq (first type) :choice) "a choice of FHIR types")
        (t "one of several FHIR types")))

(defun fhir-cql-any (types)
  (let ((types (remove-duplicates
                (loop for type in types
                      append (if (fhir-cql-kind-p type :any) (rest type) (list type)))
                :test #'equal)))
    (if (rest types) (cons :any types) (first types))))

(defun fhir-cql-base-p (type base)
  "Is the FHIR type TYPE equal to BASE or derived from it?"
  (loop for name = type then (first (gethash name *fhir-cql-types*))
        while name thereis (string= name base)))

(defun fhir-cql-conversion (type)
  "Return the FHIRHelpers function for a FHIR type and its System type, or NIL."
  (cond
    ((fhir-cql-kind-p type :any)
     (let ((all (mapcar (lambda (type) (multiple-value-list (fhir-cql-conversion type)))
                        (rest type))))
       (when (every (lambda (one) (equal one (first all))) all)
         (values-list (first all)))))
    ((not (stringp type)) nil)
    (t (loop for (base function system) in
             '(("CodeableConcept" "ToConcept" :concept) ("Coding" "ToCode" :code)
               ("boolean" "ToBoolean" :boolean) ("integer" "ToInteger" :integer)
               ("decimal" "ToDecimal" :decimal) ("dateTime" "ToDateTime" :datetime)
               ("instant" "ToDateTime" :datetime) ("date" "ToDate" :date)
               ("time" "ToTime" :time) ("string" "ToString" :string) ("uri" "ToString" :string))
             when (fhir-cql-base-p type base)
               return (values function system)
             ;; The remaining types with a String value are codes with a required binding.
             finally (when (equal (rest (gethash type *fhir-cql-types*)) '(("value" . :string)))
                       (return (values "ToString" :string)))))))

;;; Parser

(declaim (ftype function fhir-cql-parse-expression fhir-cql-expression
                fhir-cql-compile-definition))

(defstruct (fhir-cql-library (:include cql-library))
  (includes nil)                        ; (name path version), all sections reversed
  (value-sets nil)                      ; (name uri version)
  (codes nil))                          ; (name code display system-library system)

(defun fhir-cql-entry (name entries)
  (find name entries :key #'first :test #'string=))

(defun fhir-cql-unsupported-operator ()
  ;; The query around an expression handles its return clause.
  (unless (cql-at-p "return") (cql-check-operator)))

(defun fhir-cql-parse-name (description)
  "Read a name with an optional library name. Return the library token or NIL, then the name."
  (let ((name (cql-expect-name description)))
    (if (cql-accept ".")
        (values name (cql-expect-name description))
        (values nil name))))

(defun fhir-cql-parse-code ()
  "Parse the rest of Code '...' from a code system."
  (cql-expect "Code")
  (let ((code (cql-expect-text "a code string")))
    (cql-expect "from")
    (multiple-value-bind (library system) (fhir-cql-parse-name "a code system name")
      (list :code code library system
            (and (cql-accept "display") (cql-expect-text "a display string"))))))

(defun fhir-cql-parse-retrieve ()
  (let* ((start (cql-expect "[")) (path nil) (comparator nil) (terminology nil) (type nil))
    (multiple-value-bind (model name) (fhir-cql-parse-name "a resource type")
      (when (and model (string/= (cql-token-text model) "FHIR"))
        (cql-fail model "Unknown data model ~A" (cql-describe model)))
      (setf type name))
    (when (cql-accept ":")
      (when (some (lambda (text) (cql-at-p text 1)) '("in" "~" "="))
        (setf path (cql-next))
        (unless (member (cql-token-kind path) '(:word :identifier))
          (cql-fail path "Expected a code property, found ~A" (cql-describe path)))
        (setf comparator (cql-next)))
      (setf terminology
            (if (cql-at-p "Code")
                (fhir-cql-parse-code)
                (multiple-value-bind (library name)
                    (fhir-cql-parse-name "a code or value set name")
                  (list :name library name)))))
    (cql-close (cql-new-node :retrieve start (list type path comparator terminology))
               (cql-expect "]"))))

(defun fhir-cql-parse-primary ()
  (let ((token (cql-peek)))
    (cond
      ((cql-accept "(")
       (let ((node (fhir-cql-parse-expression)))
         (setf (cql-node-first node) token)
         (cql-close node (cql-expect ")"))))
      ((cql-at-p "[") (fhir-cql-parse-retrieve))
      ((cql-at-p "Interval") (cql-parse-interval))
      ((cql-accept "not")
       (cql-new-node :not token nil (fhir-cql-parse-expression +cql-not-level+)))
      ((cql-accept "exists")
       (cql-new-node :exists token nil (fhir-cql-parse-expression +cql-exists-level+)))
      ((member (cql-token-kind token) '(:string :integer :decimal :datetime))
       (cql-new-node (cql-token-kind token) (cql-next) (cql-token-text token)))
      ((cql-accept "null") (cql-new-node :null token nil))
      ((or (cql-accept "true") (cql-accept "false"))
       (cql-new-node :boolean token (cql-token-text token)))
      ((cql-name-p token)
       (cql-expect-name "a name")
       (cond ((not (cql-at-p "(")) (cql-new-node :name token (cql-token-text token)))
             ((string= (cql-token-text token) "Count")
              (cql-next)
              (let ((argument (fhir-cql-parse-expression)))
                (cql-close (cql-new-node :count token nil argument) (cql-expect ")"))))
             (t (cql-fail token "Unsupported function ~A" (cql-describe token)))))
      ((member (cql-token-kind token) '(:word :symbol))
       (cql-fail token "Unexpected or unsupported expression at ~A" (cql-describe token)))
      (t (cql-fail token "Expected an expression, found ~A" (cql-describe token))))))

(defun fhir-cql-parse-query (source)
  "Parse an alias and the clauses of a query over SOURCE."
  (let ((alias (cql-expect-name "an alias")) (children (list source)) (where nil) (return nil))
    (fhir-cql-unsupported-operator)
    (when (cql-accept "where")
      (setf where t)
      (push (fhir-cql-parse-expression) children))
    (when (cql-accept "return")
      (setf return (cond ((cql-accept "all") :all) ((cql-accept "distinct") :distinct) (t :default)))
      (push (fhir-cql-parse-expression) children)
      (fhir-cql-unsupported-operator))
    (cql-close (apply #'cql-new-node :query alias (list (cql-token-text alias) where return)
                      (reverse children))
               ;; A query without clauses ends with its alias.
               (if (or where return) (cql-node-last (first children)) alias))))

(defun fhir-cql-parse-term ()
  "Parse a primary expression, its property path and an optional query."
  (let* ((start (cql-peek)) (node (fhir-cql-parse-primary))
         (group (and (eq (cql-token-kind start) :symbol) (string= (cql-token-text start) "(")))
         (path (and (not group) (cql-kind-p node :name))))
    ;; The grammar allows a property after a retrieve only with parentheses.
    (unless (and (cql-kind-p node :retrieve) (not group))
      (loop while (cql-accept ".") do
        (let ((token (cql-next)))
          (unless (member (cql-token-kind token) '(:word :identifier))
            (cql-fail token "Expected a property name, found ~A" (cql-describe token)))
          (when (cql-at-p "(")
            (cql-fail token "Unsupported function ~A" (cql-describe token)))
          (setf node (cql-new-node :property token (cql-token-text token) node)
                group nil))))
    ;; A query source is a retrieve, a parenthesized expression or a name with properties.
    (if (and (cql-name-p (cql-peek))
             (or group path (cql-kind-p node :retrieve)))
        (fhir-cql-parse-query node)
        node)))

(defun fhir-cql-parse-expression (&optional (level 0))
  (let ((*cql-depth* (1+ *cql-depth*)))
    (when (> *cql-depth* +cql-max-depth+)
      (cql-fail (cql-peek) "Expression has more than ~D nested levels" +cql-max-depth+))
    (let ((left (fhir-cql-parse-term)))
      (loop
        (let* ((token (cql-peek))
               (operator (and (member (cql-token-kind token) '(:word :symbol))
                              (assoc (cql-token-text token) +cql-operators+ :test #'string=))))
          (cond ((and operator (>= (second operator) level))
                 (cql-next)
                 (setf left (cql-new-node (third operator) token token left
                                          (fhir-cql-parse-expression (1+ (second operator))))))
                ((and (cql-at-p "as") (>= +cql-as-level+ level))
                 (cql-next)
                 (let ((model (cql-expect-name "a FHIR type such as FHIR.Quantity")))
                   (cql-expect ".")
                   (let ((type (cql-next)))
                     (unless (member (cql-token-kind type) '(:word :identifier))
                       (cql-fail type "Expected a type name, found ~A" (cql-describe type)))
                     (setf left (cql-close (cql-new-node :as token (list model type) left) type)))))
                ((and (cql-at-p "is") (>= +cql-as-level+ level))
                 (setf left (cql-parse-null-test left)))
                (t (fhir-cql-unsupported-operator)
                   (return left))))))))

(defun fhir-cql-parse-version ()
  (and (cql-accept "version") (cql-expect-text "a version string")))

(defun fhir-cql-parse-include (library)
  (let* ((path (cql-expect-name "a library name")) (text (cql-token-text path)))
    (when (cql-at-p ".")
      (cql-fail path "Library namespaces are not supported"))
    (when (string= text (cql-library-name library))
      (cql-fail path "Library ~A includes itself" (cql-quote text)))
    (let ((version (if (string= text "FHIRHelpers")
                       (progn (cql-expect-version) +fhir-version+)
                       (fhir-cql-parse-version))))
      (push (list (cql-declare-name library (if (cql-accept "called")
                                                (cql-expect-name "a local library name")
                                                path))
                  text version)
            (fhir-cql-library-includes library)))))

(defun fhir-cql-check-library (library token)
  "Return the local name in TOKEN, which must name an included library."
  (let ((name (cql-token-text token)))
    (unless (fhir-cql-entry name (fhir-cql-library-includes library))
      (cql-fail token "Unknown library ~A" (cql-describe token)))
    name))

(defun fhir-cql-system (library qualifier token)
  "Return the ELM reference to a code system."
  (cond (qualifier
         (cql-object "name" (cql-token-text token)
                     "libraryName" (fhir-cql-check-library library qualifier)))
        ((fhir-cql-entry (cql-token-text token) (cql-library-systems library))
         (cql-object "name" (cql-token-text token)))
        (t (cql-fail token "Unknown code system ~A" (cql-describe token)))))

(defun fhir-cql-parse-code-definition (library)
  (let ((name (cql-expect-name "a code name")))
    (cql-expect ":")
    (let ((code (cql-expect-text "a code string")))
      (cql-expect "from")
      (multiple-value-bind (qualifier system) (fhir-cql-parse-name "a code system name")
        (let ((system (fhir-cql-system library qualifier system))
              (display (and (cql-accept "display") (cql-expect-text "a display string"))))
          (push (list (cql-declare-name library name) code display system)
                (fhir-cql-library-codes library)))))))

(defun fhir-cql-parse-definition (library start)
  (when (>= (length (cql-library-definitions library)) +cql-max-definitions+)
    (cql-fail start "Library has more than ~D definitions" +cql-max-definitions+))
  (when (or (cql-at-p "function") (cql-at-p "fluent"))
    (cql-fail (cql-peek) "Function definitions are not supported"))
  (let ((name (cql-expect-name "a definition name")))
    (cql-declare-name library name)
    (cql-expect ":")
    (push (make-cql-definition :name (cql-token-text name) :token name
                               :node (fhir-cql-parse-expression))
          (cql-library-definitions library))))

(defun fhir-cql-parse-library ()
  (let ((library (make-fhir-cql-library)) (statements nil))
    (dolist (name '("System" "Patient"))
      (setf (gethash name (cql-library-names library)) t))
    (cql-expect "library")
    (setf (cql-library-name library) (cql-token-text (cql-expect-name "a library name")))
    (setf (cql-library-version library) (fhir-cql-parse-version))
    (loop until (eq (cql-token-kind (cql-peek)) :end) do
      (let ((start (cql-next)))
        (labels
            ((is (text)
               (and (eq (cql-token-kind start) :word) (string= (cql-token-text start) text)))
             (early ()
               (when statements
                 (cql-fail start "Put ~A before the context and the definitions"
                           (cql-describe start))))
             (declaration (name-description uri-description)
               (let ((name (cql-expect-name name-description)))
                 (cql-expect ":")
                 (let ((uri (cql-expect-text uri-description)))
                   (list (cql-declare-name library name) uri (fhir-cql-parse-version))))))
          (cond
            ((is "using") (early) (cql-parse-using library start))
            ((is "include") (early) (fhir-cql-parse-include library))
            ((is "codesystem")
             (early)
             (push (declaration "a code system name" "a code system URI")
                   (cql-library-systems library)))
            ((is "valueset")
             (early)
             (push (declaration "a value set name" "a value set URI")
                   (fhir-cql-library-value-sets library)))
            ((is "code") (early) (fhir-cql-parse-code-definition library))
            ((is "context")
             (let ((name (cql-expect-name "Patient")))
               (unless (string= (cql-token-text name) "Patient")
                 (cql-fail name "Unsupported context ~A, expected Patient" (cql-describe name)))
               (unless (cql-library-using library)
                 (cql-fail start "Declare using FHIR version '~A' before the context" +fhir-version+))
               (when (cql-library-context library)
                 (cql-fail start "The Patient context is already declared"))
               (setf statements t (cql-library-context library) t)))
            ((is "define")
             (unless (cql-library-context library)
               (cql-fail start "Declare context Patient before the definitions"))
             (fhir-cql-parse-definition library start))
            ((some #'is '("concept" "parameter" "public" "private"))
             (cql-fail start "Unsupported declaration ~A" (cql-describe start)))
            (t (cql-fail start "Expected a declaration, found ~A" (cql-describe start)))))))
    (unless (cql-library-using library)
      (cql-fail (cql-peek) "Declare using FHIR version '~A'" +fhir-version+))
    (setf (cql-library-definitions library) (nreverse (cql-library-definitions library))
          (cql-library-systems library) (nreverse (cql-library-systems library))
          (fhir-cql-library-includes library) (nreverse (fhir-cql-library-includes library))
          (fhir-cql-library-value-sets library) (nreverse (fhir-cql-library-value-sets library))
          (fhir-cql-library-codes library) (nreverse (fhir-cql-library-codes library)))
    library))

;;; Compiler

(defvar *fhir-cql-aliases* nil "Query aliases in scope, as (name . type) pairs.")

(defun fhir-cql-elm-type (type)
  "The qualified name of a System or FHIR type."
  (if (stringp type)
      (format nil "{~A}~A" +fhir-uri+ type)
      (format nil "{urn:hl7-org:elm-types:r1}~A" (fhir-cql-type-name type))))

(defun fhir-cql-convert (node elm type)
  "Convert a FHIR value to its System type with FHIRHelpers. Keep other types."
  (multiple-value-bind (function system) (fhir-cql-conversion type)
    (if (null function)
        (values elm type)
        (let ((helpers (find "FHIRHelpers" (fhir-cql-library-includes *cql-library*)
                             :key #'second :test #'string=)))
          (unless helpers
            (cql-fail node "Include FHIRHelpers version '~A' to convert ~A" +fhir-version+
                      (fhir-cql-type-name type)))
          (cql-count-nodes node 1)
          (values (cql-object "type" "FunctionRef" "libraryName" (first helpers) "name" function
                              "operand" (vector elm))
                  system)))))

(defun fhir-cql-operand (node elm type expected)
  "Give ELM the System type EXPECTED."
  (if (eq type :null)
      (cql-operand node elm type expected)
      (multiple-value-bind (elm type) (fhir-cql-convert node elm type)
        (unless (member type (list expected :unknown))
          (cql-fail node "Expected ~A, found ~A" (cql-type-name expected) (fhir-cql-type-name type)))
        elm)))

(defun fhir-cql-boolean (node)
  (multiple-value-bind (elm type) (fhir-cql-expression node)
    (fhir-cql-operand node elm type :boolean)))

;;; Names and properties

(defun fhir-cql-alias (node)
  (and (cql-kind-p node :name) (assoc (cql-node-value node) *fhir-cql-aliases* :test #'string=)))

(defun fhir-cql-reference (node)
  (let* ((name (cql-node-value node)) (library *cql-library*)
         (alias (fhir-cql-alias node))
         (definition (find name (cql-library-definitions library)
                           :key #'cql-definition-name :test #'string=)))
    (cond
      (alias (values (cql-object "type" "AliasRef" "name" name) (cdr alias)))
      ((string= name "Patient")
       (values (cql-object "type" "ExpressionRef" "name" name) "Patient"))
      ((fhir-cql-entry name (fhir-cql-library-codes library))
       (values (cql-object "type" "CodeRef" "name" name) :code))
      ((null definition)
       (cql-fail node (if (gethash name (cql-library-names library))
                          "~A is not an expression definition"
                          "Unknown name ~A")
                 (cql-quote name)))
      ((eq (cql-definition-state definition) :active)
       (cql-fail node "Circular reference to ~A" (cql-quote name)))
      (t (fhir-cql-compile-definition definition)
         (cql-count-nodes node (cql-definition-size definition))
         (values (cql-object "type" "ExpressionRef" "name" name)
                 (cql-definition-type definition))))))

(defun fhir-cql-element-type (node type name)
  "Return the type of the element NAME of one value of TYPE."
  (labels
      ((combine (types)
         (cond ((notany (lambda (type) (fhir-cql-kind-p type :list)) types) (fhir-cql-any types))
               ((every (lambda (type) (fhir-cql-kind-p type :list)) types)
                (list :list (fhir-cql-any (mapcar #'second types))))
               (t (cql-fail node "~A may be one value or a list in this expression of unknown type. Retrieve the resource in this library"
                            (cql-quote name)))))
       (look (type)
         (cond ((fhir-cql-kind-p type :choice)
                (cql-fail node "Cast the choice element before reading ~A, as in (O.value as FHIR.Quantity).value"
                          (cql-quote name)))
               ((fhir-cql-kind-p type :any) (combine (remove nil (mapcar #'look (rest type)))))
               ((eq type :unknown) (combine (gethash name *fhir-cql-elements*)))
               ((stringp type)
                (loop for base = type then (first (gethash base *fhir-cql-types*))
                      while base
                      thereis (cdr (assoc name (rest (gethash base *fhir-cql-types*))
                                          :test #'string=)))))))
    (or (look type)
        (if (and (stringp type) (nth-value 1 (gethash type *fhir-cql-code-paths*))
                 (null (rest (gethash type *fhir-cql-types*))))
            (cql-fail node "Unsupported property ~A. Only properties common to all resources are available for FHIR.~A"
                      (cql-quote name) type)
            (cql-fail node "Unknown or unsupported property ~A of ~A" (cql-quote name)
                      (fhir-cql-type-name type))))))

(defun fhir-cql-traverse (node list type)
  "Read a property of every element of LIST and drop nulls, as CQL path traversal does."
  (cql-count-nodes node 4)
  (let ((path (cql-node-value node)))
    (flet ((element ()
             (cql-object "type" "Property" "path" path
                         "source" (cql-object "type" "AliasRef" "name" "$this"))))
      (let ((result (fhir-cql-element-type node type path))
            (query (cql-object
                    "type" "Query"
                    "source" (vector (cql-object "alias" "$this" "expression" list))
                    "let" #() "relationship" #()
                    "where" (cql-unary "Not" (cql-unary "IsNull" (element)))
                    "return" (cql-object "distinct" 'yason:false "expression" (element)))))
        (if (fhir-cql-kind-p result :list)
            (values (cql-unary "Flatten" query) result)
            (values query (list :list result)))))))

(defun fhir-cql-property (node)
  (let* ((source (cql-left node)) (name (cql-node-value node)) (alias (fhir-cql-alias source)))
    (cond
      ((and (cql-kind-p source :name) (not alias)
            (fhir-cql-entry (cql-node-value source) (fhir-cql-library-includes *cql-library*)))
       (values (cql-object "type" "ExpressionRef" "name" name "libraryName" (cql-node-value source))
               :unknown))
      ((and alias (not (fhir-cql-kind-p (cdr alias) :list)))
       (values (cql-object "type" "Property" "path" name "scope" (car alias))
               (fhir-cql-element-type node (cdr alias) name)))
      (t (multiple-value-bind (elm type) (fhir-cql-expression source)
           (cond ((eq type :unknown)
                  ;; It may be a list, which needs a query.
                  (cql-fail node "Read ~A through a query alias, because the type of the included expression is unknown"
                            (cql-quote name)))
                 ((fhir-cql-kind-p type :list) (fhir-cql-traverse node elm (second type)))
                 (t (values (cql-object "type" "Property" "path" name "source" elm)
                            (fhir-cql-element-type node type name)))))))))

(defun fhir-cql-cast (node)
  (multiple-value-bind (operand type) (fhir-cql-expression (cql-left node))
    (destructuring-bind (model target) (cql-node-value node)
      (unless (string= (cql-token-text model) "FHIR")
        (cql-fail model "Unknown data model ~A" (cql-describe model)))
      (let ((name (cql-token-text target)))
        (unless (some (lambda (type)
                        (and (fhir-cql-kind-p type :choice)
                             (member name (rest type) :test #'equal)))
                      (if (fhir-cql-kind-p type :any) (rest type) (list type)))
          (cql-fail target "Unsupported cast from ~A to FHIR type ~A"
                    (fhir-cql-type-name type) (cql-quote name)))
        (values (cql-object "type" "As" "strict" 'yason:false "operand" operand
                            "asTypeSpecifier" (cql-object "type" "NamedTypeSpecifier"
                                                          "name" (fhir-cql-elm-type name)))
                name)))))

;;; Terminology

(defun fhir-cql-value-set (qualifier token)
  "Return the fields of a reference to a value set. CQL 1.5 preserves its identity."
  (let ((name (cql-token-text token)))
    (cond (qualifier
           (list "name" name "libraryName" (fhir-cql-check-library *cql-library* qualifier)
                 "preserve" 'yason:true))
          ((fhir-cql-entry name (fhir-cql-library-value-sets *cql-library*))
           (list "name" name "preserve" 'yason:true))
          (t (cql-fail token "Expected a value set, found ~A" (cql-describe token))))))

(defun fhir-cql-retrieve-codes (node comparator terminology)
  "Return the ELM comparator and codes of a retrieve."
  (destructuring-bind (kind . details) terminology
    (let* ((symbol (and comparator (cql-token-text comparator)))
           (code
             (if (eq kind :code)
                 (destructuring-bind (code qualifier system display) details
                   (let ((elm (cql-object "type" "Code" "code" code
                                          "system" (fhir-cql-system *cql-library* qualifier system))))
                     (when display (setf (gethash "display" elm) display))
                     elm))
                 (destructuring-bind (qualifier name) details
                   (cond
                     ;; Without a comparator, a name from another library is a value set.
                     (qualifier
                      (let ((library (fhir-cql-check-library *cql-library* qualifier)))
                        (when (member symbol '("~" "=") :test #'equal)
                          (cql-object "type" "CodeRef" "name" (cql-token-text name)
                                      "libraryName" library))))
                     ((fhir-cql-entry (cql-token-text name) (fhir-cql-library-codes *cql-library*))
                      (cql-object "type" "CodeRef" "name" (cql-token-text name))))))))
      (cond ((null code)
             (let ((fields (apply #'fhir-cql-value-set details)))
               (when (member symbol '("~" "=") :test #'equal)
                 (cql-fail comparator "Use 'in' with a value set"))
               (values "in" (apply #'cql-object "type" "ValueSetRef" fields))))
            ((equal symbol "in")
             (cql-fail comparator "Expected a value set after 'in'. Use '~~' with a code"))
            (t (cql-count-nodes node 1)
               (values (or symbol "~") (cql-unary "ToList" code)))))))

(defun fhir-cql-codeable-p (type)
  "Can a retrieve filter on an element of TYPE by code?"
  (cond ((fhir-cql-kind-p type :list) (fhir-cql-codeable-p (second type)))
        ((fhir-cql-kind-p type :choice) (some #'fhir-cql-codeable-p (rest type)))
        (t (member (nth-value 1 (fhir-cql-conversion type)) '(:concept :code :string)))))

(defun fhir-cql-retrieve (node)
  (destructuring-bind (resource path comparator terminology) (cql-node-value node)
    (let ((type (cql-token-text resource)))
      (multiple-value-bind (primary known) (gethash type *fhir-cql-code-paths*)
        (unless known
          (cql-fail resource "Unknown FHIR resource type ~A" (cql-describe resource)))
        (let ((elm (cql-object "type" "Retrieve" "dataType" (fhir-cql-elm-type type)
                               "templateId" (format nil "~A/StructureDefinition/~A" +fhir-uri+ type)
                               "include" #() "codeFilter" #() "dateFilter" #() "otherFilter" #())))
          (when terminology
            (cond
              (path
               (let ((element (fhir-cql-element-type
                               (cql-new-node :property path (cql-token-text path))
                               type (cql-token-text path))))
                 (unless (fhir-cql-codeable-p element)
                   (cql-fail path "Property ~A of ~A has no codes" (cql-describe path) type))))
              ((null primary)
               (cql-fail node "~A has no default code property. Name one, as in [~A: property in \"Value set\"]"
                         type type))
              ;; CQFramework also follows medication references with a join here.
              ((string= primary "medication")
               (cql-fail node "A default code filter on ~A has to follow Medication references, which is not supported. Use [~A: medication in \"Value set\"] for inline codes"
                         type type)))
            (multiple-value-bind (comparator codes)
                (fhir-cql-retrieve-codes node comparator terminology)
              (setf (gethash "codeProperty" elm) (if path (cql-token-text path) primary)
                    (gethash "codeComparator" elm) comparator
                    (gethash "codes" elm) codes)))
          (values elm (list :list type)))))))

(defun fhir-cql-in-value-set (node qualifier name)
  (let ((left (cql-left node))
        (value-set (apply #'cql-object (fhir-cql-value-set qualifier name))))
    (multiple-value-bind (elm type) (fhir-cql-expression left)
      (flet ((code (elm type)
               (multiple-value-bind (elm system) (fhir-cql-convert left elm type)
                 (unless (member system '(:code :concept :string))
                   (cql-fail left "Expected a code, concept or String before 'in' ~A, found ~A"
                             (cql-describe name) (fhir-cql-type-name type)))
                 elm)))
        (cond
          ((not (fhir-cql-kind-p type :list))
           (cql-object "type" "InValueSet" "valueset" value-set
                       "code" (if (eq type :null)
                                  (cql-operand left elm type :string)
                                  (code elm type))))
          (t
           (let* ((item (cql-object "type" "AliasRef" "name" "X"))
                  (converted (code item (second type))))
             (cql-object
              "type" "AnyInValueSet" "valueset" value-set
              "codes" (if (eq converted item)
                          elm
                          (cql-object
                           "type" "Query"
                           "source" (vector (cql-object "alias" "X" "expression" elm))
                           "let" #() "relationship" #()
                           "return" (cql-object "distinct" 'yason:false
                                                "expression" converted)))))))))))

(defun fhir-cql-name-token (node)
  "Return the name of NODE as a token. Its own tokens may be parentheses."
  (make-cql-token :kind :identifier :text (cql-node-value node)
                  :line (cql-node-line node) :column (cql-node-column node)))

(defun fhir-cql-in (node)
  (let ((left (cql-left node)) (right (cql-right node)))
    (cond
      ((cql-kind-p right :interval)
       (multiple-value-bind (elm type) (fhir-cql-expression left)
         (cql-binary "In" (fhir-cql-operand left elm type :datetime)
                     (cql-locate (cql-interval right) right))))
      ((string/= (cql-token-text (cql-node-value node)) "in")
       (cql-fail right "Expected Interval[start, end]"))
      ((and (cql-kind-p right :name) (not (fhir-cql-alias right)))
       (fhir-cql-in-value-set node nil (fhir-cql-name-token right)))
      ((and (cql-kind-p right :property) (cql-kind-p (cql-left right) :name)
            (not (fhir-cql-alias (cql-left right)))
            (fhir-cql-entry (cql-node-value (cql-left right))
                            (fhir-cql-library-includes *cql-library*)))
       (fhir-cql-in-value-set node (fhir-cql-name-token (cql-left right))
                              (fhir-cql-name-token right)))
      (t (cql-fail right "Expected a value set or Interval[start, end]")))))

;;; Operators

(defparameter +fhir-cql-scalars+ '(:boolean :integer :decimal :string :datetime :date :time))

(defun fhir-cql-decimal (node elm)
  "Convert an Integer to Decimal. A literal becomes a Decimal literal, as in COMPILE-CQL."
  (if (cql-kind-p node :integer)
      (cql-locate (cql-decimal node) node)
      (progn (cql-count-nodes node 1)
             (cql-unary "ToDecimal" elm))))

(defun fhir-cql-comparison (node)
  (let* ((left (cql-left node)) (right (cql-right node))
         (equality (cql-kind-p node :equal :not-equal)))
    (multiple-value-bind (left-elm left-type) (fhir-cql-expression left)
      (multiple-value-bind (right-elm right-type) (fhir-cql-expression right)
        (flet ((check (place type)
                 (unless (or (member type +fhir-cql-scalars+)
                             (eq type :unknown)
                             (and equality (stringp type)))
                   (cql-fail place "~A does not support ~A"
                             (cql-quote (cql-token-text (cql-node-value node)))
                             (fhir-cql-type-name type)))))
          (when (and (eq left-type :null) (eq right-type :null))
            (cql-fail node "Comparison of null with null is ambiguous. Use is null"))
          ;; Two FHIR values of one type compare without a conversion.
          (unless (and equality (stringp left-type)
                       (member right-type (list left-type :null) :test #'equal))
            (unless (and equality (stringp right-type) (eq left-type :null))
              (setf (values left-elm left-type) (fhir-cql-convert left left-elm left-type)
                    (values right-elm right-type) (fhir-cql-convert right right-elm right-type))))
          (cond ((and (eq left-type :integer) (eq right-type :decimal))
                 (setf left-elm (fhir-cql-decimal left left-elm) left-type :decimal))
                ((and (eq left-type :decimal) (eq right-type :integer))
                 (setf right-elm (fhir-cql-decimal right right-elm) right-type :decimal)))
          (flet ((null-as (place elm type)
                   (when (eq type :unknown)
                     (cql-fail place "Comparison of null with an expression of unknown type is not supported. Use is null"))
                   (check place type)
                   (cql-count-nodes node 1)
                   (cql-object "type" "As" "operand" elm "asType" (fhir-cql-elm-type type))))
            (cond ((eq left-type :null) (setf left-elm (null-as right left-elm right-type)))
                  ((eq right-type :null) (setf right-elm (null-as left right-elm left-type)))
                  (t (check left left-type)
                     (check right right-type)
                     (unless (or (equal left-type right-type)
                                 (and (eq left-type :unknown) (keywordp right-type))
                                 (and (eq right-type :unknown) (keywordp left-type)))
                       (cql-fail right "Expected ~A, found ~A" (fhir-cql-type-name left-type)
                                 (fhir-cql-type-name right-type)))))))
        (let ((elm (cql-binary (ecase (cql-node-kind node)
                                 ((:equal :not-equal) "Equal")
                                 (:less "Less") (:at-most "LessOrEqual")
                                 (:greater "Greater") (:at-least "GreaterOrEqual"))
                               left-elm right-elm)))
          (if (cql-kind-p node :not-equal) (cql-negate node elm) elm))))))

(defun fhir-cql-list (node)
  "Compile the operand of exists or Count."
  (multiple-value-bind (elm type) (fhir-cql-expression node)
    (unless (or (fhir-cql-kind-p type :list) (eq type :unknown))
      (cql-fail node "Expected a list, found ~A" (fhir-cql-type-name type)))
    elm))

(defun fhir-cql-query (node)
  (destructuring-bind (alias where return) (cql-node-value node)
    (let* ((children (cql-node-children node)) (source (first children)) (result nil))
      (multiple-value-bind (source-elm source-type) (fhir-cql-expression source)
        (when (eq source-type :null)
          (cql-fail source "A query needs a source of known type, found null"))
        (let* ((list (fhir-cql-kind-p source-type :list))
               (*fhir-cql-aliases*
                 (acons alias (if list (second source-type) source-type) *fhir-cql-aliases*))
               (elm (cql-object "type" "Query"
                                "source" (vector (cql-object "alias" alias "expression" source-elm))
                                "let" #() "relationship" #())))
          (setf result source-type)
          (when where
            (let ((condition (second children)))
              (multiple-value-bind (where-elm type) (fhir-cql-expression condition)
                ;; CQL converts neither null nor FHIR.boolean here.
                (unless (member type '(:boolean :unknown))
                  (cql-fail condition "Expected a Boolean condition, found ~A~:[~;. Add .value~]"
                            (fhir-cql-type-name type) (equal type "boolean")))
                (setf (gethash "where" elm) where-elm))))
          (when return
            (multiple-value-bind (return-elm type) (fhir-cql-expression (first (last children)))
              (let ((clause (cql-object "expression" return-elm)))
                ;; A plain return has no flag in ELM. The default is distinct.
                (unless (eq return :default)
                  (setf (gethash "distinct" clause)
                        (if (eq return :distinct) 'yason:true 'yason:false)))
                (setf (gethash "return" elm) clause
                      result (cond (list (list :list type))
                                   ((eq source-type :unknown) :unknown)
                                   (t type))))))
          (values elm result))))))

(defun fhir-cql-node (node)
  "Compile an expression without its locator. Return ELM and type."
  (let ((left (cql-left node)) (right (cql-right node)))
    (ecase (cql-node-kind node)
      (:null (values (cql-object "type" "Null") :null))
      (:boolean (values (cql-literal "Boolean" (cql-node-value node)) :boolean))
      (:string (values (cql-literal "String" (cql-node-value node)) :string))
      (:integer (values (cql-integer node) :integer))
      (:decimal (values (cql-decimal node) :decimal))
      (:datetime (values (cql-datetime node) :datetime))
      (:name (fhir-cql-reference node))
      (:property (fhir-cql-property node))
      (:as (fhir-cql-cast node))
      (:retrieve (fhir-cql-retrieve node))
      (:query (fhir-cql-query node))
      (:in (values (fhir-cql-in node) :boolean))
      (:and (values (cql-binary "And" (fhir-cql-boolean left) (fhir-cql-boolean right)) :boolean))
      (:or (values (cql-binary "Or" (fhir-cql-boolean left) (fhir-cql-boolean right)) :boolean))
      (:not (values (cql-unary "Not" (fhir-cql-boolean left)) :boolean))
      ((:is-null :is-not-null)
       (let ((elm (cql-unary "IsNull" (values (fhir-cql-expression left)))))
         (values (if (cql-kind-p node :is-null) elm (cql-negate node elm)) :boolean)))
      ((:equal :not-equal :less :at-most :greater :at-least)
       (values (fhir-cql-comparison node) :boolean))
      (:exists (values (cql-unary "Exists" (fhir-cql-list left)) :boolean))
      (:count (values (cql-object "type" "Count" "source" (fhir-cql-list left)) :integer))
      (:interval (cql-fail node "Intervals are supported only after 'in' or 'during'")))))

(defun fhir-cql-expression (node)
  "Compile an expression with its locator. Return ELM and type."
  (cql-count-nodes node 1)
  (multiple-value-bind (elm type) (fhir-cql-node node)
    (values (cql-locate elm node) type)))

(defun fhir-cql-compile-definition (definition)
  (when (eq (cql-definition-state definition) :new)
    (setf (cql-definition-state definition) :active)
    ;; The aliases at a reference are not visible in the definition.
    (let ((*cql-size* 0) (*fhir-cql-aliases* nil))
      (multiple-value-bind (elm type) (fhir-cql-expression (cql-definition-node definition))
        (setf (cql-definition-elm definition) elm
              (cql-definition-type definition) type
              (cql-definition-size definition) *cql-size*
              (cql-definition-state definition) :done)))))

(defun fhir-cql-declaration (key name &rest fields)
  "Make a declaration. Leave out fields without a value."
  (let ((object (cql-object key name)))
    (loop for (field value) on fields by #'cddr
          when value do (setf (gethash field object) value))
    object))

(defun fhir-cql-library-elm (library)
  (let* ((*cql-library* library)
         (elm (cql-object
               "annotation" (vector (cql-object "type" "CqlToElmInfo"
                                                "translatorVersion" "CQLbase"
                                                "translatorOptions" ""
                                                "signatureLevel" "None"))
               "identifier" (fhir-cql-declaration "id" (cql-library-name library)
                                                  "version" (cql-library-version library))
               "schemaIdentifier" (cql-object "id" "urn:hl7-org:elm" "version" "r1")
               "usings" (cql-section
                         (list (cql-object "localIdentifier" "System"
                                           "uri" "urn:hl7-org:elm-types:r1")
                               (cql-object "localIdentifier" "FHIR" "uri" +fhir-uri+
                                           "version" +fhir-version+))))))
    (flet ((section (name definitions)
             (when definitions (setf (gethash name elm) (cql-section definitions)))))
      (section "includes"
               (loop for (name path version) in (fhir-cql-library-includes library)
                     collect (fhir-cql-declaration "localIdentifier" name
                                                   "path" path "version" version)))
      (loop for (key entries) in (list (list "codeSystems" (cql-library-systems library))
                                       (list "valueSets" (fhir-cql-library-value-sets library)))
            do (section key (loop for (name uri version) in entries
                                  collect (fhir-cql-declaration "name" name "id" uri "version" version
                                                                "accessLevel" "Public"))))
      (section "codes"
               (loop for (name code display system) in (fhir-cql-library-codes library)
                     collect (fhir-cql-declaration "name" name "id" code "display" display
                                                   "accessLevel" "Public" "codeSystem" system)))
      (mapc #'fhir-cql-compile-definition (cql-library-definitions library))
      ;; A library with declarations only has neither a context nor statements.
      (when (cql-library-context library)
        (section "contexts" (list (cql-object "name" "Patient")))
        (section "statements"
                 (cons (cql-object
                        "name" "Patient" "context" "Patient"
                        "expression"
                        (cql-unary "SingletonFrom"
                                   (cql-object
                                    "type" "Retrieve" "dataType" (fhir-cql-elm-type "Patient")
                                    "templateId" (format nil "~A/StructureDefinition/Patient" +fhir-uri+)
                                    "include" #() "codeFilter" #() "dateFilter" #() "otherFilter" #())))
                       (loop for definition in (cql-library-definitions library)
                             collect (cql-object "name" (cql-definition-name definition)
                                                 "context" "Patient" "accessLevel" "Public"
                                                 "expression" (cql-definition-elm definition)))))))
    (cql-object "library" elm)))

(defun compile-fhir-cql (source)
  "Translate an extended FHIR CQL library in the string SOURCE to an ELM document.
Included libraries are referenced by name and version without being read. Signal
CQL-ERROR for source that is invalid, too large or outside the supported subset."
  (unless (stringp source)
    (cql-fail-at 1 1 "CQL source must be a string"))
  (when (> (length source) +cql-max-characters+)
    (cql-fail-at 1 1 "Source has more than ~D characters" +cql-max-characters+))
  (let ((*cql-tokens* (cql-tokenize source)) (*cql-position* 0) (*cql-depth* 0)
        (*fhir-cql-aliases* nil))
    (fhir-cql-library-elm (fhir-cql-parse-library))))
