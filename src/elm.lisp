(in-package #:cqlbase)

;;; Resolve one named definition from CQFramework ELM JSON into a plan.
;;;
;;; JSON objects are EQUAL hash tables with string keys, arrays are vectors,
;;; and JSON null is :NULL. Only the node shapes needed by the first query are
;;; accepted. Any property that is not understood and not empty is an error,
;;; because it may change the result.

(defparameter +fhir-uri+ "http://hl7.org/fhir")
(defparameter +fhir-version+ "4.0.1")

(define-condition elm-error (error)
  ((message :initarg :message :reader elm-error-message)
   (definition :initarg :definition :reader elm-error-definition)
   (path :initarg :path :reader elm-error-path)
   (locator :initarg :locator :initform nil :reader elm-error-locator))
  (:report (lambda (condition stream)
             (format stream "Cannot resolve ~S: ~A (at ~A~@[, CQL ~A~])"
                     (elm-error-definition condition)
                     (elm-error-message condition)
                     (elm-error-path condition)
                     (elm-error-locator condition)))))

(defvar *elm-definition* nil "Requested definition name, used in diagnostics.")

(defun elm-fail (node path control &rest arguments)
  (error 'elm-error
         :message (apply #'format nil control arguments)
         :definition *elm-definition*
         :path path
         :locator (and (hash-table-p node)
                       (let ((locator (gethash "locator" node)))
                         (and (stringp locator) locator)))))

(defun elm-array-p (value)
  (and (vectorp value) (not (stringp value))))

(defun elm-absent-p (value)
  (or (null value) (eq value :null)))

(defun elm-field (object key)
  "Return the value of KEY, or NIL when it is missing or JSON null."
  (let ((value (gethash key object)))
    (if (eq value :null) nil value)))

(defun elm-object (parent key path)
  (let ((value (elm-field parent key)))
    (unless (hash-table-p value)
      (elm-fail parent path "~A must be an object" key))
    value))

(defun elm-string (parent key path)
  (let ((value (elm-field parent key)))
    (unless (and (stringp value) (plusp (length value)))
      (elm-fail parent path "~A must be a non-empty string" key))
    value))

(defun elm-definitions (library section)
  "Return the declarations in SECTION, or an empty vector if it is missing."
  (let ((path (format nil "library.~A" section))
        (container (elm-field library section)))
    (cond ((null container) #())
          ((not (hash-table-p container))
           (elm-fail library path "~A must be an object" section))
          (t (let ((definitions (or (elm-field container "def") #())))
               (unless (and (elm-array-p definitions)
                            (every #'hash-table-p definitions))
                 (elm-fail library path "def must be an array of objects"))
               definitions)))))

(defun elm-find-unique (library section key value description)
  "Find the only declaration whose KEY is VALUE. Return it and its path."
  (let* ((definitions (elm-definitions library section))
         (matches (loop for definition across definitions
                        for index from 0
                        when (equal (elm-field definition key) value)
                          collect index))
         (path (format nil "library.~A.def" section)))
    (cond ((null matches)
           (elm-fail nil path "unknown ~A ~S" description value))
          ((rest matches)
           (elm-fail nil path "ambiguous ~A ~S: ~D declarations"
                     description value (length matches)))
          (t (values (aref definitions (first matches))
                     (format nil "~A[~D]" path (first matches)))))))

(defun elm-check-properties (node path allowed)
  "Reject every non-empty property of NODE that is not known to be safe."
  (loop for key being the hash-keys of node using (hash-value value)
        unless (or (member key allowed :test #'string=)
                   ;; Metadata that never affects evaluation.
                   (member key '("type" "annotation" "localId" "locator"
                                 "resultTypeName" "resultTypeSpecifier"
                                 "signature")
                           :test #'string=)
                   (elm-absent-p value)
                   (and (elm-array-p value) (zerop (length value))))
          do (elm-fail node path "unsupported property ~S~@[ on ~A~]"
                       key (elm-field node "type"))))

(defun elm-expect-node (node path type)
  (let ((actual (elm-field node "type")))
    (unless (equal actual type)
      (elm-fail node path "unsupported ELM node ~A, expected ~A"
                (or actual "without a type") type))))

(defun elm-expect-value (node path key expected)
  (let ((actual (elm-field node key)))
    (unless (equal actual expected)
      (elm-fail node path "unsupported ~A ~:[~S~;(missing)~*~], expected ~S"
                key (null actual) actual expected))))

(defun elm-check-library (library)
  (let ((schema (elm-object library "schemaIdentifier" "library"))
        (path "library.schemaIdentifier"))
    (elm-expect-value schema path "id" "urn:hl7-org:elm")
    (elm-expect-value schema path "version" "r1"))
  ;; Do not trust ELM that carries translation errors. Warnings are harmless.
  (let ((annotations (elm-field library "annotation")))
    (when (elm-array-p annotations)
      (loop for annotation across annotations
            for index from 0
            when (and (hash-table-p annotation)
                      (equal (elm-field annotation "errorSeverity") "error"))
              do (elm-fail annotation
                           (format nil "library.annotation[~D]" index)
                           "CQL translation error: ~A"
                           (or (elm-field annotation "message")
                               "no message")))))
  (multiple-value-bind (using path)
      (elm-find-unique library "usings" "uri" +fhir-uri+ "data model")
    (elm-expect-value using path "version" +fhir-version+)))

(defun elm-resolve-system (library reference path)
  "Resolve a CodeSystemRef through the declarations of LIBRARY."
  ;; CQFramework omits the type because the schema fixes it for Code.system.
  (when (elm-field reference "type")
    (elm-expect-node reference path "CodeSystemRef"))
  (elm-check-properties reference path '("name"))
  (multiple-value-bind (declaration declaration-path)
      (elm-find-unique library "codeSystems" "name"
                       (elm-string reference "name" path) "code system")
    (elm-check-properties declaration declaration-path
                          '("name" "id" "accessLevel"))
    (elm-string declaration "id" declaration-path)))

(defun elm-resolve-retrieve (library retrieve path)
  (elm-expect-node retrieve path "Retrieve")
  (elm-expect-value retrieve path "dataType"
                    (format nil "{~A}Observation" +fhir-uri+))
  (when (elm-field retrieve "templateId")
    (elm-expect-value retrieve path "templateId"
                      (format nil "~A/StructureDefinition/Observation"
                              +fhir-uri+)))
  (elm-expect-value retrieve path "codeProperty" "code")
  (elm-expect-value retrieve path "codeComparator" "~")
  (elm-check-properties retrieve path
                        '("dataType" "templateId" "codeProperty"
                          "codeComparator" "codes"))
  (let* ((codes (elm-object retrieve "codes" path))
         (codes-path (format nil "~A.codes" path)))
    (elm-expect-node codes codes-path "ToList")
    (elm-check-properties codes codes-path '("operand"))
    (let* ((code (elm-object codes "operand" codes-path))
           (code-path (format nil "~A.operand" codes-path)))
      (elm-expect-node code code-path "Code")
      ;; Code equivalence ignores display.
      (elm-check-properties code code-path '("code" "system" "display"))
      (list :operation :exists-observation
            :system (elm-resolve-system
                     library (elm-object code "system" code-path)
                     (format nil "~A.system" code-path))
            :code (elm-string code "code" code-path)))))

(defun resolve-plan (library-json definition)
  "Resolve DEFINITION in a parsed ELM document and return its plan.

The plan is (:OPERATION :EXISTS-OBSERVATION :SYSTEM uri :CODE code): whether the
patient has an Observation with that system and code in one Coding of
Observation.code. Signal ELM-ERROR for anything that has another meaning."
  (let ((*elm-definition* definition))
    (unless (stringp definition)
      (elm-fail nil "library.statements.def" "definition name must be a string"))
    (unless (hash-table-p library-json)
      (elm-fail nil "document" "ELM document must be an object"))
    (let ((library (elm-object library-json "library" "document")))
      (elm-check-library library)
      (multiple-value-bind (statement path)
          (elm-find-unique library "statements" "name" definition "definition")
        (when (elm-field statement "type")
          (elm-expect-node statement path "ExpressionDef"))
        (elm-check-properties statement path
                              '("name" "context" "accessLevel" "expression"))
        (elm-expect-value statement path "context" "Patient")
        (elm-find-unique library "contexts" "name" "Patient" "context")
        (let ((exists (elm-object statement "expression" path))
              (exists-path (format nil "~A.expression" path)))
          (elm-expect-node exists exists-path "Exists")
          (elm-check-properties exists exists-path '("operand"))
          (elm-resolve-retrieve library
                                (elm-object exists "operand" exists-path)
                                (format nil "~A.operand" exists-path)))))))
