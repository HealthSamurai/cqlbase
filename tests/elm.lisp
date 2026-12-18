(in-package #:cqlbase)

;;; Run with (TEST-ELM original variant), where both arguments are parsed ELM
;;; documents. ORIGINAL comes from examples/Cohort.cql. VARIANT comes from a
;;; copy with code 718-7 and the definition renamed to OtherPopulation.

(defun elm-test-object (&rest fields)
  (let ((object (make-hash-table :test #'equal)))
    (loop for (key value) on fields by #'cddr
          do (setf (gethash key object) value))
    object))

(defun elm-test-copy (value)
  (cond ((hash-table-p value)
         (let ((copy (make-hash-table :test #'equal)))
           (maphash (lambda (key item)
                      (setf (gethash key copy) (elm-test-copy item)))
                    value)
           copy))
        ((elm-array-p value) (map 'vector #'elm-test-copy value))
        (t value)))

(defun elm-test-get (value &rest path)
  "Follow PATH. An integer selects an element, a (key name) list finds one."
  (dolist (step path value)
    (setf value
          (etypecase step
            (string (gethash step value))
            (integer (aref value step))
            (cons (find (second step) value :test #'equal
                        :key (lambda (item) (gethash (first step) item))))))
    (assert value () "Test fixture has no ~S" step)))

(defun elm-test-plan (label expected document definition)
  (let ((actual (resolve-plan document definition)))
    (assert (equal expected actual) ()
            "~A: expected ~S, got ~S" label expected actual)))

(defun elm-test-failure (label document definition &rest fragments)
  "Require an ELM-ERROR whose report contains every fragment."
  (let ((report (handler-case
                    (let ((plan (resolve-plan document definition)))
                      (error "~A: expected a failure, got ~S" label plan))
                  (elm-error (condition) (princ-to-string condition)))))
    (dolist (fragment fragments)
      (assert (search fragment report) ()
              "~A: expected ~S in ~S" label fragment report))))

(defun test-elm (original-json variant-json)
  (let* ((name "InInitialPopulation")
         (statement `("library" "statements" "def" ("name" ,name)))
         (exists (append statement '("expression")))
         (retrieve (append exists '("operand")))
         (code (append retrieve '("codes" "operand")))
         (loinc '("library" "codeSystems" "def" ("name" "LOINC")))
         (using `("library" "usings" "def" ("uri" "http://hl7.org/fhir")))
         (plan '(:operation :exists-observation
                 :system "http://loinc.org" :code "17861-6")))
    (labels ((changed (path key value)
               (let ((copy (elm-test-copy original-json)))
                 (setf (gethash key (apply #'elm-test-get copy path)) value)
                 copy))
             (passes (label path key value &optional (expected plan))
               (elm-test-plan label expected (changed path key value) name))
             (fails (label path key value &rest fragments)
               (apply #'elm-test-failure label (changed path key value) name
                      fragments)))
      ;; The plan comes from the ELM.
      (elm-test-plan "original" plan original-json name)
      (elm-test-plan "variant"
                     '(:operation :exists-observation
                       :system "http://loinc.org" :code "718-7")
                     variant-json "OtherPopulation")
      (passes "code system URI comes from its declaration"
              loinc "id" "urn:example:codes"
              '(:operation :exists-observation
                :system "urn:example:codes" :code "17861-6"))

      ;; Differences that cannot change the result.
      (passes "display" code "display" "Calcium")
      (passes "null filter" retrieve "dateRange" :null)
      (passes "missing template" retrieve "templateId" :null)
      (passes "locator" retrieve "locator" "7:3-7:48")
      (passes "explicit reference type"
              (append code '("system")) "type" "CodeSystemRef")
      (passes "translator warning" '("library") "annotation"
              (vector (elm-test-object "errorSeverity" "warning"
                                       "message" "careful")))

      ;; Names.
      (elm-test-failure "unknown definition" original-json "Missing"
                        "unknown definition \"Missing\""
                        "library.statements.def")
      (elm-test-failure "old name in variant" variant-json name
                        "unknown definition" name)
      (elm-test-failure "names are case-sensitive" original-json
                        "ininitialpopulation" "unknown definition")
      (elm-test-failure "definition is not a string" original-json nil
                        "must be a string")
      (fails "unknown code system" (append code '("system")) "name" "SNOMED"
             "unknown code system \"SNOMED\"" "library.codeSystems.def")
      (fails "code system from another library"
             (append code '("system")) "libraryName" "Shared"
             "unsupported property \"libraryName\"")
      (let ((copy (elm-test-copy original-json)))
        (setf (gethash "def" (elm-test-get copy "library" "statements"))
              (concatenate 'vector
                           (elm-test-get copy "library" "statements" "def")
                           (list (apply #'elm-test-get copy statement))))
        (elm-test-failure "duplicate definition" copy name
                          "ambiguous definition"))

      ;; Model, context, and translation status.
      (fails "other FHIR version" using "version" "5.0.0"
             "unsupported version \"5.0.0\"" "library.usings.def[")
      (fails "missing FHIR version" using "version" :null
             "unsupported version (missing)")
      (fails "other data model" using "uri" "http://example.org"
             "unknown data model")
      (fails "other ELM version" '("library" "schemaIdentifier") "version" "r2"
             "unsupported version \"r2\"")
      (fails "population context" statement "context" "Unfiltered"
             "unsupported context \"Unfiltered\"")
      (fails "undeclared context" '("library" "contexts") "def" (vector)
             "unknown context \"Patient\"")
      (fails "failed translation" '("library") "annotation"
             (vector (elm-test-object "errorSeverity" "error"
                                      "message" "Could not resolve X"))
             "CQL translation error: Could not resolve X"
             "library.annotation[0]")

      ;; Unsupported nodes name the node and its location.
      (elm-test-failure "implicit Patient definition" original-json "Patient"
                        "unsupported ELM node SingletonFrom"
                        "library.statements.def[0].expression")
      (fails "function" statement "type" "FunctionDef"
             "unsupported ELM node FunctionDef")
      (fails "unsupported unary operator" statement "expression"
             (elm-test-object "type" "IsFalse" "locator" "7:3-7:10"
                              "operand" (apply #'elm-test-get original-json
                                               exists))
             "unsupported ELM node IsFalse" ".expression" "CQL 7:3-7:10")
      (fails "query" exists "operand" (elm-test-object "type" "Query")
             "unsupported ELM node Query" ".expression.operand")
      (fails "value set" retrieve "codes"
             (elm-test-object "type" "ValueSetRef" "name" "Labs")
             "unsupported ELM node ValueSetRef" ".operand.codes")
      (fails "code reference" (append retrieve '("codes")) "operand"
             (elm-test-object "type" "CodeRef" "name" "Calcium")
             "unsupported ELM node CodeRef" ".codes.operand")
      (fails "node without a type" exists "type" :null
             "unsupported ELM node without a type")

      ;; Retrieve details that can change the result.
      (fails "resource type" retrieve "dataType"
             "{http://hl7.org/fhir}Procedure" "unsupported dataType")
      (fails "profile" retrieve "templateId" "http://example.org/Profile"
             "unsupported templateId")
      (fails "code path" retrieve "codeProperty" "category"
             "unsupported codeProperty \"category\"")
      (fails "comparator" retrieve "codeComparator" "in"
             "unsupported codeComparator \"in\"")
      (fails "no code filter" retrieve "codes" :null
             "codes must be an object")
      (fails "date filter" retrieve "dateRange"
             (elm-test-object "type" "Interval")
             "unsupported property \"dateRange\"" "on Retrieve")
      (dolist (key '("include" "codeFilter" "dateFilter" "otherFilter"))
        (fails key retrieve key (vector (elm-test-object "property" "status"))
               (format nil "unsupported property ~S" key)))
      (fails "context relationship" retrieve "context"
             (elm-test-object "type" "ExpressionRef")
             "unsupported property \"context\"")
      (fails "unknown property" exists "futureModifier" "x"
             "unsupported property \"futureModifier\"")
      (fails "code system version" loinc "version" "2.77"
             "unsupported property \"version\"")

      ;; Malformed input.
      (fails "empty code" code "code" "" "code must be a non-empty string")
      (fails "missing URI" loinc "id" :null "id must be a non-empty string")
      (fails "operand is an array" exists "operand" (vector)
             "operand must be an object")
      (elm-test-failure "missing library" (elm-test-object) name
                        "library must be an object")
      (elm-test-failure "not an object" (vector) name
                        "ELM document must be an object")))
  t)
