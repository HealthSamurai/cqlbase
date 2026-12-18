(in-package #:cqlbase)

;;; Load after src/qicore-cql.lisp and run (TEST-QICORE-CQL). It reads no files.
;;; All names, value sets and expressions are synthetic.

(defparameter +qicore-test-header+
  "library Synthetic version '1.2.3'
using QICore version '6.0.0'
include FHIRHelpers version '4.4.000' called FHIRHelpers
include Status version '1.15.000' called State
include QICoreCommon version '4.0.000'
include Hospice version '6.18.000' called Hospice
include AdultOutpatientEncounters version '4.19.000' called Visits
valueset \"Synthetic Codes\": 'http://example.org/ValueSet/synthetic'
parameter \"Period\" Interval<DateTime> default Interval[@2025-01-01T00:00:00.000Z, @2026-01-01T00:00:00.000Z)
parameter Open Interval<DateTime>
context Patient
")

(defun qicore-test-source (&rest lines)
  "Append LINES to the header. The first one is line 12."
  (format nil "~A~{~A~%~}" +qicore-test-header+ lines))

(defun qicore-test-equal (label expected actual)
  (assert (equal expected actual) () "~A: expected ~S, got ~S" label expected actual))

(defun qicore-test-get (value &rest path)
  (dolist (step path value)
    (setf value (if (integerp step) (aref value step) (gethash step value)))))

(defun qicore-test-library (&rest lines)
  "Compile LINES. Also require that the document survives JSON."
  (let ((document (compile-qicore-cql (apply #'qicore-test-source lines))))
    (qicore-test-equal "JSON round trip" (qicore-test-tree document)
                       (qicore-test-tree (parse-document (with-output-to-string (out)
                                                           (yason:encode document out)))))
    (gethash "library" document)))

(defun qicore-test-tree (value)
  "Convert a complete document to lists with sorted keys."
  (typecase value
    (hash-table (sort (loop for key being the hash-keys of value using (hash-value member)
                            collect (cons key (qicore-test-tree member)))
                      #'string< :key #'car))
    (string (coerce value '(simple-array character (*))))
    (vector (cons :array (map 'list #'qicore-test-tree value)))
    (t value)))

(defun qicore-test-type (name)
  (subseq name (1+ (position #\} name))))

(defun qicore-test-form (elm)
  "Show an expression as a short list, without locators."
  (flet ((get-value (key) (gethash key elm))
         (specifier (named other)
           (let ((name (gethash named elm)))
             (if name
                 (qicore-test-type name)
                 (qicore-test-specifier (gethash other elm))))))
    (let ((type (get-value "type")) (operand (get-value "operand")))
      (flet ((is (&rest names) (member type names :test #'string=)))
        (cond
          ((is "Literal") (get-value "value"))
          ((is "Quantity") (list "Quantity" (get-value "value") (get-value "unit")))
          ((is "Property") (list "Property" (get-value "path")
                                 (or (get-value "scope") (qicore-test-form (get-value "source")))))
          ((is "Retrieve") (list* "Retrieve" (qicore-test-type (get-value "dataType"))
                                  (and (get-value "codes")
                                       (list (get-value "codeProperty") (get-value "codeComparator")
                                             (qicore-test-get elm "codes" "name")))))
          ((is "Interval") (list "Interval" (eq 'yason:true (get-value "lowClosed"))
                                 (qicore-test-form (get-value "low")) (qicore-test-form (get-value "high"))
                                 (eq 'yason:true (get-value "highClosed"))))
          ((is "DateTime") (list "DateTime" (qicore-test-get elm "year" "value")))
          ((is "Query")
           (let ((source (aref (get-value "source") 0)))
             (list* "Query" (gethash "alias" source) (qicore-test-form (gethash "expression" source))
                    (and (get-value "where") (list (qicore-test-form (get-value "where")))))))
          ((is "Case")
           (list "Case" (map 'list (lambda (item)
                                     (list (qicore-test-form (gethash "when" item))
                                           (qicore-test-form (gethash "then" item))))
                             (get-value "caseItem"))
                 (qicore-test-form (get-value "else"))))
          ((is "Is") (list "Is" (specifier "isType" "isTypeSpecifier") (qicore-test-form operand)))
          ((is "As") (list "As" (specifier "asType" "asTypeSpecifier") (qicore-test-form operand)))
          (t (append (list type) (and (get-value "precision") (list (get-value "precision")))
                     (and (get-value "libraryName") (list (get-value "libraryName")))
                     (and (get-value "name") (list (get-value "name")))
                     (cond ((null operand) nil)
                           ((hash-table-p operand) (list (qicore-test-form operand)))
                           (t (map 'list #'qicore-test-form operand))))))))))

(defun qicore-test-specifier (elm)
  (let ((type (gethash "type" elm)))
    (cond ((string= type "NamedTypeSpecifier") (qicore-test-type (gethash "name" elm)))
          ((string= type "ListTypeSpecifier")
           (list "List" (qicore-test-specifier (gethash "elementType" elm))))
          ((string= type "IntervalTypeSpecifier")
           (list "Interval" (qicore-test-specifier (gethash "pointType" elm))))
          (t (cons "Choice" (map 'list #'qicore-test-specifier (gethash "choice" elm)))))))

(defun qicore-test-definition (library name)
  (find name (qicore-test-get library "statements" "def")
        :key (lambda (statement) (gethash "name" statement)) :test #'string=))

(defun qicore-test-expression (text &rest more)
  "Compile TEXT as the definition R, followed by the lines MORE."
  (qicore-test-form
   (gethash "expression" (qicore-test-definition
                          (apply #'qicore-test-library (format nil "define R: ~A" text) more) "R"))))

(defun qicore-test-where (source condition)
  (fourth (qicore-test-expression (format nil "~A X where ~A" source condition))))

(defun qicore-test-error (label source position &rest fragments)
  "Require a CQL-ERROR at POSITION whose report has FRAGMENTS."
  (let ((report (handler-case (progn (compile-qicore-cql source) nil)
                  (cql-error (condition) (princ-to-string condition)))))
    (assert report () "~A: expected a CQL error" label)
    (let ((prefix (format nil "CQL ~A: " position)))
      (assert (eql 0 (search prefix report)) () "~A: expected ~S in ~S" label prefix report))
    (dolist (fragment fragments)
      (assert (search fragment report) () "~A: expected ~S in ~S" label fragment report))))

(defun qicore-test-document ()
  (let ((library (qicore-test-library "define First:" "  exists Second" "define Second: [Encounter]")))
    (flet ((at (&rest path) (apply #'qicore-test-get library path)))
      (qicore-test-equal "library" '("Synthetic" "1.2.3")
                         (list (at "identifier" "id") (at "identifier" "version")))
      (qicore-test-equal "model" '("QICore" "http://hl7.org/fhir" "6.0.0" "2:1-2:28")
                         (loop for key in '("localIdentifier" "uri" "version" "locator")
                               collect (at "usings" "def" 1 key)))
      (qicore-test-equal "includes"
                         '(("FHIRHelpers" "FHIRHelpers" "4.4.000") ("State" "Status" "1.15.000")
                           ("QICoreCommon" "QICoreCommon" "4.0.000") ("Hospice" "Hospice" "6.18.000")
                           ("Visits" "AdultOutpatientEncounters" "4.19.000"))
                         (map 'list (lambda (include)
                                      (loop for key in '("localIdentifier" "path" "version")
                                            collect (gethash key include)))
                              (at "includes" "def")))
      (qicore-test-equal "value set" '("Synthetic Codes" "http://example.org/ValueSet/synthetic")
                         (list (at "valueSets" "def" 0 "name") (at "valueSets" "def" 0 "id")))
      (qicore-test-equal "parameter default" '("Interval" t ("DateTime" "2025") ("DateTime" "2026") nil)
                         (qicore-test-form (at "parameters" "def" 0 "default")))
      (qicore-test-equal "parameter type" '("Interval" "DateTime")
                         (qicore-test-specifier (at "parameters" "def" 0 "parameterTypeSpecifier")))
      (assert (not (nth-value 1 (gethash "default" (at "parameters" "def" 1)))))
      ;; A definition follows those it refers to.
      (qicore-test-equal "statements" '(("Patient" "11:1-11:15") ("Second" "14:1-14:26") ("First" "12:1-13:15"))
                         (map 'list (lambda (statement)
                                      (list (gethash "name" statement) (gethash "locator" statement)))
                              (at "statements" "def")))
      (qicore-test-equal "context Patient" '("SingletonFrom" ("Retrieve" "Patient"))
                         (qicore-test-form (at "statements" "def" 0 "expression"))))))

(defun qicore-test-expressions ()
  (flet ((check (text expected &rest more)
           (qicore-test-equal text expected (apply #'qicore-test-expression text more))))
    (let ((period '("ParameterRef" "Period")) (open '("ParameterRef" "Open")))
      (check "AgeInYearsAt(date from end of \"Period\") in Interval[18, 30)"
             `("In" ("CalculateAgeAt" "Year" ("Property" "value" ("Property" "birthDate" ("ExpressionRef" "Patient")))
                                      ("DateFrom" ("End" ,period)))
                    ("Interval" t "18" "30" nil)))
      ;; not and exists bind more tightly than and, and then or.
      (check "not exists A and Hospice.\"Has Hospice Services\" or true"
             '("Or" ("And" ("Not" ("Exists" ("ExpressionRef" "A")))
                     ("ExpressionRef" "Hospice" "Has Hospice Services"))
               "true")
             "define A: [Procedure]")
      (check "true and (false or true)" '("And" "true" ("Or" "false" "true")))
      (check "exists Visits.\"Qualifying Encounters\""
             '("Exists" ("ExpressionRef" "Visits" "Qualifying Encounters")))
      ;; Boundaries bind more tightly than arithmetic, and arithmetic than timing.
      (check "start of Period - 2 years + 1 day before day of start of Open"
             `("Before" "Day" ("Add" ("Subtract" ("Start" ,period) ("Quantity" 2 "years"))
                                     ("Quantity" 1 "day"))
                        ("Start" ,open)))
      (check "Period starts on or after start of Open"
             `("SameOrAfter" ("Start" ,period) ("Start" ,open)))
      (check "end of Period before or on month of end of Open"
             `("SameOrBefore" "Month" ("End" ,period) ("End" ,open)))
      (check "Period during Open" `("IncludedIn" ,period ,open))
      (check "Period ends included in day of Open" `("In" "Day" ("End" ,period) ,open))
      (check "start of Period in day of Open" `("In" "Day" ("Start" ,period) ,open))
      (check "Open is not null" `("Not" ("IsNull" ,open))))))

(defun qicore-test-queries ()
  (flet ((check (text expected) (qicore-test-equal text expected (qicore-test-expression text))))
    (let ((codes '("code" "in" "Synthetic Codes"))
          (conditions '("List" ("Choice" "Condition" "Condition"))))
      (check "(([Procedure: \"Synthetic Codes\"]).isProcedurePerformed()) P"
             `("Query" "P" ("FunctionRef" "State" "isProcedurePerformed" ("Retrieve" "Procedure" ,@codes))))
      ;; The profiles are different types, so both lists are cast to a choice.
      (check "([ConditionEncounterDiagnosis] union [ConditionProblemsHealthConcerns: \"Synthetic Codes\"]).verified()"
             `("FunctionRef" "State" "verified"
               ("Union" ("As" ,conditions ("Retrieve" "Condition"))
                        ("As" ,conditions ("Retrieve" "Condition" ,@codes)))))
      (check "[Procedure] union [Procedure]" '("Union" ("Retrieve" "Procedure") ("Retrieve" "Procedure")))
      ;; One condition profile becomes a choice only as a function operand.
      (qicore-test-equal "condition to choice"
                         '("FunctionRef" "QICoreCommon" "isActive" ("As" ("Choice" "Condition" "Condition") ("AliasRef" "X")))
                         (qicore-test-where "[ConditionEncounterDiagnosis]" "X.isActive()"))))
  ;; Choice conversions depend on both types, not on the names of elements.
  (let ((effective '("FunctionRef" "FHIRHelpers" "ToValue" ("Property" "effective" "X")))
        (performed '("FunctionRef" "FHIRHelpers" "ToValue" ("Property" "performed" "X")))
        (moment '("Choice" "DateTime" "Quantity" ("Interval" "DateTime") ("Interval" "Quantity"))))
    (flet ((operand (source call) (fourth (second (qicore-test-where source (format nil "~A is null" call)))))
           (branches (value types target)
             (list "Case" (loop for type in types
                                collect `(("Is" ,type ,value) ("As" ,target ("As" ,type ,value))))
                   '("Null"))))
      (qicore-test-equal "narrower choice" effective
                         (operand "[LaboratoryResultObservation]" "X.effective.toInterval()"))
      (qicore-test-equal "overlapping choice"
                         (branches effective '("DateTime" ("Interval" "DateTime") "DateTime") moment)
                         (operand "[LaboratoryResultObservation]" "X.effective.latest()"))
      (qicore-test-equal "choice without every expected type"
                         (branches performed '("DateTime" ("Interval" "DateTime") "Quantity" ("Interval" "Quantity"))
                                   (append moment '("Timing")))
                         (operand "[Procedure]" "X.performed.toInterval()"))
      (qicore-test-equal "wider choice" `("As" ,moment ,performed)
                         (operand "[Procedure]" "X.performed.earliest()")))))

(defun qicore-test-locators ()
  (let* ((library (qicore-test-library
                   "define R:" "  ( ( [Procedure: \"Synthetic Codes\"] ).isProcedurePerformed ( ) ) P"
                   "    where P.performed.toInterval() ends during day of Period"))
         (query (gethash "expression" (qicore-test-definition library "R"))))
    (loop for (expected . path) in '(("13:3-14:60")
                                     ("13:3-13:67" "source" 0)
                                     ("13:3-13:65" "source" 0 "expression")
                                     ("13:5-13:38" "source" 0 "expression" "operand" 0)
                                     ("13:19-13:35" "source" 0 "expression" "operand" 0 "codes")
                                     ("14:5-14:60" "where")
                                     ("14:36-14:39" "where" "operand" 0)
                                     ("14:11-14:34" "where" "operand" 0 "operand")
                                     ("14:55-14:60" "where" "operand" 1))
          do (qicore-test-equal path expected
                                (gethash "locator" (apply #'qicore-test-get query path))))))

(defun qicore-test-errors ()
  (flet ((bad (text column &rest fragments)
           (apply #'qicore-test-error text (qicore-test-source (format nil "define R: ~A" text))
                  (format nil "12:~D" column) fragments)))
    (bad "Missing" 11 "Unknown name 'Missing'")
    (bad "R" 11 "Circular reference")
    (bad "Hospice.Missing" 19 "no known definition")
    (bad "\"Synthetic Codes\"" 11 "cannot be used as an expression")
    (bad "[Observation]" 12 "profile")
    (bad "[Procedure: Missing]" 23 "Unknown value set")
    (bad "[MedicationRequest: \"Synthetic Codes\"]" 31 "can be a reference")
    (bad "[Procedure].isProcedurePerformed()" 22 "parentheses")
    (bad "([Encounter]).isProcedurePerformed()" 12 "Expected List<Procedure>, found List<Encounter>")
    (bad "([Procedure]).isUnknown()" 25 "fluent function")
    (bad "([Procedure]).isProcedurePerformed(1)" 46 "no arguments")
    (bad "([Procedure]) P where P.status is null" 35 "property 'status' of Procedure")
    (bad "([Procedure]) P where P.performed during Period" 35 "Expected DateTime")
    (bad "([Procedure]) P where exists (([Procedure]) P)" 55 "already in use")
    (bad "([Procedure]) P return P" 27 "Unsupported operator or clause 'return'")
    (bad "exists Period" 18 "Expected a list")
    (bad "true or 1" 19 "Expected Boolean, found Integer")
    (bad "1 in Interval[1, true]" 28 "Expected Integer, found Boolean")
    (bad "1 in day of Interval[1, 2]" 16 "does not apply")
    (bad "Period before start of Open" 11 "start of or end of")
    (bad "start of Period + 5 'mg'" 31 "calendar units")
    (bad "Period overlaps Open" 18 "Unsupported operator")
    (bad "Period starts within 3 days of start of Open" 25 "Unsupported timing phrase")
    (bad "AgeInYears()" 11 "Unsupported function")
    (bad "true is true" 19 "is null")
    (bad "(true]" 16 "Expected ')'")
    (bad (concatenate 'string (make-string 80 :initial-element #\() "true") 75 "nested levels"))
  (flet ((bad (label position old new &rest fragments)
           (let* ((source (qicore-test-source "define R: true")) (start (search old source)))
             (apply #'qicore-test-error label
                    (concatenate 'string (subseq source 0 start) new (subseq source (+ start (length old))))
                    position fragments))))
    (bad "model" "2:7" "QICore" "FHIR" "expected QICore")
    (bad "model version" "2:22" "'6.0.0'" "'4.1.1'" "expected '6.0.0'")
    (bad "library version" "4:24" "'1.15.000'" "'1.16.000'" "expected '1.15.000'")
    (bad "library name" "6:9" "Hospice" "Other" "Unsupported library")
    (bad "duplicate name" "7:61" "called Visits" "called Hospice" "already declared")
    (bad "declaration order" "12:1" "define R" "parameter R" "Put 'parameter' before")
    (bad "default type" "9:47" "Interval[@2025-01-01T00:00:00.000Z, @2026-01-01T00:00:00.000Z)"
         "Interval[1, 2]" "Expected Interval<DateTime>, found Interval<Integer>")
    (bad "codesystem" "8:1" "valueset" "codesystem" "Unsupported declaration"))
  (qicore-test-error "not a string" nil "1:1" "must be a string"))

(defun test-qicore-cql ()
  (qicore-test-document)
  (qicore-test-expressions)
  (qicore-test-queries)
  (qicore-test-locators)
  (qicore-test-errors)
  (format t "QI-Core CQL compiler tests passed.~%")
  t)
