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
  (let ((kind (if (equal (elm-field retrieve "dataType") "{http://hl7.org/fhir}Condition")
                  "Condition" "Observation")))
    (elm-expect-value retrieve path "dataType" (format nil "{~A}~A" +fhir-uri+ kind))
  (when (elm-field retrieve "templateId")
    (elm-expect-value retrieve path "templateId"
                      (format nil "~A/StructureDefinition/~A" +fhir-uri+ kind))))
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
      (list :operation (if (equal (elm-field retrieve "dataType") "{http://hl7.org/fhir}Condition")
                           :exists-condition :exists-observation)
            :system (elm-resolve-system
                     library (elm-object code "system" code-path)
                     (format nil "~A.system" code-path))
            :code (elm-string code "code" code-path)))))


(defun elm-pair (node path)
  (elm-check-properties node path '("operand"))
  (let ((args (elm-field node "operand")))
    (unless (and (elm-array-p args) (= 2 (length args)) (every #'hash-table-p args))
      (elm-fail node path "Expected two operands"))
    (values (aref args 0) (aref args 1))))

(defun elm-literal (node path type)
  (elm-expect-node node path "Literal")
  (elm-check-properties node path '("valueType" "value"))
  (elm-expect-value node path "valueType" (format nil "{urn:hl7-org:elm-types:r1}~A" type))
  (elm-string node "value" path))

(defun elm-date (node path)
  (elm-expect-node node path "DateTime")
  (let ((parts '("year" "month" "day" "hour" "minute" "second" "millisecond")))
    (elm-check-properties node path (cons "timezoneOffset" parts))
    (unless (equal "0.0" (elm-literal (elm-object node "timezoneOffset" path) path "Decimal"))
      (elm-fail node path "Expected UTC interval bounds"))
    (apply #'instant-ms
           (loop for key in parts
                 collect (parse-integer (elm-literal (elm-object node key path) path "Integer"))))))

(defun elm-property (node path name)
  (elm-expect-node node path "Property")
  (elm-expect-value node path "path" name)
  (elm-check-properties node path '("path" "source"))
  (elm-object node "source" path))

(defun check-cast (node path alias field type)
  (elm-expect-node node path "As")
  (elm-check-properties node path '("operand" "strict" "asTypeSpecifier"))
  (elm-expect-value node path "strict" 'yason:false)
  (let ((property (elm-object node "operand" path))
        (spec (elm-object node "asTypeSpecifier" path)))
    (elm-expect-node property path "Property")
    (elm-check-properties property path '("path" "scope"))
    (elm-expect-value property path "path" field)
    (elm-expect-value property path "scope" alias)
    (elm-expect-node spec path "NamedTypeSpecifier")
    (elm-check-properties spec path '("name"))
    (elm-expect-value spec path "name" (format nil "{~A}~A" +fhir-uri+ type))))

(defun elm-filter (node path alias)
  (let ((op (elm-string node "type" path)))
    (multiple-value-bind (left right) (elm-pair node path)
      (cond
        ((equal op "And")
         (list :and (elm-filter left path alias) (elm-filter right path alias)))
        ((equal op "In")
         (check-cast (elm-property left path "value") path alias "effective" "dateTime")
         (elm-expect-node right path "Interval")
         (elm-check-properties right path '("lowClosed" "highClosed" "low" "high"))
         (dolist (key '("lowClosed" "highClosed"))
           (elm-expect-value right path key 'yason:true))
         (list :during (elm-date (elm-object right "low" path) path)
                       (elm-date (elm-object right "high" path) path)))
        ((member op '("Equal" "GreaterOrEqual") :test #'equal)
         (let* ((value (elm-property left path "value"))
                (key (elm-string value "path" path)))
           (check-cast (elm-property value path key) path alias "value" "Quantity")
           (cond ((and (equal op "Equal") (member key '("system" "code") :test #'equal))
                  (list :equal (coerce key 'simple-string) (elm-literal right path "String")))
                 ((and (equal op "GreaterOrEqual") (equal key "value"))
                  (list :at-least (decimal-value (elm-literal right path "Decimal"))))
                 (t (elm-fail node path "Unsupported quantity predicate on ~A" key)))))
        (t (elm-fail node path "unsupported ELM node ~A" op))))))

(defun elm-query (library query path)
  (elm-check-properties query path '("source" "where"))
  (let ((sources (elm-field query "source")))
    (unless (and (elm-array-p sources) (= 1 (length sources)) (hash-table-p (aref sources 0)))
      (elm-fail query path "unsupported ELM node Query without one source"))
    (let* ((source (aref sources 0))
           (alias (elm-string source "alias" path))
           (plan (elm-resolve-retrieve library (elm-object source "expression" path) path)))
      (elm-check-properties source path '("expression" "alias"))
      (unless (eq (getf plan :operation) :exists-observation)
        (elm-fail query path "Only Observation supports where"))
      (append plan (list :where (elm-filter (elm-object query "where" path)
                                            (format nil "~A.where" path) alias))))))

(defun elm-source (library source path)
  (if (equal (elm-field source "type") "Query")
      (elm-query library source path)
      (elm-resolve-retrieve library source path)))

(defun elm-count (library node path)
  (elm-check-properties node path '("source"))
  (let ((source (elm-object node "source" path)))
    (if (and (equal (elm-field source "type") "Retrieve") (not (elm-field source "codes")))
        (progn
          (elm-check-properties source path '("dataType" "templateId"))
          (elm-expect-value source path "dataType" "{http://hl7.org/fhir}Observation")
          (elm-expect-value source path "templateId" "http://hl7.org/fhir/StructureDefinition/Observation")
          '(:operation :observation-count))
        (let ((plan (elm-source library source (format nil "~A.source" path))))
          (unless (eq (getf plan :operation) :exists-observation)
            (elm-fail node path "Only Observation counts are supported"))
          (list :operation :observation-count :source plan)))))

;; The prepared tree keeps types and diagnostics separate from physical indexes.
;; A read leaf carries the same posting descriptor used by the storage layer.
(defstruct (expression (:constructor %expression (op type path locator data left right)))
  op type path locator data left right)

(defun scalar-type (node path name)
  (cond ((equal name "{urn:hl7-org:elm-types:r1}Boolean") :boolean)
        ((equal name "{urn:hl7-org:elm-types:r1}Integer") :integer)
        (t (elm-fail node path "Unsupported scalar type ~S" name))))

(defun scalar-literal (node path type)
  (let ((text (elm-string node "value" path)))
    (ecase type
      (:boolean (cond ((equal text "true") t) ((equal text "false") nil)
                      (t (elm-fail node path "Invalid Boolean literal"))))
      (:integer
       (unless (and (<= (length text) 10) (every (lambda (c) (char<= #\0 c #\9)) text)
                    (<= (parse-integer text) 2147483647))
         (elm-fail node path "Expected nonnegative Integer literal"))
       (parse-integer text)))))

(defparameter +binary-operators+
  '(("And" . :and) ("Or" . :or) ("Equal" . :equal)
    ("Less" . :less) ("LessOrEqual" . :less-equal)
    ("Greater" . :greater) ("GreaterOrEqual" . :greater-equal)))

(defun check-operand-types (node path op a b)
  (let ((left (expression-type a)) (right (expression-type b)))
    (unless (case op
              ((:and :or) (and (member left '(:boolean :null)) (member right '(:boolean :null))))
              (:equal (or (eq left right) (eq left :null) (eq right :null)))
              (t (and (member left '(:integer :null)) (member right '(:integer :null)))))
      (elm-fail node path "Incompatible operands for ~A: ~A and ~A" op left right))))

(defun lower-elm (library-json definition)
  "Type-check the selected definition and lower it to a patient-local expression."
  (let ((*elm-definition* definition) (remaining 4096))
    (unless (stringp definition)
      (elm-fail nil "definition" "definition name must be a string"))
    (unless (hash-table-p library-json)
      (elm-fail nil "document" "ELM document must be an object"))
    (let ((library (elm-object library-json "library" "document")))
      (elm-check-library library)
      (elm-find-unique library "contexts" "name" "Patient" "context")
      (labels
          ((statement (name seen depth)
             (when (member name seen :test #'equal) (elm-fail nil name "Circular expression reference"))
             (multiple-value-bind (def path)
                 (elm-find-unique library "statements" "name" name "definition")
               (when (elm-field def "type") (elm-expect-node def path "ExpressionDef"))
               (elm-check-properties def path '("name" "context" "accessLevel" "expression"))
               (elm-expect-value def path "context" "Patient")
               (resolve (elm-object def "expression" path) (format nil "~A.expression" path)
                        (cons name seen) depth)))
           (resolve (node path seen depth)
             (when (or (> depth 512) (minusp (decf remaining)))
               (elm-fail node path "Expression expansion limit exceeded"))
             (let* ((type (elm-field node "type"))
                    (binary (cdr (assoc type +binary-operators+ :test #'equal)))
                    (child (format nil "~A.operand" path)))
               (flet ((make (op result &optional data a b)
                        (%expression op result path (elm-field node "locator") data a b))
                      (operand ()
                        (resolve (elm-object node "operand" path) child seen (1+ depth))))
                 (cond
                   ((equal type "ExpressionRef")
                    (elm-check-properties node path '("name"))
                    (statement (elm-string node "name" path) seen (1+ depth)))
                   ((equal type "Count")
                    (make :read :integer (elm-count library node path)))
                   ((equal type "Literal")
                    (elm-check-properties node path '("valueType" "value"))
                    (let ((kind (scalar-type node path (elm-field node "valueType"))))
                      (make :literal kind (scalar-literal node path kind))))
                   ((equal type "Null")
                    (elm-check-properties node path nil)
                    (make :literal :null :null))
                   ((equal type "As")
                    ;; CQFramework inserts As(Null) when an operand needs a type.
                    (elm-check-properties node path '("asType" "operand" "strict"))
                    (let ((arg (operand)))
                      (unless (and (eq (expression-type arg) :null)
                                   (member (elm-field node "strict") '(nil yason:false)))
                        (elm-fail node path "Only implicit casts of null are supported"))
                      (make :literal (scalar-type node path (elm-field node "asType")) :null)))
                   (binary
                    (multiple-value-bind (a b) (elm-pair node path)
                      (let ((left (resolve a (concatenate 'string child "[0]") seen (1+ depth)))
                            (right (resolve b (concatenate 'string child "[1]") seen (1+ depth))))
                        (check-operand-types node path binary left right)
                        (make binary :boolean nil left right))))
                   ((member type '("Not" "IsNull") :test #'equal)
                    (elm-check-properties node path '("operand"))
                    (let ((arg (operand)))
                      (when (and (equal type "Not") (not (member (expression-type arg) '(:boolean :null))))
                        (elm-fail node path "Not requires a Boolean"))
                      (make (if (equal type "Not") :not :is-null) :boolean nil arg)))
                   (t
                    (elm-expect-node node path "Exists")
                    (elm-check-properties node path '("operand"))
                    (make :read :boolean (elm-source library (elm-object node "operand" path) child))))))))
        (statement definition nil 0)))))

(defun expression-plan (expr)
  "Stable, location-free form for differential tests and the original scan tools."
  (let ((op (expression-op expr)) (a (expression-left expr)) (b (expression-right expr)))
    (cond
      ((eq op :read) (expression-data expr))
      ((eq op :literal) (list :operation op :value (expression-data expr)))
      ((null b) (list :operation op :operand (expression-plan a)))
      ((and (eq op :greater-equal) (eq (expression-op a) :read)
            (eq (expression-op b) :literal) (integerp (expression-data b)))
       (list :operation :count-at-least :count (expression-data a) :minimum (expression-data b)))
      (t (list :operation op :left (expression-plan a) :right (expression-plan b))))))

(defun resolve-plan (library-json definition)
  (expression-plan (lower-elm library-json definition)))
