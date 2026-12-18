(in-package #:cqlbase)

;;; Translate a QI-Core 6.0.0 measure library to ELM.
;;;
;;; The lexer, tree nodes and diagnostics come from cql.lisp. This file adds the
;;; QI-Core grammar, types and implicit conversions, and emits the ELM that
;;; CQFramework 3.29.0 produces, with source locators. It omits local IDs, result
;;; types, signatures and narrative annotations.
;;;
;;; Included libraries are not read here. The tables below hold the signatures of
;;; the pinned versions, so a misspelled or mistyped reference is a source error.
;;; The caller must supply the ELM of those versions for execution.
;;; CQL outside the subset is an error. Load this file after cql.lisp.

(defparameter +qicore-version+ "6.0.0")
(defparameter +qicore-profiles+ "http://hl7.org/fhir/us/qicore/StructureDefinition/")
(defparameter +us-core-profiles+ "http://hl7.org/fhir/us/core/StructureDefinition/")

;;; Types
;;;
;;; (:system NAME), (:fhir NAME), (:profile NAME), (:interval TYPE), (:list TYPE),
;;; (:choice TYPE...) and (:tuple). Two profiles of one resource are different
;;; types in CQL, although ELM shows the name of the resource for both.

(defparameter +qicore-date-time+ '(:system "DateTime"))
(defparameter +qicore-period+ '(:interval (:system "DateTime")))
(defparameter +qicore-boolean+ '(:system "Boolean"))
(defparameter +qicore-condition+
  '(:choice (:profile "ConditionProblemsHealthConcerns") (:profile "ConditionEncounterDiagnosis")))
(defparameter +qicore-moment+
  '(:choice (:system "DateTime") (:system "Quantity") (:interval (:system "DateTime"))
    (:interval (:system "Quantity"))))

(defparameter +qicore-choices+
  '((:timed (:system "DateTime") (:interval (:system "DateTime")) (:fhir "Timing")
     (:system "DateTime"))              ; dateTime and instant
    (:period (:system "DateTime") (:interval (:system "DateTime")))
    (:performed (:system "DateTime") (:interval (:system "DateTime")) (:system "String")
     (:system "Quantity") (:interval (:system "Quantity")))
    (:result (:system "Quantity") (:system "Concept") (:system "String") (:system "Boolean")
     (:system "Integer") (:interval (:system "Quantity")) (:system "Ratio") (:system "Time")
     (:system "DateTime") (:interval (:system "DateTime")))
    (:sampled (:system "Quantity") (:system "Concept") (:system "String") (:system "Boolean")
     (:system "Integer") (:interval (:system "Quantity")) (:system "Ratio")
     (:fhir "SampledData") (:system "Time") (:system "DateTime")
     (:interval (:system "DateTime"))))
  "Choice elements in the order of the QICore 6.0.0 model information.")

;; (name resource profile code-path (element choice)...), from the same model.
;; The code path is NIL where the element holds a code or a reference. Its filter
;; needs a join with the referenced resource, which is not supported.
(defparameter +qicore-resources+
  (let ((timed "effective"))
    `(("ConditionEncounterDiagnosis" "Condition" "qicore-condition-encounter-diagnosis" "code")
      ("ConditionProblemsHealthConcerns" "Condition" "qicore-condition-problems-health-concerns" "code")
      ("Coverage" "Coverage" "qicore-coverage" "type")
      ("DeviceRequest" "DeviceRequest" "qicore-devicerequest" nil)
      ("Encounter" "Encounter" "qicore-encounter" "type")
      ("Immunization" "Immunization" "qicore-immunization" "vaccineCode")
      ("LaboratoryResultObservation" "Observation" "qicore-observation-lab" "code"
       (,timed :timed) ("value" :result))
      ("MedicationDispense" "MedicationDispense" "qicore-medicationdispense" nil)
      ("MedicationRequest" "MedicationRequest" "qicore-medicationrequest" nil)
      ("ObservationClinicalResult" "Observation" "qicore-observation-clinical-result" "code"
       (,timed :timed) ("value" :result))
      ("ObservationScreeningAssessment" "Observation" "qicore-observation-screening-assessment" "code"
       (,timed :timed) ("value" :result))
      ("Procedure" "Procedure" "qicore-procedure" "code" ("performed" :performed))
      ("ServiceRequest" "ServiceRequest" "qicore-servicerequest" "code")
      ("SimpleObservation" "Observation" "qicore-simple-observation" "code"
       (,timed :timed) ("value" :sampled))
      ("USCoreBloodPressureProfile" "Observation" "us-core-blood-pressure" "code"
       (,timed :period) ("value" :sampled))
      ("USCoreBMIProfile" "Observation" "us-core-bmi" "code" (,timed :period))
      ("USCoreBodyHeightProfile" "Observation" "us-core-body-height" "code" (,timed :period))
      ("USCoreBodyWeightProfile" "Observation" "us-core-body-weight" "code" (,timed :period)))))

;;; Public interface of the included libraries: (path version definitions fluent
;;; functions). A function is (name operand result) and takes one operand.
(defparameter +qicore-libraries+
  (flet ((filters (&rest entries)
           ;; Status functions keep the type of the list that they filter.
           (loop for (profile . names) in entries
                 for type = `(:list (:profile ,profile))
                 nconc (loop for name in names collect (list name type type))))
         (booleans (&rest names)
           (loop for name in names collect (list name +qicore-boolean+))))
    (let ((conditions `(:list ,+qicore-condition+))
          (interval-choice (append +qicore-moment+ '((:fhir "Timing")))))
      `(("FHIRHelpers" "4.4.000" () ())
        ("SupplementalDataElements" "5.1.000"
         (("SDE Ethnicity" (:tuple)) ("SDE Payer" (:list (:tuple)))
          ("SDE Race" (:tuple)) ("SDE Sex" (:system "Code")))
         ())
        ("Hospice" "6.18.000" ,(booleans "Has Hospice Services") ())
        ("PalliativeCare" "1.18.000"
         ,(booleans "Has Palliative Care in the Measurement Period") ())
        ("AdultOutpatientEncounters" "4.19.000"
         (("Qualifying Encounters" (:list (:profile "Encounter")))) ())
        ("AdvancedIllnessandFrailty" "1.27.000"
         ,(booleans
           "Has Criteria Indicating Frailty"
           "Has Advanced Illness in Year Before or During Measurement Period"
           "Has Dementia Medications in Year Before or During Measurement Period"
           "Is Age 66 or Older with Advanced Illness and Frailty"
           "Is Age 66 to 80 with Advanced Illness and Frailty or Is Age 81 or Older with Frailty"
           "Is Age 66 or Older Living Long Term in a Nursing Home")
         ())
        ("Status" "1.15.000" ()
         (("verified" ,conditions ,conditions)
          ,@(filters
             '("ObservationScreeningAssessment" "isAssessmentPerformed")
             '("DeviceRequest" "isDeviceOrderPersonalUseDevices")
             '("ServiceRequest" "isDiagnosticStudyOrder" "isInterventionOrder" "isLaboratoryTestOrder")
             '("ObservationClinicalResult" "isDiagnosticStudyPerformed" "isPhysicalExamPerformed")
             '("Encounter" "isEncounterPerformed")
             '("Immunization" "isImmunizationAdministered")
             '("Procedure" "isInterventionPerformed" "isProcedurePerformed")
             '("LaboratoryResultObservation" "isLaboratoryTestPerformed")
             '("MedicationRequest" "isMedicationActive" "isMedicationOrder")
             '("MedicationDispense" "isMedicationDispensed")
             '("USCoreBloodPressureProfile" "isObservationBP")
             '("USCoreBodyHeightProfile" "isObservationBodyHeight")
             '("USCoreBodyWeightProfile" "isObservationBodyWeight")
             '("USCoreBMIProfile" "isObservationBMI")
             '("SimpleObservation" "isSymptom"))))
        ("QICoreCommon" "4.0.000" ()
         (,@(loop for name in '("isActive" "isProblemListItem" "isEncounterDiagnosis" "isHealthConcern")
                  collect (list name +qicore-condition+ +qicore-boolean+))
          ("abatementInterval" ,+qicore-condition+ ,+qicore-period+)
          ("prevalenceInterval" ,+qicore-condition+ ,+qicore-period+)
          ("toInterval" ,interval-choice ,+qicore-period+)
          ("latest" ,+qicore-moment+ ,+qicore-date-time+)
          ("earliest" ,+qicore-moment+ ,+qicore-date-time+)
          ("hasStart" ,+qicore-period+ ,+qicore-boolean+)
          ("hasEnd" ,+qicore-period+ ,+qicore-boolean+)))))))

(defun qicore-resource (name)
  (assoc name +qicore-resources+ :test #'string=))

(defun qicore-same-type-p (left right)
  "Are the types equal? The order of alternatives in a choice is irrelevant."
  (and (eq (first left) (first right))
       (case (first left)
         (:choice (null (set-exclusive-or (rest left) (rest right) :test #'qicore-same-type-p)))
         ((:list :interval) (qicore-same-type-p (second left) (second right)))
         (t (equal left right)))))

(defun qicore-type-name (type)
  (ecase (first type)
    ((:system :profile) (second type))
    (:fhir (format nil "FHIR.~A" (second type)))
    (:interval (format nil "Interval<~A>" (qicore-type-name (second type))))
    (:list (format nil "List<~A>" (qicore-type-name (second type))))
    (:choice (format nil "Choice<~{~A~^, ~}>" (mapcar #'qicore-type-name (rest type))))
    (:tuple "a tuple")))

(defun qicore-system-name (name)
  (format nil "{urn:hl7-org:elm-types:r1}~A" name))

(defun qicore-named-type (type)
  "Return the qualified ELM name of a simple type, or NIL."
  (case (first type)
    (:system (qicore-system-name (second type)))
    (:fhir (format nil "{~A}~A" +fhir-uri+ (second type)))
    (:profile (format nil "{~A}~A" +fhir-uri+ (second (qicore-resource (second type)))))))

(defun qicore-type-specifier (type)
  (ecase (first type)
    ((:system :fhir :profile)
     (cql-object "type" "NamedTypeSpecifier" "name" (qicore-named-type type)))
    (:interval (cql-object "type" "IntervalTypeSpecifier"
                           "pointType" (qicore-type-specifier (second type))))
    (:list (cql-object "type" "ListTypeSpecifier"
                       "elementType" (qicore-type-specifier (second type))))
    (:choice (cql-object "type" "ChoiceTypeSpecifier"
                         "choice" (map 'vector #'qicore-type-specifier (rest type))))))

;;; Parser

;; INCLUDES holds (alias entry locator token), VALUESETS and PARAMETERS hold ELM.
(defstruct (qicore-library (:include cql-library))
  header includes valuesets parameters)

(defstruct (qicore-definition (:include cql-definition)) locator)

(defstruct qicore-parameter name type elm)

(declaim (ftype function qicore-parse-expression qicore-parse-term
                qicore-expression qicore-compile-definition))

(defun qicore-locate (elm first &optional (last (aref *cql-tokens* (1- *cql-position*))))
  "Add the source range from the token FIRST to LAST, by default the last one read."
  (cql-locate elm (make-cql-node :first first :last last)))

;; A higher level binds more tightly, as in the CQL grammar. Additive operators
;; and prefixes such as 'start of' are terms, so they bind more tightly than all.
(defparameter +qicore-union-level+ 0)
(defparameter +qicore-or-level+ 1)
(defparameter +qicore-and-level+ 2)
(defparameter +qicore-in-level+ 3)
(defparameter +qicore-timing-level+ 4)
(defparameter +qicore-exists-level+ 5)
(defparameter +qicore-not-level+ 6)
(defparameter +qicore-is-level+ 7)

(defparameter +qicore-precisions+
  '("year" "month" "week" "day" "hour" "minute" "second" "millisecond"))

(defparameter +qicore-unsupported-operators+
  '("xor" "implies" "intersect" "except" "|" "~" "!~" "=" "!=" "<" ">" "<=" ">=" "*" "/" "^"
    "&" "div" "mod" "as" "between" "properly" "contains" "same" "occurs" "includes" "within"
    "meets" "overlaps" "sort" "return" "let" "with" "without" "aggregate"))

(defun qicore-word-p (token words)
  (and (eq (cql-token-kind token) :word)
       (member (cql-token-text token) words :test #'string=)))

(defun qicore-unit-p (token)
  (and (eq (cql-token-kind token) :word)
       (member (string-right-trim "s" (cql-token-text token)) +qicore-precisions+ :test #'string=)
       ;; At most one final s.
       (<= (- (length (cql-token-text token))
              (length (string-right-trim "s" (cql-token-text token))))
           1)))

(defun qicore-parse-precision ()
  "Read an optional precision such as 'day of'. Return its token."
  (when (and (qicore-word-p (cql-peek) +qicore-precisions+) (cql-at-p "of" 1))
    (prog1 (cql-next) (cql-next))))

(defun qicore-parse-retrieve ()
  (let* ((start (cql-expect "["))
         (resource (cql-expect-name "a QI-Core profile name"))
         (valueset (when (cql-accept ":") (cql-expect-name "a value set name"))))
    (cql-close (cql-new-node :retrieve start (list resource valueset)) (cql-expect "]"))))

(defun qicore-parse-interval ()
  (let* ((start (cql-expect "Interval"))
         (low-closed (if (cql-accept "(") nil (cql-expect "[")))
         (low (qicore-parse-expression)))
    (cql-expect ",")
    (let* ((high (qicore-parse-expression))
           (high-closed (if (cql-at-p ")") nil t))
           (end (cql-expect (if high-closed "]" ")"))))
      (cql-close (cql-new-node :interval start (list (and low-closed t) high-closed) low high)
                 end))))

(defun qicore-parse-arguments ()
  "Read the arguments after an opening parenthesis that was already read."
  (unless (cql-at-p ")")
    (loop collect (qicore-parse-expression) while (cql-accept ","))))

(defun qicore-parse-primary ()
  (let ((token (cql-peek)))
    (cond
      ((cql-accept "(")
       ;; Locators include the parentheses around an expression.
       (let ((node (qicore-parse-expression)))
         (setf (cql-node-first node) token)
         (cql-close node (cql-expect ")"))))
      ((cql-at-p "[") (qicore-parse-retrieve))
      ((cql-at-p "Interval") (qicore-parse-interval))
      ((eq (cql-token-kind token) :integer)
       (cql-next)
       (if (or (qicore-unit-p (cql-peek)) (eq (cql-token-kind (cql-peek)) :string))
           (let ((unit (cql-next)))
             (unless (qicore-unit-p unit)
               (cql-fail unit "Only calendar units such as years are supported in quantities"))
             (cql-close (cql-new-node :quantity token
                                      (list (cql-token-text token) (cql-token-text unit)))
                        unit))
           (cql-new-node :integer token (cql-token-text token))))
      ((eq (cql-token-kind token) :datetime)
       (cql-new-node :datetime (cql-next) (cql-token-text token)))
      ((or (cql-accept "true") (cql-accept "false"))
       (cql-new-node :boolean token (cql-token-text token)))
      ((cql-name-p token)
       (cql-expect-name "a name")
       (if (cql-accept "(")
           (let ((arguments (qicore-parse-arguments)))
             (cql-close (apply #'cql-new-node :function token (cql-token-text token) arguments)
                        (cql-expect ")")))
           (cql-new-node :name token (cql-token-text token))))
      ((member (cql-token-kind token) '(:end))
       (cql-fail token "Expected an expression, found ~A" (cql-describe token)))
      (t (cql-fail token "Unexpected or unsupported expression at ~A" (cql-describe token))))))

(defun qicore-grouped-p (node)
  "Does NODE start with a parenthesis?"
  (let ((token (cql-node-first node)))
    (and (eq (cql-token-kind token) :symbol) (string= "(" (cql-token-text token)))))

(defun qicore-parse-path ()
  "Parse a primary expression with its properties and fluent calls.
The second value is true when the grammar allows an alias after it."
  (let* ((node (qicore-parse-primary))
         (source (or (cql-kind-p node :retrieve :name)
                     (qicore-grouped-p node))))
    ;; A retrieve is not a term in the grammar.
    (when (and (cql-kind-p node :retrieve) (not (qicore-grouped-p node)) (cql-at-p "."))
      (cql-fail (cql-peek) "Put parentheses around the retrieve before '.'"))
    (loop while (cql-accept ".") do
      (let ((token (cql-next)))
        (unless (member (cql-token-kind token) '(:word :identifier))
          (cql-fail token "Expected a property or function name, found ~A" (cql-describe token)))
        (cond ((cql-accept "(")
               (let ((arguments (qicore-parse-arguments)))
                 (setf source nil
                       node (apply #'cql-new-node :call token (cql-token-text token) node arguments))
                 (cql-close node (cql-expect ")"))))
              (t
               ;; A qualified name can be a source, but a property of an expression cannot.
               (setf source (and (cql-kind-p node :name :property) source
                                 (not (qicore-grouped-p node)))
                     node (cql-new-node :property token (cql-token-text token) node))))))
    (values node source)))

(defun qicore-parse-prefix ()
  "Parse 'start of', 'end of' and 'date from', or a path."
  (let ((token (cql-peek)))
    (flet ((prefix (kind word)
             (cql-next)
             (cql-expect word)
             (let ((*cql-depth* (1+ *cql-depth*)))
               (when (> *cql-depth* +cql-max-depth+)
                 (cql-fail token "Expression has more than ~D nested levels" +cql-max-depth+))
               (cql-new-node kind token nil (qicore-parse-prefix)))))
      (cond ((cql-at-p "start") (prefix :start "of"))
            ((cql-at-p "end") (prefix :end "of"))
            ((and (cql-at-p "date") (cql-at-p "from" 1)) (prefix :date-from "from"))
            (t (qicore-parse-path))))))

(defun qicore-parse-term ()
  "Parse terms joined by + and -. The second value is as in QICORE-PARSE-PATH."
  (multiple-value-bind (left source) (qicore-parse-prefix)
    (loop while (or (cql-at-p "+") (cql-at-p "-")) do
      (let ((token (cql-next)))
        (setf source nil
              left (cql-new-node (if (string= "+" (cql-token-text token)) :add :subtract)
                                 token nil left (values (qicore-parse-prefix))))))
    (values left source)))

(defun qicore-parse-query (source)
  (let* ((alias (cql-expect-name "an alias")) (where (cql-accept "where")))
    ;; ELM locates the aliased source and the where clause separately.
    (let ((value (list alias (cql-node-first source) where)))
      (if where
          (cql-new-node :query alias value source (qicore-parse-expression))
          (cql-new-node :query alias value source)))))

(defun qicore-alias-p (token)
  ;; The grammar reserves these words, which the shared list lacks.
  (and (cql-name-p token) (not (qicore-word-p token '("on" "included" "occurs")))))

(defun qicore-parse-timing (left)
  "Parse a timing phrase after LEFT. VALUE is (operation boundary precision)."
  (let* ((token (cql-peek))
         (boundary (cond ((cql-accept "starts") :start) ((cql-accept "ends") :end)))
         (operation
           (cond ((cql-accept "during") :during)
                 ((cql-accept "included") (cql-expect "in") :during)
                 ((cql-accept "on")
                  (cql-expect "or")
                  (cond ((cql-accept "before") :same-or-before)
                        ((cql-accept "after") :same-or-after)
                        (t (cql-fail (cql-peek) "Expected 'before' or 'after', found ~A"
                                     (cql-describe (cql-peek))))))
                 ((or (cql-at-p "before") (cql-at-p "after"))
                  (let ((before (string= "before" (cql-token-text (cql-next)))))
                    (cond ((and (cql-at-p "or") (cql-at-p "on" 1))
                           (cql-next) (cql-next)
                           (if before :same-or-before :same-or-after))
                          (before :before)
                          (t :after))))
                 (t (cql-fail (cql-peek) "Unsupported timing phrase at ~A"
                              (cql-describe (cql-peek))))))
         (precision (qicore-parse-precision)))
    (cql-new-node :timing token (list operation (and boundary (cons boundary token)) precision)
                  left (qicore-parse-expression (1+ +qicore-timing-level+)))))

(defun qicore-parse-expression (&optional (level 0))
  (let ((*cql-depth* (1+ *cql-depth*)) (token (cql-peek)) (left nil) (source nil))
    (when (> *cql-depth* +cql-max-depth+)
      (cql-fail token "Expression has more than ~D nested levels" +cql-max-depth+))
    (cond ((cql-accept "not")
           (setf left (cql-new-node :not token nil (qicore-parse-expression +qicore-not-level+))))
          ((cql-accept "exists")
           (setf left (cql-new-node :exists token nil
                                    (qicore-parse-expression +qicore-exists-level+))))
          (t (setf (values left source) (qicore-parse-term))))
    (when (and source (qicore-alias-p (cql-peek)))
      (setf left (qicore-parse-query left)))
    (loop
      (let ((operator (cql-peek)))
        (flet ((infix (kind own-level)
                 (cql-next)
                 (let ((value (when (eq kind :in) (qicore-parse-precision))))
                   ;; Operators of one level associate to the left.
                   (setf left (cql-new-node kind operator value left
                                            (qicore-parse-expression (1+ own-level)))))))
          (cond
            ((and (cql-at-p "is") (>= +qicore-is-level+ level))
             (cql-next)
             (let ((negated (cql-accept "not")) (end (cql-peek)))
               (unless (cql-accept "null")
                 (cql-fail end "Only 'is null' and 'is not null' are supported, found ~A"
                           (cql-describe end)))
               (setf left (cql-close (cql-new-node (if negated :is-not-null :is-null)
                                                   operator nil left)
                                     end))))
            ((and (qicore-word-p operator '("starts" "ends" "during" "included" "on" "before" "after"))
                  (>= +qicore-timing-level+ level))
             (setf left (qicore-parse-timing left)))
            ((and (cql-at-p "in") (>= +qicore-in-level+ level)) (infix :in +qicore-in-level+))
            ((and (cql-at-p "and") (>= +qicore-and-level+ level)) (infix :and +qicore-and-level+))
            ((and (cql-at-p "or") (>= +qicore-or-level+ level)) (infix :or +qicore-or-level+))
            ((and (cql-at-p "union") (>= +qicore-union-level+ level))
             (infix :union +qicore-union-level+))
            ((and (member (cql-token-kind operator) '(:word :symbol))
                  (member (cql-token-text operator) +qicore-unsupported-operators+ :test #'string=))
             (cql-fail operator "Unsupported operator or clause ~A" (cql-describe operator)))
            (t (return left))))))))

(defun qicore-parse-type ()
  "Read a type specifier. Return its ELM and type."
  (let ((token (cql-peek)))
    (if (or (cql-accept "Interval") (cql-accept "List"))
        (progn
          (cql-expect "<")
          (multiple-value-bind (inner type) (qicore-parse-type)
            (cql-expect ">")
            (let ((interval (string= "Interval" (cql-token-text token))))
              (when (and interval (not (eq (first type) :system)))
                (cql-fail token "Unsupported interval of ~A" (qicore-type-name type)))
              (values (qicore-locate (if interval
                                         (cql-object "type" "IntervalTypeSpecifier" "pointType" inner)
                                         (cql-object "type" "ListTypeSpecifier" "elementType" inner))
                                     token)
                      (list (if interval :interval :list) type)))))
        (let ((name (cql-token-text (cql-expect-name "a type name"))))
          (unless (member name '("Boolean" "Integer" "Date" "DateTime") :test #'string=)
            (cql-fail token "Unsupported type ~A" (cql-describe token)))
          (let ((type (list :system name)))
            (values (qicore-locate (qicore-type-specifier type) token) type))))))

(defun qicore-parse-using (library start)
  (let ((model (cql-expect-name "a data model name")))
    (unless (string= (cql-token-text model) "QICore")
      (cql-fail model "Unsupported data model ~A, expected QICore" (cql-describe model)))
    (when (qicore-library-using library)
      (cql-fail start "The QICore model is already declared"))
    (cql-expect "version")
    (let ((version (cql-peek)))
      (unless (string= (cql-expect-text "version '6.0.0'") +qicore-version+)
        (cql-fail version "Unsupported version ~A, expected '~A'"
                  (cql-describe version) +qicore-version+)))
    (when (cql-at-p "called")
      (cql-fail (cql-peek) "A local name for the QICore model is not supported"))
    (cql-declare-name library model)
    (setf (qicore-library-using library)
          (qicore-locate (cql-object "localIdentifier" "QICore" "uri" +fhir-uri+
                                     "version" +qicore-version+)
                         start))))

(defun qicore-parse-include (library start)
  (let* ((name (cql-expect-name "a library name"))
         (entry (assoc (cql-token-text name) +qicore-libraries+ :test #'string=)))
    (unless entry
      (cql-fail name "Unsupported library ~A. Available libraries are ~{~A~^, ~}"
                (cql-describe name) (mapcar #'first +qicore-libraries+)))
    (cql-expect "version")
    (let ((version (cql-peek)))
      (unless (string= (cql-expect-text "a library version") (second entry))
        (cql-fail version "Unsupported version ~A of ~A, expected '~A'"
                  (cql-describe version) (first entry) (second entry))))
    (let ((alias (cql-declare-name library (if (cql-accept "called")
                                               (cql-expect-name "a local library name")
                                               name))))
      (push (list alias entry
                  (qicore-locate (cql-object "localIdentifier" alias "path" (first entry)
                                             "version" (second entry))
                                 start))
            (qicore-library-includes library)))))

(defun qicore-parse-valueset (library start)
  (let ((name (cql-expect-name "a value set name")))
    (cql-expect ":")
    (let ((uri (cql-expect-text "a value set URI")))
      (when (or (cql-at-p "version") (cql-at-p "codesystems"))
        (cql-fail (cql-peek) "Value set and code system versions are not supported"))
      (push (qicore-locate (cql-object "name" (cql-declare-name library name) "id" uri
                                       "accessLevel" "Public" "codeSystem" #())
                           start)
            (qicore-library-valuesets library)))))

(defun qicore-constant-p (node)
  (and (cql-kind-p node :integer :datetime :boolean :interval)
       (every #'qicore-constant-p (cql-node-children node))))

(defun qicore-parse-parameter (library start)
  (let* ((token (cql-expect-name "a parameter name"))
         (name (cql-declare-name library token))
         (elm (cql-object "name" name "accessLevel" "Public"))
         (type nil))
    (unless (cql-at-p "default")
      (multiple-value-bind (specifier declared) (qicore-parse-type)
        (setf (gethash "parameterTypeSpecifier" elm) specifier
              type declared)))
    (when (cql-accept "default")
      (let ((node (qicore-parse-expression)))
        (unless (qicore-constant-p node)
          (cql-fail node "A parameter default must be a literal or an interval of literals"))
        (multiple-value-bind (value actual) (qicore-expression node)
          (when (and type (not (qicore-same-type-p actual type)))
            (cql-fail node "Expected ~A, found ~A" (qicore-type-name type) (qicore-type-name actual)))
          (setf type actual (gethash "default" elm) value))))
    (qicore-locate elm start)
    (push (make-qicore-parameter :name name :type type :elm elm)
          (qicore-library-parameters library))))

(defun qicore-parse-context (library start)
  (let ((name (cql-expect-name "Patient")))
    (unless (string= (cql-token-text name) "Patient")
      (cql-fail name "Unsupported context ~A, expected Patient" (cql-describe name)))
    (unless (qicore-library-using library)
      (cql-fail start "Declare using QICore version '~A' before the context" +qicore-version+))
    (when (qicore-library-context library)
      (cql-fail start "The Patient context is already declared"))
    (setf (qicore-library-context library)
          (qicore-locate (cql-object "name" "Patient") start))))

(defun qicore-parse-define (library start)
  (unless (qicore-library-context library)
    (cql-fail start "Declare context Patient before the definitions"))
  (when (>= (length (qicore-library-definitions library)) +cql-max-definitions+)
    (cql-fail start "Library has more than ~D definitions" +cql-max-definitions+))
  (when (or (cql-at-p "function") (cql-at-p "fluent"))
    (cql-fail (cql-peek) "Function definitions are not supported"))
  (when (or (cql-at-p "public") (cql-at-p "private"))
    (cql-fail (cql-peek) "Access modifiers are not supported"))
  (let ((name (cql-expect-name "a definition name")))
    (cql-declare-name library name)
    (cql-expect ":")
    (let ((node (qicore-parse-expression)))
      (push (make-qicore-definition
             :name (cql-token-text name) :token name :node node
             :locator (gethash "locator" (qicore-locate (cql-object) start)))
            (qicore-library-definitions library)))))

;; The grammar fixes the order of declarations.
(defparameter +qicore-declarations+
  '(("using" 1 qicore-parse-using) ("include" 2 qicore-parse-include)
    ("valueset" 3 qicore-parse-valueset) ("parameter" 4 qicore-parse-parameter)
    ("context" 5 qicore-parse-context) ("define" 5 qicore-parse-define)))

(defun qicore-parse-library ()
  (let ((library (make-qicore-library)) (rank 0))
    ;; Patient is the definition that ELM adds for the context.
    (dolist (name '("System" "Patient"))
      (setf (gethash name (qicore-library-names library)) t))
    (cql-expect "library")
    (setf (qicore-library-name library) (cql-token-text (cql-expect-name "a library name")))
    (when (cql-accept "version")
      (setf (qicore-library-version library) (cql-expect-text "a library version")))
    (loop until (eq (cql-token-kind (cql-peek)) :end) do
      (let* ((start (cql-next))
             (declaration (and (eq (cql-token-kind start) :word)
                               (assoc (cql-token-text start) +qicore-declarations+ :test #'string=))))
        (cond ((qicore-word-p start '("codesystem" "code" "concept" "public" "private"))
               (cql-fail start "Unsupported declaration ~A" (cql-describe start)))
              ((not declaration)
               (cql-fail start "Expected a declaration, found ~A" (cql-describe start)))
              ((< (second declaration) rank)
               (cql-fail start "Put ~A before the later kinds of declarations" (cql-describe start))))
        (setf rank (second declaration))
        (funcall (third declaration) library start)))
    (unless (qicore-library-definitions library)
      (cql-fail (cql-peek) "Library has no definitions"))
    (macrolet ((in-order (&rest accessors)
                 `(setf ,@(loop for accessor in accessors
                                append `((,accessor library) (nreverse (,accessor library)))))))
      (in-order qicore-library-definitions qicore-library-includes
                qicore-library-valuesets qicore-library-parameters))
    library))

;;; Compiler

(defvar *qicore-scope* nil "The types of the visible aliases, as (name . type).")
(defvar *qicore-statements* nil "Finished definitions, newest first.")

(defun qicore-expect-type (node actual expected)
  (unless (qicore-same-type-p actual expected)
    (cql-fail node "Expected ~A, found ~A" (qicore-type-name expected) (qicore-type-name actual))))

(defun qicore-operand (node expected)
  "Compile NODE and require its type."
  (multiple-value-bind (elm type) (qicore-expression node)
    (qicore-expect-type node type expected)
    elm))

(defun qicore-copy (elm)
  "Copy a tree, so that no part of the document is shared."
  (typecase elm
    (hash-table (let ((copy (make-hash-table :test #'equal)))
                  (maphash (lambda (key value) (setf (gethash key copy) (qicore-copy value))) elm)
                  copy))
    (string elm)
    (vector (map 'vector #'qicore-copy elm))
    (t elm)))

(defun qicore-type-test (operation elm type)
  "Build Is or As. ELM names simple types in an attribute."
  (let ((named (qicore-named-type type)) (key (if (string= operation "Is") "isType" "asType")))
    (if named
        (cql-object "type" operation "operand" elm key named)
        (cql-object "type" operation "operand" elm
                    (concatenate 'string key "Specifier") (qicore-type-specifier type)))))

(defun qicore-as-specifier (elm type)
  (cql-object "type" "As" "operand" elm "asTypeSpecifier" (qicore-type-specifier type)))

(defun qicore-convert (node elm type expected)
  "Convert a function operand to the EXPECTED type, as CQL does implicitly."
  (let* ((alternatives (if (eq (first type) :choice) (rest type) (list type)))
         (shared (and (eq (first expected) :choice)
                      (remove-if-not (lambda (alternative)
                                       (member alternative (rest expected) :test #'qicore-same-type-p))
                                     alternatives))))
    (cond ((qicore-same-type-p type expected) elm)
          ((null shared) (qicore-expect-type node type expected))
          ((not (eq (first type) :choice)) (qicore-as-specifier elm expected))
          ;; Every value of a narrower choice already has an expected type.
          ((= (length shared) (length alternatives)) elm)
          ;; A cast suffices when the value can have every expected type.
          ((subsetp (rest expected) alternatives :test #'qicore-same-type-p)
           (qicore-as-specifier elm expected))
          (t (cql-object
              "type" "Case"
              "caseItem" (map 'vector
                              (lambda (alternative)
                                (cql-object
                                 "when" (qicore-type-test "Is" (qicore-copy elm) alternative)
                                 "then" (qicore-as-specifier
                                         (qicore-type-test "As" (qicore-copy elm) alternative)
                                         expected)))
                              shared)
              "else" (cql-object "type" "Null"))))))

(defun qicore-include (path)
  "Return the local name of the included library PATH, or NIL."
  (first (find path (qicore-library-includes *cql-library*)
               :key (lambda (include) (first (second include))) :test #'string=)))

(defun qicore-property (node)
  "Compile a library reference or an element of an alias."
  (let* ((left (cql-left node)) (name (cql-node-value node))
         (qualifier (and (cql-kind-p left :name) (cql-node-value left)))
         (include (and qualifier
                       (not (assoc qualifier *qicore-scope* :test #'string=))
                       (assoc qualifier (qicore-library-includes *cql-library*) :test #'string=))))
    (if include
        (destructuring-bind (path version definitions functions) (second include)
          (declare (ignore version functions))
          (let ((definition (assoc name definitions :test #'string=)))
            (unless definition
              (cql-fail node "Library ~A has no known definition ~A" path (cql-quote name)))
            (values (cql-object "type" "ExpressionRef" "libraryName" qualifier "name" name)
                    (second definition))))
        (multiple-value-bind (source type) (qicore-expression left)
          (declare (ignore source))
          (let* ((resource (and (eq (first type) :profile) (qicore-resource (second type))))
                 (element (assoc name (nthcdr 4 resource) :test #'string=))
                 (helpers (qicore-include "FHIRHelpers")))
            (unless (and element (cql-kind-p left :name))
              (cql-fail node "Unknown or unsupported property ~A of ~A"
                        (cql-quote name) (qicore-type-name type)))
            (unless helpers
              (cql-fail node "Include FHIRHelpers to read property ~A" (cql-quote name)))
            (values (cql-object "type" "FunctionRef" "libraryName" helpers "name" "ToValue"
                                "operand" (vector (cql-object "type" "Property" "path" name
                                                              "scope" qualifier)))
                    (cons :choice (rest (assoc (second element) +qicore-choices+)))))))))

(defun qicore-call (node)
  "Compile a fluent function of an included library."
  (let ((name (cql-node-value node)) (target (cql-left node)))
    (loop for (alias entry) in (qicore-library-includes *cql-library*)
          for function = (assoc name (fourth entry) :test #'string=)
          when function
            do (when (rest (cql-node-children node))
                 (cql-fail (cql-right node) "Function ~A takes no arguments" (cql-quote name)))
               (multiple-value-bind (elm type) (qicore-expression target)
                 (return-from qicore-call
                   (values (cql-object
                            "type" "FunctionRef" "libraryName" alias "name" name
                            "operand" (vector (qicore-convert target elm type (second function))))
                           (third function)))))
    (cql-fail node "Unknown or unsupported fluent function ~A in the included libraries"
              (cql-quote name))))

(defun qicore-name (node)
  (let* ((name (cql-node-value node))
         (alias (assoc name *qicore-scope* :test #'string=))
         (definition (find name (qicore-library-definitions *cql-library*)
                           :key #'cql-definition-name :test #'string=))
         (parameter (find name (qicore-library-parameters *cql-library*)
                          :key #'qicore-parameter-name :test #'string=)))
    (cond (alias (values (cql-object "type" "AliasRef" "name" name) (rest alias)))
          (definition
           (when (eq (cql-definition-state definition) :active)
             (cql-fail node "Circular reference to ~A" (cql-quote name)))
           (qicore-compile-definition definition)
           (values (cql-object "type" "ExpressionRef" "name" name)
                   (cql-definition-type definition)))
          (parameter (values (cql-object "type" "ParameterRef" "name" name)
                             (qicore-parameter-type parameter)))
          (t (cql-fail node (if (gethash name (qicore-library-names *cql-library*))
                                "~A cannot be used as an expression"
                                "Unknown name ~A")
                       (cql-quote name))))))

(defun qicore-patient (node)
  "Build the Patient statement, as the translator does for the context."
  (cql-object "locator" node "name" "Patient" "context" "Patient"
              "expression"
              (cql-object "type" "SingletonFrom"
                          "operand"
                          (cql-object "type" "Retrieve" "locator" node
                                      "dataType" (format nil "{~A}Patient" +fhir-uri+)
                                      "templateId" (format nil "~Aqicore-patient" +qicore-profiles+)
                                      "include" #() "codeFilter" #() "dateFilter" #()
                                      "otherFilter" #()))))

(defun qicore-retrieve (node)
  (destructuring-bind (token valueset) (cql-node-value node)
    (let ((resource (qicore-resource (cql-token-text token))))
      (unless resource
        (cql-fail token "Unknown or unsupported QI-Core profile ~A" (cql-describe token)))
      (destructuring-bind (name type profile code-path &rest elements) resource
        (declare (ignore elements))
        (let ((elm (cql-object
                    "type" "Retrieve" "dataType" (format nil "{~A}~A" +fhir-uri+ type)
                    "templateId" (format nil "~A~A" (if (eql 0 (search "us-core-" profile))
                                                        +us-core-profiles+
                                                        +qicore-profiles+)
                                         profile)
                    "include" #() "codeFilter" #() "dateFilter" #() "otherFilter" #())))
          (when valueset
            (unless code-path
              (cql-fail valueset "A value set filter on ~A is not supported, because its code can be a reference"
                        name))
            (unless (find (cql-token-text valueset) (qicore-library-valuesets *cql-library*)
                          :key (lambda (declared) (gethash "name" declared)) :test #'string=)
              (cql-fail valueset "Unknown value set ~A" (cql-describe valueset)))
            (setf (gethash "codeProperty" elm) code-path
                  (gethash "codeComparator" elm) "in"
                  (gethash "codes" elm)
                  (qicore-locate (cql-object "type" "ValueSetRef" "name" (cql-token-text valueset)
                                             "preserve" 'yason:true)
                                 valueset valueset)))
          (values elm `(:list (:profile ,name))))))))

(defun qicore-query (node)
  (destructuring-bind (alias start where) (cql-node-value node)
    (let ((name (cql-token-text alias)) (condition (cql-right node)))
      (when (assoc name *qicore-scope* :test #'string=)
        (cql-fail alias "Alias ~A is already in use" (cql-describe alias)))
      (multiple-value-bind (source type) (qicore-expression (cql-left node))
        (unless (eq (first type) :list)
          (cql-fail (cql-left node) "Expected a list, found ~A" (qicore-type-name type)))
        (let ((elm (cql-object
                    "type" "Query"
                    "source" (vector (qicore-locate (cql-object "alias" name "expression" source)
                                                    start alias))
                    "let" #() "relationship" #())))
          (when condition
            (let ((*qicore-scope* (acons name (second type) *qicore-scope*)))
              (setf (gethash "where" elm)
                    (qicore-locate (qicore-operand condition +qicore-boolean+)
                                   where (cql-node-last condition)))))
          (values elm type))))))

(defun qicore-union (node)
  (let ((left (cql-left node)) (right (cql-right node)))
    (multiple-value-bind (left-elm left-type) (qicore-expression left)
      (multiple-value-bind (right-elm right-type) (qicore-expression right)
        (loop for (operand type) in `((,left ,left-type) (,right ,right-type))
              unless (eq (first type) :list)
                do (cql-fail operand "Expected a list, found ~A" (qicore-type-name type)))
        (flet ((alternatives (type)
                 (if (eq (first (second type)) :choice) (rest (second type)) (rest type))))
          ;; The result holds the types of both lists, in source order.
          (let* ((types (append (alternatives left-type)
                                (remove-if (lambda (type)
                                             (member type (alternatives left-type)
                                                     :test #'qicore-same-type-p))
                                           (alternatives right-type))))
                 (result (list :list (if (rest types) (cons :choice types) (first types)))))
            (flet ((cast (elm type)
                     (if (qicore-same-type-p type result) elm (qicore-as-specifier elm result))))
              (values (cql-binary "Union" (cast left-elm left-type) (cast right-elm right-type))
                      result))))))))

(defun qicore-interval (node)
  (destructuring-bind (low-closed high-closed) (cql-node-value node)
    (multiple-value-bind (low type) (qicore-expression (cql-left node))
      (unless (member type '((:system "Integer") (:system "Date") (:system "DateTime")) :test #'equal)
        (cql-fail (cql-left node) "Unsupported interval bound of type ~A" (qicore-type-name type)))
      (values (cql-object "type" "Interval"
                          "lowClosed" (if low-closed 'yason:true 'yason:false)
                          "highClosed" (if high-closed 'yason:true 'yason:false)
                          "low" low "high" (qicore-operand (cql-right node) type))
              (list :interval type)))))

(defun qicore-boundary (node elm type name)
  "Take the start or end of an interval."
  (unless (eq (first type) :interval)
    (cql-fail node "Expected an interval, found ~A" (qicore-type-name type)))
  (values (cql-unary name elm) (second type)))

(defun qicore-set-precision (elm token point)
  (when token
    (let ((name (cql-token-text token)))
      (unless (or (equal point +qicore-date-time+)
                  (and (equal point '(:system "Date"))
                       (member name '("year" "month" "week" "day") :test #'string=)))
        (cql-fail token "Precision ~A does not apply to ~A"
                  (cql-describe token) (qicore-type-name point)))
      (setf (gethash "precision" elm) (string-capitalize name))))
  elm)

(defun qicore-membership (node left-elm left-type precision subset)
  "Compare with an interval. SUBSET allows an interval on the left."
  (let ((right (cql-right node)))
    (multiple-value-bind (right-elm right-type) (qicore-expression right)
      (unless (eq (first right-type) :interval)
        (cql-fail right "Expected an interval, found ~A" (qicore-type-name right-type)))
      (let ((contained (and subset (eq (first left-type) :interval))))
        (qicore-expect-type (cql-left node) left-type
                            (if contained right-type (second right-type)))
        (qicore-set-precision (cql-binary (if contained "IncludedIn" "In") left-elm right-elm)
                              precision (second right-type))))))

(defun qicore-timing (node)
  (destructuring-bind (operation boundary precision) (cql-node-value node)
    (let ((left (cql-left node)) (right (cql-right node)))
      (multiple-value-bind (left-elm left-type) (qicore-expression left)
        (when boundary
          ;; The translator locates the implied Start or End at its keyword.
          (multiple-value-setq (left-elm left-type)
            (qicore-boundary left left-elm left-type (if (eq (car boundary) :start) "Start" "End")))
          (qicore-locate left-elm (cdr boundary) (cdr boundary)))
        (if (eq operation :during)
            (qicore-membership node left-elm left-type precision t)
            (progn
              (unless (member left-type '((:system "Date") (:system "DateTime")) :test #'equal)
                (cql-fail left "Expected Date or DateTime, found ~A. Use start of or end of for an interval"
                          (qicore-type-name left-type)))
              (qicore-set-precision
               (cql-binary (ecase operation
                             (:before "Before") (:after "After")
                             (:same-or-before "SameOrBefore") (:same-or-after "SameOrAfter"))
                           left-elm (qicore-operand right left-type))
               precision left-type)))))))

(defun qicore-function (node)
  (let ((arguments (cql-node-children node)))
    (unless (string= (cql-node-value node) "AgeInYearsAt")
      (cql-fail node "Unsupported function ~A" (cql-quote (cql-node-value node))))
    (unless (= (length arguments) 1)
      (cql-fail node "Function AgeInYearsAt takes one argument"))
    (let ((elm (cql-binary "CalculateAgeAt"
                           (cql-object "type" "Property" "path" "value"
                                       "source" (cql-object "type" "Property" "path" "birthDate"
                                                            "source" (cql-object "type" "ExpressionRef"
                                                                                 "name" "Patient")))
                           (qicore-operand (first arguments) '(:system "Date")))))
      (setf (gethash "precision" elm) "Year")
      elm)))

(defun qicore-quantity (node)
  (destructuring-bind (number unit) (cql-node-value node)
    ;; Check the number as an Integer literal.
    (let ((literal (cql-integer (make-cql-node :kind :integer :value number :line (cql-node-line node)
                                               :column (cql-node-column node)))))
      (cql-object "type" "Quantity" "value" (parse-integer (gethash "value" literal)) "unit" unit))))

(defun qicore-arithmetic (node)
  "Shift a date by a calendar quantity."
  (let ((quantity (cql-right node)))
    (multiple-value-bind (elm type) (qicore-expression (cql-left node))
      (unless (member type '((:system "Date") (:system "DateTime")) :test #'equal)
        (cql-fail (cql-left node) "Expected Date or DateTime, found ~A" (qicore-type-name type)))
      (values (cql-binary (if (cql-kind-p node :add) "Add" "Subtract")
                          elm (qicore-operand quantity '(:system "Quantity")))
              type))))

(defun qicore-compile-node (node)
  "Compile NODE without its locator. Return ELM and type."
  (let ((left (cql-left node)) (right (cql-right node)))
    (flet ((logical (name)
             (values (cql-binary name (qicore-operand left +qicore-boolean+)
                                 (qicore-operand right +qicore-boolean+))
                     +qicore-boolean+))
           (boundary (name)
             (multiple-value-bind (elm type) (qicore-expression left)
               (qicore-boundary left elm type name)))
           ;; The outer Not and the inner IsNull share a locator.
           (null-test () (cql-unary "IsNull" (values (qicore-expression left)))))
      (ecase (cql-node-kind node)
        (:name (qicore-name node))
        (:property (qicore-property node))
        (:call (qicore-call node))
        (:function (values (qicore-function node) '(:system "Integer")))
        (:retrieve (qicore-retrieve node))
        (:query (qicore-query node))
        (:union (qicore-union node))
        (:interval (qicore-interval node))
        (:integer (values (cql-integer node) '(:system "Integer")))
        (:boolean (values (cql-literal "Boolean" (cql-node-value node)) +qicore-boolean+))
        (:datetime (values (cql-datetime node) +qicore-date-time+))
        (:quantity (values (qicore-quantity node) '(:system "Quantity")))
        ((:add :subtract) (qicore-arithmetic node))
        (:start (boundary "Start"))
        (:end (boundary "End"))
        (:date-from (values (cql-unary "DateFrom" (qicore-operand left +qicore-date-time+))
                            '(:system "Date")))
        (:and (logical "And"))
        (:or (logical "Or"))
        (:not (values (cql-unary "Not" (qicore-operand left +qicore-boolean+)) +qicore-boolean+))
        (:is-null (values (null-test) +qicore-boolean+))
        (:is-not-null (values (cql-unary "Not" (cql-locate (null-test) node)) +qicore-boolean+))
        (:exists
         (multiple-value-bind (elm type) (qicore-expression left)
           (unless (eq (first type) :list)
             (cql-fail left "Expected a list, found ~A" (qicore-type-name type)))
           (values (cql-unary "Exists" elm) +qicore-boolean+)))
        (:in (multiple-value-bind (elm type) (qicore-expression left)
               (values (qicore-membership node elm type (cql-node-value node) nil)
                       +qicore-boolean+)))
        (:timing (values (qicore-timing node) +qicore-boolean+))))))

(defun qicore-expression (node)
  "Compile NODE with its locator. Return ELM and type."
  (multiple-value-bind (elm type) (qicore-compile-node node)
    (values (cql-locate elm node) type)))

(defun qicore-compile-definition (definition)
  "Compile DEFINITION once. ELM lists a definition after those it refers to."
  (when (eq (cql-definition-state definition) :new)
    (setf (cql-definition-state definition) :active)
    (let ((*qicore-scope* nil))
      (multiple-value-bind (elm type) (qicore-expression (cql-definition-node definition))
        (setf (cql-definition-type definition) type
              (cql-definition-state definition) :done)
        (push (cql-object "locator" (qicore-definition-locator definition)
                          "name" (cql-definition-name definition)
                          "context" "Patient" "accessLevel" "Public" "expression" elm)
              *qicore-statements*)))))

(defun qicore-library-elm (library)
  (let* ((*cql-library* library) (*qicore-statements* nil)
         (identifier (cql-object "id" (qicore-library-name library)))
         (context (qicore-library-context library))
         (elm (cql-object
               "annotation" (vector (cql-object "type" "CqlToElmInfo"
                                                "translatorVersion" "CQLbase"
                                                "translatorOptions" "EnableLocators"
                                                "signatureLevel" "None"))
               "identifier" identifier
               "schemaIdentifier" (cql-object "id" "urn:hl7-org:elm" "version" "r1")
               "usings" (cql-section
                         (list (cql-object "localIdentifier" "System"
                                           "uri" "urn:hl7-org:elm-types:r1")
                               (qicore-library-using library)))
               "contexts" (cql-section (list context)))))
    (when (qicore-library-version library)
      (setf (gethash "version" identifier) (qicore-library-version library)))
    (flet ((section (name items)
             (when items (setf (gethash name elm) (cql-section items)))))
      (section "includes" (mapcar #'third (qicore-library-includes library)))
      (section "valueSets" (qicore-library-valuesets library))
      (section "parameters" (mapcar #'qicore-parameter-elm (qicore-library-parameters library))))
    (mapc #'qicore-compile-definition (qicore-library-definitions library))
    (setf (gethash "statements" elm)
          (cql-section (cons (qicore-patient (gethash "locator" context))
                             (reverse *qicore-statements*))))
    (cql-object "library" elm)))

(defun compile-qicore-cql (source)
  "Translate a QI-Core 6.0.0 CQL library in the string SOURCE to an ELM document.
The tree has the same representation as that of COMPILE-CQL and suits
YASON:ENCODE. Includes refer to pinned versions by path, and the caller supplies
their ELM. Signal CQL-ERROR for source that is invalid, too large or unsupported."
  (unless (stringp source)
    (cql-fail-at 1 1 "CQL source must be a string"))
  (when (> (length source) +cql-max-characters+)
    (cql-fail-at 1 1 "Source has more than ~D characters" +cql-max-characters+))
  (let ((*cql-tokens* (cql-tokenize source)) (*cql-position* 0) (*cql-depth* 0)
        (*qicore-scope* nil))
    (qicore-library-elm (qicore-parse-library))))
