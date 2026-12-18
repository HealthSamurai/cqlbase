(in-package #:cqlbase)

(defstruct bound-definition set library name types)

(defun patient-field (type)
  "Single-valued R4 links for the supported Patient-context retrieves."
  (cond ((equal type "Patient") "id")
        ((equal type "Coverage") "beneficiary")
        ((equal type "Task") "for")
        ((member type '("AllergyIntolerance" "Claim" "ExplanationOfBenefit" "Immunization"
                        "RelatedPerson" "FamilyMemberHistory")
                 :test #'equal) "patient")
        ((member type '("CarePlan" "CareTeam" "ClinicalImpression" "Condition" "DeviceRequest"
                        "DiagnosticReport" "DocumentReference" "Encounter"
                        "Flag" "Goal" "List" "MedicationAdministration" "MedicationDispense"
                        "MedicationRequest" "MedicationStatement" "Observation" "Procedure"
                        "QuestionnaireResponse" "RiskAssessment" "ServiceRequest" "Specimen")
                 :test #'equal) "subject")))

(defun resource-patient (record &optional required-types)
  (let* ((type (j record "resourceType")) (field (patient-field type))
         (ref (and field (j (j record field) "reference"))))
    (cond ((equal type "Patient") (j record "id"))
          ((or (member type required-types :test #'equal)
               (and (stringp ref) (uiop:string-prefix-p "Patient/" ref)))
           (patient-id ref)))))

(defun expression-resource-types (expr)
  (when (eq :resources (expression-op expr))
    (bound-definition-types (expression-data expr))))

(defun group-resources (db expr &optional patient charge)
  ;; Preserve key order on overlays as well as immutable files. A point
  ;; evaluation retains only one person's data even for a large base.
  (let ((groups (make-hash-table :test 'equal))
        (types (expression-resource-types expr)))
    (map-originals db
      (lambda (key json)
        (when (member (subseq key 0 (position #\/ key)) types :test #'equal)
          (let* ((item (parse-document json :exact-decimals t))
                 (id (if (equal "Medication" (j item "resourceType")) :global (resource-patient item types))))
            (unless (or (eq id :global) (nth-value 1 (patient-total db id)))
              (error "Unresolved patient ~S for ~A" id key))
            (when (or (eq id :global) (not patient) (equal id patient))
              (when charge (funcall charge item))
              (push item (gethash id groups)))))))
    (maphash (lambda (key rows) (setf (gethash key groups) (coerce (nreverse rows) 'vector))) groups)
    groups))

(defun run-definition (expr groups id)
  (let* ((plan (expression-data expr))
         (*library-set* (bound-definition-set plan))
         (*resources* (gethash id groups #()))
         (*global-resources* (gethash :global groups #()))
         (*memo* (make-hash-table))
         (*remaining-steps* 1000000)
         (value (qi-definition (bound-definition-library plan) (bound-definition-name plan))))
    (case (expression-type expr)
      (:list (if (eq value :null) value (coerce value 'vector)))
      (:boolean (unless (member value '(t nil :null)) (error "Expected a Boolean result")) value)
      (otherwise value))))

(defun collection-result (reader expr patient count all-values)
  (let ((boolean (eq :boolean (expression-type expr))))
    (when (and count (not boolean)) (error "--count requires a Boolean expression."))
    (when (and patient (not (nth-value 1 (patient-total reader patient))))
      (error 'unknown-patient :id patient))
    (let ((groups (group-resources reader expr patient))
          (table (when (or all-values (not boolean)) (make-hash-table :test 'equal)))
          (matches nil) (n 0))
      (flet ((value (id) (run-definition expr groups id)))
        (when patient (return-from collection-result (value patient)))
        (map-current-patients
         reader (database-counts reader)
         (lambda (id total)
           (declare (ignore total))
           (let ((v (value id)))
             (cond (table (setf (gethash (copy-seq id) table) v))
                   ((eq t v) (if count (incf n) (push (copy-seq id) matches)))))))
        (cond (table table) (count n) (t (coerce (nreverse matches) 'vector)))))))

(defun check-resource-retrieve (node)
  (elm-check-properties node "Retrieve" '("dataType" "templateId" "codeProperty" "codes" "codeComparator"))
  (let* ((type (elm-string node "dataType" "Retrieve"))
         (prefix "{http://hl7.org/fhir}")
         (name (and (uiop:string-prefix-p prefix type) (subseq type (length prefix)))))
    (unless (nth-value 1 (gethash name *fhir-cql-code-paths*))
      (error "Unsupported resource type ~A" type))
    (unless (or (patient-field name) (equal name "Medication"))
      (error "Unsupported patient link for ~A" name))
    (cond ((j node "codes")
           (unless (and (member (j node "codeProperty") '("code" "type" "medication" "category") :test #'equal)
                        (member (j node "codeComparator" "in") '("in" "~") :test #'equal))
             (error "Unsupported resource code filter")))
          ((or (j node "codeProperty") (j node "codeComparator"))
           (error "Missing resource code filter")))
    name))

(defun definition-type (lib name)
  "Resolve references before reading any data, including on an empty population."
  (let ((state (make-hash-table)) (remaining 16384) (types nil))
    (labels
        ((check (owner node depth)
           (when (or (> depth 256) (minusp (decf remaining))) (error "Expression limit exceeded"))
           (let ((type (j node "type")) (next (1+ depth)))
             (cond
               ((elm-array-p node) (map nil (lambda (item) (check owner item next)) node))
               ((not (hash-table-p node)) nil)
               ((equal type "ExpressionRef")
                (definition (target-lib owner node) (j node "name") next))
               ((equal type "ValueSetRef") (terminology owner node) :codes)
               ((member type '("CodeRef" "Code") :test #'equal) (declared-code owner node) :code)
               (t
                (cond
                  ((equal type "Retrieve") (pushnew (check-resource-retrieve node) types :test #'equal))
                  ((equal type "Interval")
                   (elm-check-properties node type '("low" "high" "lowClosed" "highClosed"
                                                     "lowClosedExpression" "highClosedExpression"))
                   (unless (and (eq 'yason:true (j node "lowClosed" 'yason:true))
                                (eq 'yason:true (j node "highClosed" 'yason:true)))
                     (error "Unsupported open interval")))
                  ((member type '("Exists" "IsNull" "Not" "And" "Or" "Implies" "Equal" "Equivalent"
                                  "Less" "Greater" "GreaterOrEqual" "LessOrEqual" "Union" "Flatten"
                                  "ToList" "ToDecimal" "SingletonFrom") :test #'equal)
                   (elm-check-properties node type '("operand")))
                  ((equal type "Count") (elm-check-properties node type '("source")))
                  ((equal type "Query")
                   (elm-check-properties node "Query" '("source" "where" "return" "relationship" "sort"))
                   (unless (= 1 (length (j node "source"))) (error "Expected one query source")))
                  ((equal type "FunctionRef")
                   (let ((target (target-lib owner node)))
                     (unless (if (eq target *r4-primitives*)
                                 (member (j node "name") +primitive-conversions+ :test #'equal)
                                 (find (j node "name") (elm-definitions target "statements")
                                       :key (lambda (d) (j d "name")) :test #'equal))
                       (error "Missing function ~A" (j node "name")))))
                  ((member type '("InValueSet" "AnyInValueSet") :test #'equal)
                   (terminology owner (j node "valueset")))
                  ((equal type "ParameterRef")
                   (qi-declaration (target-lib owner node) "parameters" (j node "name")))
                  ((and type
                        (not (member type
                                     '("AliasRef" "OperandRef" "IdentifierRef" "Property" "Exists" "IsNull" "Not"
                                       "Count" "List" "ToList" "ToDecimal" "DateTime" "Flatten" "And" "Or" "Implies" "Literal" "Null" "Case"
                                       "Is" "As" "Equal" "Equivalent" "Less" "Greater" "GreaterOrEqual" "LessOrEqual"
                                       "ToConcept" "In" "InValueSet" "With" "Union" "SingletonFrom" "Interval" "Last"
                                       "Quantity" "Subtract" "CalculateAgeAt" "DateFrom" "ToDateTime" "Split" "Start"
                                       "End" "SameOrBefore" "IncludedIn" "Overlaps" "ByExpression" "ByColumn")
                                     :test #'equal)))
                   (error "Unsupported ELM node ~A" type)))
                (maphash (lambda (key value)
                           (unless (member key '("annotation" "signature" "resultTypeSpecifier" "asTypeSpecifier"
                                                 "isTypeSpecifier") :test #'equal)
                             (when (or (hash-table-p value) (elm-array-p value)) (check owner value next))))
                         node)
                (cond ((member type '("Retrieve" "Query" "Union" "List" "ToList" "Flatten") :test #'equal) :list)
                      ((member type '("Exists" "IsNull" "Not" "And" "Or" "Implies" "Equal" "Equivalent"
                                      "Less" "Greater" "LessOrEqual" "GreaterOrEqual" "Is" "In" "InValueSet" "AnyInValueSet"
                                      "SameOrBefore" "IncludedIn" "Overlaps") :test #'equal) :boolean)
                      ((equal type "Count") :integer)
                      ((equal type "Null") :null)
                      ((equal type "Literal")
                       (cond ((search "String" (j node "valueType")) :string)
                             ((search "Decimal" (j node "valueType")) :decimal)
                             (t (scalar-type node "Literal" (j node "valueType")))))
                      (t :value))))))
         (definition (owner label depth)
           (let* ((def (qi-declaration owner "statements" label))
                  (prior (gethash def state)))
             (when (eq prior :visiting) (error "Circular expression reference ~S" label))
             (unless (and (equal (j def "context") "Patient")
                          (equal (j def "type" "ExpressionDef") "ExpressionDef"))
               (error "Expected a Patient context expression ~A" label))
             (or prior
                 (progn (setf (gethash def state) :visiting)
                        (setf (gethash def state)
                              (check owner (elm-object def "expression" label) (1+ depth))))))))
      (values (definition lib name 0) types))))

(defun prepare-definition (set name &key library version)
  "Prepare a patient definition from a previously bound local library graph."
  (let* ((*library-set* set) (*elm-definition* name)
         (lib (if library
                  (let ((index (make-hash-table :test 'equal)))
                    (loop for item being the hash-keys of (library-set-models set)
                          do (setf (gethash (library-key item) index) item))
                    (version-match index library version "library"))
                  (library-set-root set))))
    (multiple-value-bind (type types) (definition-type lib name)
      (let ((plan (make-bound-definition :set set :library lib :name (copy-seq name) :types types)))
        (%prepare (%expression :resources type name nil plan nil nil))))))

(defun describe-definition (expr)
  (let* ((plan (expression-data expr)) (lib (bound-definition-library plan))
         (set (bound-definition-set plan)))
    (cql-object "library" (first (library-key lib)) "version" (or (second (library-key lib)) 'yason:null)
                "model" (coerce (gethash lib (library-set-models set)) 'vector)
                "definition" (bound-definition-name plan))))
