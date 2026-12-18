(in-package #:cqlbase)

;;; Load after src/cql.lisp and run (TEST-CQL) from the repository root.

(defparameter +cql-test-header+
  "library Test version '1.0.0'
using FHIR version '4.0.1'
include FHIRHelpers version '4.0.1' called FHIRHelpers
codesystem LOINC: 'http://loinc.org'
codesystem ICD: 'http://hl7.org/fhir/sid/icd-10-cm'
context Patient
")

(defparameter +cql-test-tests+ "[Observation: Code '17861-6' from LOINC]")
(defparameter +cql-test-year+
  "(O.effective as FHIR.dateTime).value during Interval[@2026-01-01T00:00:00.000Z, @2026-12-31T23:59:59.999Z]")

(defun cql-test-source (control &rest arguments)
  "Append definitions to the header. They start on line 7."
  (concatenate 'string +cql-test-header+ (apply #'format nil control arguments)))

(defun cql-test-equal (label expected actual)
  (assert (equal expected actual) () "~A: expected ~S, got ~S" label expected actual))

(defun cql-test-get (value &rest path)
  (dolist (step path value)
    (setf value (if (integerp step) (aref value step) (gethash step value)))))

(defun cql-test-plan (source &optional (definition "R"))
  "Compile SOURCE and resolve the plan from both the tree and its JSON text."
  (let* ((document (compile-cql source))
         (text (with-output-to-string (out) (yason:encode document out)))
         (plan (resolve-plan document definition)))
    (cql-test-equal "serialized plan" plan (resolve-plan (parse-document text) definition))
    plan))

(defun cql-test-error (label source position &rest fragments)
  "Require a CQL-ERROR at POSITION, such as \"7:11\", whose report has FRAGMENTS."
  ;; These diagnostics belong to the narrower posting-index compiler.
  ;; The full compiler accepts additional forms on retained databases.
  (let ((report (handler-case (progn (compile-indexed-cql source) nil)
                  (cql-error (condition) (princ-to-string condition)))))
    (assert report () "~A: expected a CQL error" label)
    (when position
      (let ((prefix (format nil "CQL ~A: " position)))
        (assert (eql 0 (search prefix report)) () "~A: expected ~S in ~S" label prefix report)))
    (dolist (fragment fragments)
      (assert (search fragment report) () "~A: expected ~S in ~S" label fragment report))))

(defun cql-test-examples ()
  (let* ((loinc "http://loinc.org")
         (year (list :during (instant-ms 2026 1 1 0 0 0 0) (instant-ms 2026 12 31 23 59 59 999)))
         (high `(:and (:and (:and ,year (:equal "system" "http://unitsofmeasure.org"))
                       (:equal "code" "mg/dL"))
                 (:at-least 10)))
         (all '(:operation :observation-count)))
    (labels ((tests (code &rest where)
               (append (list :operation :exists-observation :system loinc :code code)
                       (and where (list :where (first where)))))
             (negate (plan) (list :operation :not :operand plan))
             (tally (plan) (list :operation :observation-count :source plan))
             (repeated (plan minimum)
               (list :operation :count-at-least :count plan :minimum minimum))
             (check (file &rest plans)
               (let ((source (uiop:read-file-string file :external-format :utf-8)))
                 (loop for (name plan) on plans by #'cddr
                       do (cql-test-equal (format nil "~A ~A" file name)
                                          plan (cql-test-plan source name))))))
      (let* ((calcium (tests "17861-6"))
             (diagnosis '(:operation :exists-condition
                          :system "http://hl7.org/fhir/sid/icd-10-cm" :code "E11.9"))
             (gap (list :operation :and :left diagnosis
                        :right (negate (tests "17861-6" year)))))
        (check "examples/Cohort.cql" "InInitialPopulation" calcium)
        (check "tests/clinical/Clinical.cql"
               "ObservationCount" all "NoCalcium" (negate calcium)
               "NoAbsent" (negate (tests "absent-synthetic-control"))
               "Frequent" (tests "29463-7") "Diagnosis" diagnosis
               "InPeriod" (tests "17861-6" year) "MissingTest" gap
               "HighResult" (tests "17861-6" high))
        (check "tests/clinical/Counts.cql"
               "CalciumCount" (tally calcium) "RepeatCalcium" (repeated (tally calcium) 2)
               "TestsInPeriod" (tally (tests "17861-6" year))
               "HighInPeriod" (tally (tests "17861-6" high))
               "RepeatHigh" (repeated (tally (tests "17861-6" high)) 2)
               "IncludesZero" (repeated all 0))
        (check "web/examples/calcium.cql" "Result" calcium)
        (check "web/examples/counts.cql" "Result" all)
        (check "web/examples/diagnosis.cql" "Result" diagnosis)
        (check "web/examples/gap.cql" "Result" gap)
        (check "web/examples/hemoglobin.cql" "Result" (tests "718-7"))
        (check "web/examples/high.cql" "Result" (tests "17861-6" high))
        (check "web/examples/missing.cql" "Result" (negate calcium))))))

(defun cql-test-document ()
  "Check metadata and nodes that RESOLVE-PLAN does not read."
  (let ((library (cql-test-get (compile-cql (cql-test-source "define R: exists ~A" +cql-test-tests+))
                               "library")))
    (loop for (expected . path) in
          '(("Test" "identifier" "id") ("1.0.0" "identifier" "version")
            ("CQLbase" "annotation" 0 "translatorVersion")
            ("CqlToElmInfo" "annotation" 0 "type")
            ("urn:hl7-org:elm-types:r1" "usings" "def" 0 "uri")
            ("4.0.1" "usings" "def" 1 "version")
            ("FHIRHelpers" "includes" "def" 0 "localIdentifier")
            ("FHIRHelpers" "includes" "def" 0 "path")
            ("4.0.1" "includes" "def" 0 "version")
            ("LOINC" "codeSystems" "def" 0 "name")
            ("Patient" "contexts" "def" 0 "name")
            ("Patient" "statements" "def" 0 "name")
            ("SingletonFrom" "statements" "def" 0 "expression" "type")
            ("{http://hl7.org/fhir}Patient" "statements" "def" 0 "expression" "operand" "dataType")
            ("Public" "statements" "def" 1 "accessLevel"))
          do (cql-test-equal path expected (apply #'cql-test-get library path))))
  (let ((library (cql-test-get (compile-cql "library Small using FHIR version '4.0.1'
context Patient define R: Count([Observation])")
                               "library")))
    (dolist (section '("includes" "codeSystems"))
      (cql-test-equal section nil (gethash section library)))
    (cql-test-equal "no version" nil (cql-test-get library "identifier" "version"))))

(defun cql-test-tree (elm)
  "Summarize patient-level ELM. Names and Count([Observation]) become strings."
  (flet ((operands ()
           (let ((operand (cql-test-get elm "operand")))
             (map 'list #'cql-test-tree (if (hash-table-p operand) (vector operand) operand))))
         (tail (name) (subseq name (1+ (position #\} name)))))
    (let ((type (cql-test-get elm "type")))
      (cond ((string= type "Null") :null)
            ((string= type "ExpressionRef") (cql-test-get elm "name"))
            ((string= type "Count") "Count")
            ((string= type "Exists") "Exists")
            ((string= type "Literal")
             (list (tail (cql-test-get elm "valueType")) (cql-test-get elm "value")))
            ((string= type "As")
             ;; CQFramework gives implicit casts neither a locator nor a strict flag.
             (cql-test-equal "cast fields" 3 (hash-table-count elm))
             (list* "As" (tail (cql-test-get elm "asType")) (operands)))
            (t (cons type (operands)))))))

(defun cql-test-expression (source &optional (definition "R"))
  "Return the ELM of one definition without RESOLVE-PLAN."
  (cql-test-get (find definition (cql-test-get (compile-cql source) "library" "statements" "def")
                      :key (lambda (statement) (cql-test-get statement "name")) :test #'string=)
                "expression"))

(defun cql-test-operators ()
  "Compare operator trees with the output of CQFramework 3.29.0."
  (let ((definitions (format nil "define N: null define T: true define C: Count([Observation])
define E: exists ~A" +cql-test-tests+)))
    (flet ((tree (expression)
             (cql-test-tree (cql-test-expression
                             (cql-test-source "define R: ~A~%~A" expression definitions)))))
      (loop for (expression expected) in
            '(("null" :null) ("(null)" :null) ("N" "N")
              ("true" ("Boolean" "true")) ("false" ("Boolean" "false"))
              ("0" ("Integer" "0")) ("007" ("Integer" "7")) ("2147483647" ("Integer" "2147483647"))
              ;; Only an operand with a known expected type gets a cast.
              ("not null" ("Not" ("As" "Boolean" :null)))
              ("not N" ("Not" ("As" "Boolean" "N")))
              ("null and true" ("And" ("As" "Boolean" :null) ("Boolean" "true")))
              ("null or false" ("Or" ("As" "Boolean" :null) ("Boolean" "false")))
              ("null and null" ("And" ("As" "Boolean" :null) ("As" "Boolean" :null)))
              ("E or N" ("Or" "E" ("As" "Boolean" "N")))
              ("null is null" ("IsNull" :null))
              ("N is not null" ("Not" ("IsNull" "N")))
              ("C is null" ("IsNull" "C"))
              ("C = null" ("Equal" "C" ("As" "Integer" :null)))
              ("null = C" ("Equal" ("As" "Integer" :null) "C"))
              ("T != N" ("Not" ("Equal" "T" ("As" "Boolean" "N"))))
              ("null = true" ("Equal" ("As" "Boolean" :null) ("Boolean" "true")))
              ("N > C" ("Greater" ("As" "Integer" "N") "C"))
              ("1 >= null" ("GreaterOrEqual" ("Integer" "1") ("As" "Integer" :null)))
              ;; Each comparison, with Count and typed leaves on either side.
              ("Count([Observation]) = 1" ("Equal" "Count" ("Integer" "1")))
              ("C != 1" ("Not" ("Equal" "C" ("Integer" "1"))))
              ("1 < C" ("Less" ("Integer" "1") "C"))
              ("C <= 1" ("LessOrEqual" "C" ("Integer" "1")))
              ("C > C" ("Greater" "C" "C"))
              ("1 >= 2" ("GreaterOrEqual" ("Integer" "1") ("Integer" "2")))
              ("E = false" ("Equal" "E" ("Boolean" "false")))
              ("E != T" ("Not" ("Equal" "E" "T")))
              ;; Precedence, from the loosest operator.
              ("T or E and T" ("Or" "T" ("And" "E" "T")))
              ("T and E or T" ("Or" ("And" "T" "E") "T"))
              ("(T or E) and T" ("And" ("Or" "T" "E") "T"))
              ("T or E or T" ("Or" ("Or" "T" "E") "T"))
              ("C = 1 or C = 2 and T"
               ("Or" ("Equal" "C" ("Integer" "1")) ("And" ("Equal" "C" ("Integer" "2")) "T")))
              ("C < 1 = C > 2"
               ("Equal" ("Less" "C" ("Integer" "1")) ("Greater" "C" ("Integer" "2"))))
              ("1 = 1 = true"
               ("Equal" ("Equal" ("Integer" "1") ("Integer" "1")) ("Boolean" "true")))
              ("not T = false" ("Equal" ("Not" "T") ("Boolean" "false")))
              ("not T or E" ("Or" ("Not" "T") "E"))
              ("not not T" ("Not" ("Not" "T")))
              ("not T is null" ("Not" ("IsNull" "T")))
              ("not C is not null" ("Not" ("Not" ("IsNull" "C"))))
              ("T is null is null" ("IsNull" ("IsNull" "T")))
              ("T = C is null" ("Equal" "T" ("IsNull" "C")))
              ("(C > 1) is null" ("IsNull" ("Greater" "C" ("Integer" "1"))))
              ("(exists [Observation: Code '1' from LOINC]) is null" ("IsNull" "Exists")))
            do (cql-test-equal expression expected (tree expression)))
      ;; Reserved literals are names when quoted.
      (cql-test-equal "quoted null" "null"
                      (cql-test-tree (cql-test-expression
                                      (cql-test-source "define R: \"null\" define \"null\": 1")))))))

(defun cql-test-locators ()
  (flet ((check (label control &rest expected)
           (let ((elm (cql-test-expression (cql-test-source control))))
             (loop for (path locator) on expected by #'cddr
                   do (cql-test-equal (list label path) locator
                                      (gethash "locator" (apply #'cql-test-get elm path)))))))
    (check "single character" "define R: 1" nil "7:11")
    (check "operator" "define R: 10 < 2 or null"
           nil "7:11-7:24" '("operand" 0) "7:11-7:16"
           '("operand" 0 "operand" 0) "7:11-7:12" '("operand" 0 "operand" 1) "7:16"
           '("operand" 1) nil '("operand" 1 "operand") "7:21-7:24")
    (check "several lines" "define R: 1 > 2~%  or (3 is~%  not null)"
           nil "7:11-9:11" '("operand" 1) "8:6-9:11" '("operand" 1 "operand") "8:6-9:11"
           '("operand" 1 "operand" "operand") "8:7")
    (check "parentheses" "define R: ((1 = 2)) != true"
           nil "7:11-7:27" '("operand") "7:11-7:27" '("operand" "operand" 0) "7:11-7:19"
           '("operand" "operand" 0 "operand" 0) "7:13")
    (check "quoted name" "define R: not \"a \\\" b\" define \"a \\\" b\": true"
           nil "7:11-7:22" '("operand") "7:15-7:22")
    (check "retrieve" "define R: exists ([Observation: Code '1' from LOINC])"
           nil "7:11-7:53" '("operand") "7:18-7:53")
    (check "query" "define R: 0 = Count([Observation: Code '1' from LOINC] O
where (O.value as FHIR.Quantity).value.value >= 1)"
           '("operand" 1) "7:15-8:50" '("operand" 1 "source") "7:21-8:49"
           '("operand" 1 "source" "source" 0 "expression") "7:21-7:54")))

(defun cql-test-syntax ()
  (flet ((same (label expected control &rest arguments)
           (cql-test-equal label (cql-test-plan (cql-test-source "define R: ~A" expected))
                           (cql-test-plan (apply #'cql-test-source control arguments)))))
    (let ((calcium (format nil "exists ~A" +cql-test-tests+)))
      ;; Names are data. Quoted names may contain spaces and reserved words.
      (cql-test-equal "quoted names"
                      '(:operation :exists-observation :system "urn:x" :code "a'b\\A/")
                      (cql-test-plan "library \"My library\" using FHIR version '4.0.1'
codesystem \"define\": 'urn:x' context Patient
define \"In \\u0041\": exists [Observation: Code 'a\\'b\\\\\\u0041\\/' from `define`]"
                                     "In A"))
      (cql-test-equal "Unicode"
                      (list :operation :exists-observation :system "http://loinc.org"
                            :code (coerce (list (code-char #xE9) (code-char #x1F600)) 'string))
                      (cql-test-plan (cql-test-source
                                      "define R: exists [Observation: Code '~A\\uD83D\\uDE00' from LOINC]"
                                      (code-char #xE9))))
      (same "comments" calcium "/* define X: ( */ define R // ' \" (~%: exists/**/~A // end"
            +cql-test-tests+)
      (same "CRLF and tabs" calcium "define~CR:~C~C~A" #\Tab #\Return #\Newline calcium)
      (same "byte order mark" calcium "define R: ~A" calcium)
      (cql-test-plan (concatenate 'string (string (code-char #xFEFF))
                                  (cql-test-source "define R: ~A" calcium)))
      (same "parentheses" calcium "define R: (((exists ((~A)))))" +cql-test-tests+)
      (same "display" calcium
            "define R: exists [Observation: Code '17861-6' from LOINC display 'Calcium']")
      (same "forward reference" (format nil "not ~A and ~:*~A" calcium)
            "define R: not Later and Later define Later: ~A" calcium)
      ;; Operator precedence.
      (same "not before and" (format nil "(not ~A) and ~:*~A" calcium)
            "define R: not ~A and ~:*~A" calcium)
      (same "and to the left" (format nil "(~A and ~:*~A) and ~:*~A" calcium)
            "define R: ~A and ~:*~A and ~:*~A" calcium)
      (same "comparison before and" "(Count([Observation]) >= 1) and (Count([Observation]) >= 2)"
            "define R: Count([Observation]) >= 1 and Count([Observation]) >= 2")
      (same "explicit right group" (format nil "~A and (~:*~A and ~:*~A)" calcium)
            "define R: ~A and X define X: ~:*~A and ~:*~A" calcium)
      ;; The where clause takes every condition that follows.
      (same "query without parentheses"
            (format nil "exists (~A O where ~A and (O.value as FHIR.Quantity).value.value >= 1.5)"
                    +cql-test-tests+ +cql-test-year+)
            "define R: exists ~A Event where ~A and (Event.value as FHIR.Quantity).value.value >= 1.50"
            +cql-test-tests+
            "(Event.effective as FHIR.dateTime).value in Interval[@2026-01-01T00:00:00.000+00:00, @2026-12-31T23:59:59.999Z]")
      (same "Integer converted to Decimal"
            (format nil "exists (~A O where (O.value as FHIR.Quantity).value.value >= 10.0)"
                    +cql-test-tests+)
            "define R: exists (~A \"a b\" where (\"a b\".value as FHIR.Quantity).value.value >= 10)"
            +cql-test-tests+)
      (same "alias with the name of a declaration"
            (format nil "exists (~A O where ~A)" +cql-test-tests+ +cql-test-year+)
            "define O: ~A define R: exists (~A O where ~A)"
            calcium +cql-test-tests+ +cql-test-year+))))

(defun cql-test-rejections ()
  (flet ((bad (label position expression &rest fragments)
           ;; The expression starts at 7:11.
           (apply #'cql-test-error label (cql-test-source "define R: ~A" expression)
                  position fragments))
         (bad-where (label condition &rest fragments)
           (apply #'cql-test-error label
                  (cql-test-source "define R: exists (~A O where ~A)" +cql-test-tests+ condition)
                  nil fragments))
         (bad-library (label position source &rest fragments)
           (apply #'cql-test-error label source position fragments))
         (edited (old new)
           (let ((start (search old +cql-test-header+)))
             (concatenate 'string (subseq +cql-test-header+ 0 start) new
                          (subseq +cql-test-header+ (+ start (length old)))
                          "define R: Count([Observation])"))))
    ;; Names and types.
    (bad "unknown name" "7:11" "Missing" "Unknown name 'Missing'")
    (bad "names are case-sensitive" "7:11" "r" "Unknown name 'r'")
    (bad "code system as expression" "7:11" "LOINC" "not an expression definition")
    (bad "unknown code system" "7:46" "exists [Observation: Code '1' from SNOMED]"
         "Unknown code system 'SNOMED'")
    (bad "self reference" "7:15" "not R" "Circular reference to 'R'")
    (cql-test-error "cycle" (cql-test-source "define A: not B~%define B: not C~%define C: not A")
                    "9:15" "Circular reference to 'A'")
    (bad "not Integer" "7:15" "not Count([Observation])" "Expected Boolean, found Integer")
    (bad "not binds before comparison" "7:15" "not Count([Observation]) >= 2"
         "Expected Boolean, found Integer")
    (bad "and Integer" "7:11" "R2 and Count([Observation]) define R2: Count([Observation])")
    (bad "compare Boolean" nil "(exists [Observation: Code '1' from LOINC]) >= 1"
         "Expected Integer, found Boolean")
    (bad "compare with Decimal" "7:35" "Count([Observation]) >= 2.0" "Integer literal")
    (bad "Integer range" "7:35" "Count([Observation]) >= 2147483648" "greater than 2147483647")
    (dolist (name '("LOINC" "FHIR" "FHIRHelpers" "System" "Patient"))
      (cql-test-error name (cql-test-source "define ~A: Count([Observation])" name) "7:8" "already"))
    (cql-test-error "duplicate definition"
                    (cql-test-source "define R: Count([Observation])~%define \"R\": R") "8:8"
                    "Name 'R' is already declared at 7:8")
    (cql-test-error "reserved name" (cql-test-source "define code: Count([Observation])") "7:8"
                    "reserved word 'code'")
    ;; Unsupported expressions.
    (bad "list result" "7:11" "[Observation]" "Use exists or Count")
    (bad "retrieve without code" "7:18" "exists [Observation]" "Count([Observation]) >= 1")
    (bad "resource" "7:19" "exists [Procedure: Code '1' from LOINC]" "'Procedure'")
    (bad "Condition count" nil "Count([Condition: Code '1' from ICD])" "Only Observation counts")
    (bad "Condition query" nil "exists ([Condition: Code '1' from ICD] C where C.x = 'y')"
         "Only Observation supports where")
    (bad "value set" "7:32" "exists [Observation: code in Labs]" "Expected Code")
    (bad "xor" "7:16" "true xor false" "Unsupported operator or clause 'xor'")
    (bad "implies" "7:16" "true implies false" "'implies'")
    (bad "equivalence" "7:13" "1 ~~ 2" "'~'")
    (bad "arithmetic" "7:13" "1 + 2 = 3" "'+'")
    (bad "function" "7:11" "Sum([Observation])" "Unsupported function 'Sum'")
    (bad "Decimal literal" "7:11" "1.0" "Integer literal")
    (bad "String literal" "7:11" "'true'" "Unsupported patient-level expression")
    (bad "DateTime literal" "7:11" "@2026-01-01T00:00:00.000Z" "Unsupported patient-level expression")
    (bad "interval condition" "7:13" "1 in Interval[1, 2]" "only in a where clause")
    (bad "literals are case-sensitive" "7:11" "True" "Unknown name 'True'")
    (bad "large Integer" "7:11" "2147483648" "greater than 2147483647")
    (bad "negative number" nil "Count([Observation]) >= -1" "'-'")
    (bad "negative literal" "7:11" "-1" "'-'")
    ;; Operand types. CQFramework rejects these too.
    (bad "or Integer" "7:20" "true or (1)" "Expected Boolean, found Integer")
    (bad "null and Integer" "7:20" "null and 1" "Expected Boolean, found Integer")
    (bad "Integer and Boolean" "7:15" "1 = true" "Expected Integer, found Boolean")
    (bad "Boolean and Integer" "7:19" "true != 1" "Expected Boolean, found Integer")
    (bad "order of Booleans" "7:11" "true < false" "Expected Integer, found Boolean")
    (bad "null before Boolean" "7:18" "null < true" "Expected Integer, found Boolean")
    (bad "comparison chain" "7:13" "1 < 2 < 3" "Expected Integer, found Boolean")
    (bad "equality to the left" "7:18" "true = 1 = 1" "Expected Boolean, found Integer")
    (dolist (operator '("=" "!=" "<" "<=" ">" ">="))
      (bad operator "7:16" (format nil "null ~A null" operator) "ambiguous"))
    (bad "null reference" "7:13" "N = null define N: null" "ambiguous")
    (bad "list is null" "7:11" "[Observation] is null" "A list of resources")
    (bad "exists null" "7:18" "exists null" "Expected a retrieve")
    (bad "Count null" "7:17" "Count(null)" "Expected a retrieve")
    ;; The null test binds before exists and comparisons.
    (bad "null test before comparison" "7:17" "1 > 2 is null" "Expected Integer, found Boolean")
    (bad "null test before exists" nil "exists [Observation: Code '1' from LOINC] is null"
         "Expected a retrieve")
    (bad "is true" "7:19" "true is true" "Only 'is null' and 'is not null' are supported, found 'true'")
    (bad "type test" "7:16" "1 is Integer" "'Integer'")
    (bad "incomplete null test" "7:19" "1 is not" "found end of input")
    (bad "missing operand" "7:18" "true or" "Expected an expression")
    (bad "property of null" nil "(null).value" "where clause")
    (bad "property outside a query" nil "(O.effective as FHIR.dateTime).value" "where clause")
    (bad "return clause" nil (format nil "exists (~A O where ~A return O)"
                                     +cql-test-tests+ +cql-test-year+) "'return'")
    ;; Conditions on one event.
    (bad-where "unknown alias" "(P.effective as FHIR.dateTime).value during Interval[@2026-01-01T00:00:00.000Z, @2026-12-31T23:59:59.999Z]"
               "alias 'O', found 'P'")
    (bad "reserved alias" nil (format nil "exists (~A code where code.value = 'x')" +cql-test-tests+)
         "'code'")
    (bad "alias without where" nil (format nil "exists (~A O)" +cql-test-tests+) "Expected 'where'")
    (bad-where "missing cast" "O.value.value >= 1" "Cast value")
    (bad-where "wrong cast" "(O.value as FHIR.dateTime).value >= 1" "Unsupported cast")
    (bad-where "other model" "(O.value as System.Quantity).value >= 1" "Unknown data model 'System'")
    (bad-where "unconverted element" "(O.value as FHIR.Quantity).value >= 1" "Expected Decimal")
    (bad-where "unknown property" "(O.value as FHIR.Quantity).unit.value = 'x'" "'unit'")
    (bad-where "String as Decimal" "(O.value as FHIR.Quantity).code.value >= 1"
               "Expected Decimal, found String")
    (bad-where "String literal" "(O.value as FHIR.Quantity).value.value >= '1'" "Decimal literal")
    (bad-where "number as String" "(O.value as FHIR.Quantity).code.value = 1" "String literal")
    (bad-where "empty String" "(O.value as FHIR.Quantity).code.value = ''" "empty string")
    (bad-where "Decimal precision" "(O.value as FHIR.Quantity).value.value >= 0.123456789" "8 after")
    (bad-where "or inside where" "(O.value as FHIR.Quantity).value.value >= 1 or true"
               "'and' condition on alias 'O'")
    (bad-where "null test inside where" "O.value is null" "'and' condition on alias 'O'")
    (bad-where "less than inside where" "(O.value as FHIR.Quantity).value.value < 1"
               "'and' condition on alias 'O'")
    (bad-where "null inside where" "(O.value as FHIR.Quantity).value.value >= null" "Decimal literal")
    (bad-where "exists inside where" "exists [Observation: Code '1' from LOINC]" "alias 'O'")
    (flet ((bad-dates (label interval fragment)
             (bad-where label (format nil "(O.effective as FHIR.dateTime).value during ~A" interval)
                        fragment)))
      (let ((end "@2026-12-31T23:59:59.999Z"))
        (loop for (label start fragment) in
              '(("calendar date" "@2026-02-30T00:00:00.000Z" "Invalid date")
                ("month" "@2026-13-01T00:00:00.000Z" "Invalid date")
                ("early year" "@1899-01-01T00:00:00.000Z" "before 1900")
                ("no zone" "@2026-01-01T00:00:00.000" "UTC DateTime")
                ("other zone" "@2026-01-01T00:00:00.000+01:00" "UTC DateTime")
                ("no milliseconds" "@2026-01-01T00:00:00Z" "UTC DateTime")
                ("date only" "@2026-01-01" "UTC DateTime")
                ("number" "1" "DateTime literals"))
              do (bad-dates label (format nil "Interval[~A, ~A]" start end) fragment))
        (bad-dates "reversed" (format nil "Interval[~A, @2026-01-01T00:00:00.000Z]" end)
                   "starts after it ends")
        (bad-dates "open start" (format nil "Interval(~A, ~:*~A]" end) "Open interval")
        (bad-dates "open end" (format nil "Interval[~A, ~:*~A)" end) "Open interval")
        (bad-dates "not an interval" end "Expected Interval")))
    ;; Lexical errors and trailing input.
    (bad "empty expression" "7:11" "" "found end of input")
    (bad "trailing parenthesis" "7:31" "Count([Observation]))" "Expected a declaration, found ')'")
    (bad "trailing word" "7:32" "Count([Observation]) garbage" "'garbage'")
    (bad "unclosed parenthesis" nil "(Count([Observation])" "Expected ')'")
    (bad "unclosed string" "7:37" "exists [Observation: Code '1 from LOINC]" "Unclosed string")
    (bad "unclosed identifier" "7:11" "\"R" "Unclosed identifier")
    (bad "unclosed comment" "7:32" "Count([Observation]) /* /" "Unclosed comment")
    (bad "empty code" "7:37" "exists [Observation: Code '' from LOINC]" "empty string")
    (bad "unknown escape" "7:38" "exists [Observation: Code '\\x' from LOINC]" "escape")
    (bad "lone surrogate" nil "exists [Observation: Code '\\uD800' from LOINC]" "surrogate")
    (bad "bad hexadecimal" nil "exists [Observation: Code '\\u00g0' from LOINC]" "hexadecimal")
    (bad "control character" nil "exists [Observation: Code 'a\\tb' from LOINC]" "Control")
    (bad "NUL" nil "exists [Observation: Code '\\u0000' from LOINC]" "Control")
    (bad "long number" "7:35" "Count([Observation]) >= 1L" "unsupported number")
    (bad "other character" "7:11" (string (code-char #xA0)) "U+00A0")
    ;; Lisp syntax is ordinary invalid input.
    (bad "reader syntax" "7:11" "#.(sb-ext:exit)" "Unexpected character '#'")
    ;; Library declarations.
    (bad-library "empty source" "1:1" "" "Expected 'library'")
    (bad-library "not a string" "1:1" nil "must be a string")
    (bad-library "no definitions" "7:1" +cql-test-header+ "no definitions")
    (bad-library "FHIR version" "2:20" (edited "'4.0.1'" "'5.0.0'") "Unsupported version")
    (bad-library "other model" "2:7" (edited "FHIR " "QDM ") "expected FHIR")
    (bad-library "other library" "3:9" (edited "FHIRHelpers" "Shared") "Only FHIRHelpers")
    (bad-library "other context" "6:9" (edited "context Patient" "context Unfiltered") "expected Patient")
    (bad-library "no context" "7:1" (edited "context Patient" "") "Declare context Patient")
    (bad-library "no model" "5:1" (edited "using FHIR version '4.0.1'
" "") "Declare using FHIR")
    (bad-library "duplicate code system" "5:12" (edited "ICD" "LOINC") "declared at 4:12")
    (bad-library "code system version" nil (edited "'http://loinc.org'" "'http://loinc.org' version '2'")
                 "versions are not supported")
    (bad-library "valueset" "4:1" (edited "codesystem LOINC" "valueset Labs") "'valueset'")
    (bad-library "late declaration" "8:1"
                 (cql-test-source "define R: Count([Observation])~%codesystem X: 'x'")
                 "before the context")))

(defun cql-test-limits ()
  (flet ((repeat (text count)
           (with-output-to-string (out) (dotimes (index count) (write-string text out))))
         (chain (count control)
           ;; A0 is a count condition. Each later definition refers to the previous one.
           (cql-test-source "define A0: Count([Observation]) >= 1~%~{~A~%~}"
                            (loop for index from 1 to count
                                  collect (format nil control index (1- index))))))
    (let ((condition "Count([Observation]) >= 1"))
      (cql-test-error "source size" (make-string 65537 :initial-element #\Space) "1:1" "65536 characters")
      (cql-test-error "tokens" (cql-test-source "~A" (repeat "(" 5000)) nil "4096 tokens")
      (cql-test-error "parentheses" (cql-test-source "define R: ~A" (repeat "(" 1000)) nil "nested levels")
      (cql-test-error "not" (cql-test-source "define R: ~A~A" (repeat "not " 1000) condition)
                      nil "nested levels")
      (cql-test-error "and chain"
                      (cql-test-source "define R: ~A~A" condition
                                       (repeat (format nil " and ~A" condition) 100))
                      nil "nested levels")
      (cql-test-error "or chain" (cql-test-source "define R: true~A" (repeat " or true" 100))
                      nil "nested levels")
      (cql-test-error "null tests" (cql-test-source "define R: null~A" (repeat " is null" 100))
                      nil "nested levels")
      (cql-test-error "huge number" (cql-test-source "define R: Count([Observation]) >= ~A"
                                                     (repeat "9" 60000))
                      nil "greater than 2147483647")
      (cql-test-error "definitions" (chain 128 "define A~D: not A~D") nil "128 definitions")
      ;; References cannot multiply the work of the resolver.
      (cql-test-error "reference expansion" (chain 60 "define A~D: A~D and ~:*A~D") nil "1024 nodes")
      ;; Implicit casts and the Not in != are nodes of the expression as well.
      (cql-test-error "expanded casts"
                      (cql-test-source "define N: null define A: ~A~A define R: ~A~A" "N"
                                       (repeat " or N" 40) "A" (repeat " != A" 40))
                      nil "1024 nodes")
      (assert (cql-test-plan (chain 127 "define A~D: not A~D") "A127"))
      (assert (cql-test-plan (cql-test-source "define R: ~A~A" condition
                                              (repeat (format nil " and ~A" condition) 40)))))
    ;; Source names never become symbols.
    (let ((name "CqlTestNameThatIsNotASymbol"))
      (cql-test-plan (cql-test-source "define ~A: Count([Observation])" name) name)
      (assert (null (find-symbol name '#:cqlbase)))
      (assert (null (find-symbol (string-upcase name) '#:cqlbase))))))

(defun test-cql ()
  (cql-test-examples)
  (cql-test-document)
  (cql-test-operators)
  (cql-test-locators)
  (cql-test-syntax)
  (cql-test-rejections)
  (cql-test-limits)
  t)
