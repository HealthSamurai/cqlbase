(in-package #:cqlbase)

;;; Load after src/fhir-cql.lisp and run (TEST-FHIR-CQL) from the repository root.
;;; The expected trees were checked against CQFramework 3.29.0. No JVM runs here.

(defparameter +fhir-cql-test-header+
  "library Test version '1.0.0'
using FHIR version '4.0.1'
include FHIRHelpers version '4.0.1' called FHIRHelpers
include Common version '2.0.0' called C
codesystem LOINC: 'http://loinc.org' version '2.74'
valueset Labs: 'http://example.org/vs/labs' version '1.0'
valueset \"Any version\": 'http://example.org/vs/plain'
code Calcium: '17861-6' from LOINC display 'Calcium'
code \"Shared system\": '1' from C.LOINC
context Patient
define Obs: [Observation]
define Ids: [Observation] O return O.id.value
")

(defun fhir-cql-test-source (control &rest arguments)
  "Append definitions to the header. They start on line 13."
  (concatenate 'string +fhir-cql-test-header+ (apply #'format nil control arguments)))

(defun fhir-cql-test-equal (label expected actual)
  (assert (equal expected actual) () "~A: expected ~S, got ~S" label expected actual))

(defun fhir-cql-test-get (value &rest path)
  (dolist (step path value)
    (setf value (if (integerp step) (aref value step) (gethash step value)))))

(defun fhir-cql-test-definition (document name)
  (fhir-cql-test-get (find name (fhir-cql-test-get document "library" "statements" "def")
                           :key (lambda (statement) (gethash "name" statement)) :test #'string=)
                     "expression"))

(defun fhir-cql-test-tree (elm)
  "Summarize ELM without locators. Fail on a field that the summary would hide."
  (let ((type (gethash "type" elm)))
    (labels
        ((get-field (key) (gethash key elm))
         (tree (key) (fhir-cql-test-tree (get-field key)))
         (fields (&rest allowed)
           (loop for key being the hash-keys of elm using (hash-value value)
                 do (assert (or (member key (list* "type" "locator" allowed) :test #'string=)
                                (equalp value #()))
                            () "Unexpected ~A on ~A" key type)))
         (tail (name) (subseq name (1+ (position #\} name))))
         (named (kind)
           (fields "name" "libraryName")
           (list* kind (get-field "name")
                  (and (get-field "libraryName") (list (get-field "libraryName")))))
         (value-set (reference)
           (assert (eq 'yason:true (gethash "preserve" reference)))
           (list* :set (gethash "name" reference)
                  (and (gethash "libraryName" reference) (list (gethash "libraryName" reference)))))
         (is (name) (string= type name)))
      (cond
        ((is "Null") (fields) :null)
        ((is "Literal")
         (fields "valueType" "value")
         (list (tail (get-field "valueType")) (get-field "value")))
        ((is "AliasRef") (named :alias))
        ((is "ExpressionRef") (named :ref))
        ((is "CodeRef") (named :code))
        ((is "ValueSetRef") (value-set elm))
        ((is "Code")
         (fields "code" "system" "display")
         (list "Code" (get-field "code") (fhir-cql-test-get elm "system" "name")
               (get-field "display")))
        ((is "Property")
         (fields "path" "scope" "source")
         (list :at (or (get-field "scope") (tree "source")) (get-field "path")))
        ((is "Retrieve")
         (fields "dataType" "templateId" "codeProperty" "codeComparator" "codes")
         (let ((name (tail (get-field "dataType"))))
           (fhir-cql-test-equal "template" (format nil "http://hl7.org/fhir/StructureDefinition/~A" name)
                                (get-field "templateId"))
           (list* :retrieve name
                  (and (get-field "codes")
                       (list (get-field "codeProperty") (get-field "codeComparator") (tree "codes"))))))
        ((is "Query")
         (fields "source" "let" "relationship" "where" "return")
         (fhir-cql-test-equal "sources" 1 (length (get-field "source")))
         (let ((source (aref (get-field "source") 0)) (return (get-field "return")))
           (append (list :query (gethash "alias" source)
                         (fhir-cql-test-tree (gethash "expression" source)))
                   (and (get-field "where") (list :where (tree "where")))
                   (and return
                        (list (ecase (gethash "distinct" return)
                                ((nil) :return) (yason:true :return-distinct)
                                (yason:false :return-all))
                              (fhir-cql-test-tree (gethash "expression" return)))))))
        ((is "FunctionRef")
         (fields "name" "libraryName" "operand")
         (fhir-cql-test-equal "helper library" "FHIRHelpers" (get-field "libraryName"))
         (list (get-field "name") (fhir-cql-test-tree (aref (get-field "operand") 0))))
        ((is "As")
         (fields "asType" "asTypeSpecifier" "operand" "strict")
         (list (if (get-field "asType") :null-as :as)
               (tail (or (get-field "asType") (fhir-cql-test-get elm "asTypeSpecifier" "name")))
               (tree "operand")))
        ((is "Count") (fields "source") (list type (tree "source")))
        ((is "InValueSet")
         (fields "code" "valueset")
         (list type (tree "code") (value-set (get-field "valueset"))))
        ((is "AnyInValueSet")
         (fields "codes" "valueset")
         (list type (tree "codes") (value-set (get-field "valueset"))))
        ((is "Interval") (list type))
        (t (fields "operand")
           (let ((operand (get-field "operand")))
             (cons type (map 'list #'fhir-cql-test-tree
                             (if (hash-table-p operand) (vector operand) operand)))))))))

(defun fhir-cql-test-traversal (source path)
  `(:query "$this" ,source :where ("Not" ("IsNull" (:at (:alias "$this") ,path)))
           :return-all (:at (:alias "$this") ,path)))

(defun fhir-cql-test-shapes ()
  (let* ((obs '(:retrieve "Observation")) (patient '(:ref "Patient"))
         (status '(:at (:at "O" "status") "value")) (id '(:at (:at "O" "id") "value"))
         (final '("String" "final")) (names `(:at ,patient "name")) (labs '(:set "Labs")))
    (flet ((where (condition) `(:query "O" ,obs :where ,condition))
           (return-value (kind value) `(:query "O" ,obs ,kind ,value)))
      (loop for (cql expected) in
            `(;; Retrieves
              ("[Observation]" ,obs)
              ("[FHIR.Encounter]" (:retrieve "Encounter"))
              ("[Observation: Labs]" (:retrieve "Observation" "code" "in" ,labs))
              ("[Observation: \"Any version\"]" (:retrieve "Observation" "code" "in" (:set "Any version")))
              ("[Encounter: Labs]" (:retrieve "Encounter" "type" "in" ,labs))
              ("[Immunization: Labs]" (:retrieve "Immunization" "vaccineCode" "in" ,labs))
              ("[Observation: category in Labs]" (:retrieve "Observation" "category" "in" ,labs))
              ("[Encounter: class in Labs]" (:retrieve "Encounter" "class" "in" ,labs))
              ("[MedicationRequest: medication in Labs]"
               (:retrieve "MedicationRequest" "medication" "in" ,labs))
              ("[Observation: Calcium]" (:retrieve "Observation" "code" "~" ("ToList" (:code "Calcium"))))
              ("[Observation: code = Calcium]"
               (:retrieve "Observation" "code" "=" ("ToList" (:code "Calcium"))))
              ("[Condition: Code 'x' from LOINC display 'X']"
               (:retrieve "Condition" "code" "~" ("ToList" ("Code" "x" "LOINC" "X"))))
              ("[Observation: C.\"Shared labs\"]" (:retrieve "Observation" "code" "in" (:set "Shared labs" "C")))
              ("[Observation: code ~ C.Shared]"
               (:retrieve "Observation" "code" "~" ("ToList" (:code "Shared" "C"))))
              ;; Return clauses. ELM leaves out the default, which is distinct.
              ("[Observation] O return O.id.value" ,(return-value :return id))
              ("[Observation] O return all O.id.value" ,(return-value :return-all id))
              ("[Observation] O return distinct O.status.value" ,(return-value :return-distinct status))
              ("[Observation] O return O" ,(return-value :return '(:alias "O")))
              ("[Observation] O return O.value" ,(return-value :return '(:at "O" "value")))
              ("[Observation] O return O.code.coding"
               ,(return-value :return '(:at (:at "O" "code") "coding")))
              ("[Observation] O return Patient.id.value"
               ,(return-value :return `(:at (:at ,patient "id") "value")))
              ("[Observation] O return 1" ,(return-value :return '("Integer" "1")))
              ("[Observation] O return null" ,(return-value :return :null))
              ("[Observation] O where O.status.value = 'final' return all O.id.value"
               (:query "O" ,obs :where ("Equal" ,status ,final) :return-all ,id))
              ;; Conditions
              ("[Observation] O" (:query "O" ,obs))
              ("[Observation] O where true" ,(where '("Boolean" "true")))
              ("[Observation] O where O.status.value = 'final'" ,(where `("Equal" ,status ,final)))
              ("[Observation] O where O.status.value != 'final'"
               ,(where `("Not" ("Equal" ,status ,final))))
              ("[Observation] O where O.status = 'final'"
               ,(where `("Equal" ("ToString" (:at "O" "status")) ,final)))
              ("[Observation] O where O.status.value = null"
               ,(where `("Equal" ,status (:null-as "String" :null))))
              ("[Observation] O where O.value is null" ,(where '("IsNull" (:at "O" "value"))))
              ("[Observation] O where O.id is not null" ,(where '("Not" ("IsNull" (:at "O" "id")))))
              ("[Observation] O where not (O.status.value = 'final' or O.id.value = 'x') and O.value is null"
               ,(where `("And" ("Not" ("Or" ("Equal" ,status ,final) ("Equal" ,id ("String" "x"))))
                               ("IsNull" (:at "O" "value")))))
              ("[Observation] O where O.id = Patient.id"
               ,(where `("Equal" (:at "O" "id") (:at ,patient "id"))))
              ("[Observation] O where (O.value as FHIR.Quantity).value.value > 1.5"
               ,(where '("Greater" (:at (:at (:as "Quantity" (:at "O" "value")) "value") "value")
                         ("Decimal" "1.5"))))
              ("[Observation] O where O.effective as FHIR.Period is null"
               ,(where '("IsNull" (:as "Period" (:at "O" "effective")))))
              ;; A correlated query and an alias that hides another one.
              ("[Observation] O where exists ([Condition] C where C.id.value = O.id.value)"
               ,(where `("Exists" (:query "C" (:retrieve "Condition")
                                          :where ("Equal" (:at (:at "C" "id") "value") ,id)))))
              ("[Observation] O where exists ([Condition] O where O.id.value = 'x')"
               ,(where `("Exists" (:query "O" (:retrieve "Condition")
                                          :where ("Equal" ,id ("String" "x"))))))
              ;; Terminology
              ("[Observation] O where O.code in Labs"
               ,(where `("InValueSet" ("ToConcept" (:at "O" "code")) ,labs)))
              ("[Encounter] E where E.class in C.Shared"
               (:query "E" (:retrieve "Encounter")
                       :where ("InValueSet" ("ToCode" (:at "E" "class")) (:set "Shared" "C"))))
              ("[Observation] O where O.status.value in Labs" ,(where `("InValueSet" ,status ,labs)))
              ("[Observation] O where O.category in (Labs)"
               ,(where `("AnyInValueSet" (:query "X" (:at "O" "category")
                                                 :return-all ("ToConcept" (:alias "X")))
                                         ,labs)))
              ("Calcium in Labs" ("InValueSet" (:code "Calcium") ,labs))
              ("Calcium" (:code "Calcium"))
              ;; Queries over definitions and queries
              ("Obs O return O.id.value" (:query "O" (:ref "Obs") :return ,id))
              ("Ids X where X = 'a' return X"
               (:query "X" (:ref "Ids") :where ("Equal" (:alias "X") ("String" "a"))
                       :return (:alias "X")))
              ("([Observation] O where O.id.value = 'a') P return P.id.value"
               (:query "P" ,(where `("Equal" ,id ("String" "a"))) :return (:at (:at "P" "id") "value")))
              ("Patient P where P.active.value return P.id.value"
               (:query "P" ,patient :where (:at (:at "P" "active") "value")
                       :return (:at (:at "P" "id") "value")))
              ("Patient.name N return N.family.value"
               (:query "N" ,names :return (:at (:at "N" "family") "value")))
              ;; Patient properties and paths through lists
              ("Patient" ,patient)
              ("Patient.birthDate.value" (:at (:at ,patient "birthDate") "value"))
              ("(Patient.id).value" (:at (:at ,patient "id") "value"))
              ("Patient.gender = 'female'" ("Equal" ("ToString" (:at ,patient "gender")) ("String" "female")))
              ("Patient.gender = null"
               ("Equal" (:at ,patient "gender") (:null-as "AdministrativeGender" :null)))
              ("Patient.gender != Patient.id"
               ("Not" ("Equal" ("ToString" (:at ,patient "gender")) ("ToString" (:at ,patient "id")))))
              ("not Patient.active" ("Not" ("ToBoolean" (:at ,patient "active"))))
              ("Patient.name.family" ,(fhir-cql-test-traversal names "family"))
              ("Patient.name.given.value"
               ,(fhir-cql-test-traversal `("Flatten" ,(fhir-cql-test-traversal names "given")) "value"))
              ("Obs.id" ,(fhir-cql-test-traversal '(:ref "Obs") "id"))
              ;; Count and exists
              ("Count([Observation])" ("Count" ,obs))
              ("Count([Observation] O where O.status.value = 'final') = 0"
               ("Equal" ("Count" ,(where `("Equal" ,status ,final))) ("Integer" "0")))
              ("Count(Patient.name)" ("Count" ,names))
              ("exists [Observation]" ("Exists" ,obs))
              ("exists [Observation] O where true and false"
               ("Exists" ,(where '("And" ("Boolean" "true") ("Boolean" "false")))))
              ("exists [Observation] and true" ("And" ("Exists" ,obs) ("Boolean" "true")))
              ("exists Ids" ("Exists" (:ref "Ids")))
              ;; Included expressions, whose type is unknown here
              ("C.\"Has labs\"" (:ref "Has labs" "C"))
              ("C.\"Has labs\" and true" ("And" (:ref "Has labs" "C") ("Boolean" "true")))
              ("Count(C.Events)" ("Count" (:ref "Events" "C")))
              ("exists C.Events" ("Exists" (:ref "Events" "C")))
              ("C.Events O where O.status.value = 'final' return O.id.value"
               (:query "O" (:ref "Events" "C") :where ("Equal" ,status ,final) :return ,id))
              ;; An alias hides the library name.
              ("[Condition] C return C.id.value"
               (:query "C" (:retrieve "Condition") :return (:at (:at "C" "id") "value")))
              ("''" ("String" "")))
            for source = (fhir-cql-test-source "define R: ~A" cql)
            do (fhir-cql-test-equal
                cql expected
                (fhir-cql-test-tree (fhir-cql-test-definition (compile-fhir-cql source) "R")))))))

(defun fhir-cql-test-strip (value)
  "Drop locators and empty arrays to compare with the JSON of CQFramework."
  (cond ((hash-table-p value)
         (sort (loop for key being the hash-keys of value using (hash-value item)
                     unless (or (member key '("locator" "annotation" "signature") :test #'string=)
                                (equalp item #()))
                       collect (cons key (fhir-cql-test-strip item)))
               #'string< :key #'car))
        ((elm-array-p value) (map 'list #'fhir-cql-test-strip value))
        (t value)))

(defun fhir-cql-test-document ()
  ;; Copied from CQFramework 3.29.0, without metadata.
  (flet ((same (label json actual)
           (fhir-cql-test-equal label (fhir-cql-test-strip (parse-document json))
                                (fhir-cql-test-strip actual))))
    (let* ((document (compile-fhir-cql
                      (fhir-cql-test-source "define R: [Observation: Labs] O
  where O.code in Labs return distinct O.status.value")))
           (library (gethash "library" document))
           (text (with-output-to-string (out) (yason:encode document out))))
      (fhir-cql-test-equal "JSON round trip" (fhir-cql-test-strip document)
                           (fhir-cql-test-strip (parse-document text)))
      (loop for (section json) in
            '(("identifier" "{\"id\":\"Test\",\"version\":\"1.0.0\"}")
              ("schemaIdentifier" "{\"id\":\"urn:hl7-org:elm\",\"version\":\"r1\"}")
              ("usings" "{\"def\":[{\"localIdentifier\":\"System\",\"uri\":\"urn:hl7-org:elm-types:r1\"},
{\"localIdentifier\":\"FHIR\",\"uri\":\"http://hl7.org/fhir\",\"version\":\"4.0.1\"}]}")
              ("includes" "{\"def\":[{\"localIdentifier\":\"FHIRHelpers\",\"path\":\"FHIRHelpers\",\"version\":\"4.0.1\"},
{\"localIdentifier\":\"C\",\"path\":\"Common\",\"version\":\"2.0.0\"}]}")
              ("codeSystems" "{\"def\":[{\"name\":\"LOINC\",\"id\":\"http://loinc.org\",\"version\":\"2.74\",\"accessLevel\":\"Public\"}]}")
              ("valueSets" "{\"def\":[{\"name\":\"Labs\",\"id\":\"http://example.org/vs/labs\",\"version\":\"1.0\",\"accessLevel\":\"Public\"},
{\"name\":\"Any version\",\"id\":\"http://example.org/vs/plain\",\"accessLevel\":\"Public\"}]}")
              ("codes" "{\"def\":[{\"name\":\"Calcium\",\"id\":\"17861-6\",\"display\":\"Calcium\",\"accessLevel\":\"Public\",\"codeSystem\":{\"name\":\"LOINC\"}},
{\"name\":\"Shared system\",\"id\":\"1\",\"accessLevel\":\"Public\",\"codeSystem\":{\"name\":\"LOINC\",\"libraryName\":\"C\"}}]}")
              ("contexts" "{\"def\":[{\"name\":\"Patient\"}]}"))
            do (same section json (gethash section library)))
      (same "Patient" "{\"name\":\"Patient\",\"context\":\"Patient\",\"expression\":{\"type\":\"SingletonFrom\",
\"operand\":{\"dataType\":\"{http://hl7.org/fhir}Patient\",\"templateId\":\"http://hl7.org/fhir/StructureDefinition/Patient\",\"type\":\"Retrieve\"}}}"
            (fhir-cql-test-get library "statements" "def" 0))
      (same "query" "{\"type\":\"Query\",\"source\":[{\"alias\":\"O\",\"expression\":{
\"dataType\":\"{http://hl7.org/fhir}Observation\",\"templateId\":\"http://hl7.org/fhir/StructureDefinition/Observation\",
\"codeProperty\":\"code\",\"codeComparator\":\"in\",\"type\":\"Retrieve\",
\"codes\":{\"name\":\"Labs\",\"preserve\":true,\"type\":\"ValueSetRef\"}}}],
\"where\":{\"type\":\"InValueSet\",\"code\":{\"name\":\"ToConcept\",\"libraryName\":\"FHIRHelpers\",\"type\":\"FunctionRef\",
\"operand\":[{\"path\":\"code\",\"scope\":\"O\",\"type\":\"Property\"}]},\"valueset\":{\"name\":\"Labs\",\"preserve\":true}},
\"return\":{\"distinct\":true,\"expression\":{\"path\":\"value\",\"type\":\"Property\",
\"source\":{\"path\":\"status\",\"scope\":\"O\",\"type\":\"Property\"}}}}"
            (fhir-cql-test-definition document "R"))
      (let ((elm (fhir-cql-test-definition document "R")))
        (loop for (locator . path) in
              '(("13:11-14:53" "locator") ("13:11-13:29" "source" 0 "expression" "locator")
                ("14:9-14:22" "where" "locator") ("14:40-14:53" "return" "expression" "locator"))
              do (fhir-cql-test-equal path locator (apply #'fhir-cql-test-get elm path)))))
    ;; An included library may hold declarations only.
    (let ((library (gethash "library" (compile-fhir-cql "library Terms using FHIR version '4.0.1'
valueset Labs: 'urn:x'"))))
      (dolist (section '("contexts" "statements" "includes"))
        (fhir-cql-test-equal section nil (gethash section library)))
      (fhir-cql-test-equal "no version" nil (fhir-cql-test-get library "identifier" "version")))
    ;; The helper library keeps its local name.
    (fhir-cql-test-equal
     "helper name" "H"
     (fhir-cql-test-get
      (fhir-cql-test-definition
       (compile-fhir-cql "library Small using FHIR version '4.0.1'
include FHIRHelpers version '4.0.1' called H context Patient define R: Patient.id = 'a'") "R")
      "operand" 0 "libraryName"))))

(defun fhir-cql-test-indexed-plans ()
  "Both compilers have to give the same plan for a library that both accept."
  (let ((compile (if (fboundp 'compile-indexed-cql) 'compile-indexed-cql 'compile-cql)) (checked 0))
    (dolist (file (append (directory "examples/*.cql") (directory "tests/clinical/*.cql")
                          (directory "web/examples/*.cql")))
      (let* ((source (uiop:read-file-string file :external-format :utf-8))
             (indexed (handler-case (funcall compile source) (cql-error () nil))))
        (when indexed
          (let ((extended (compile-fhir-cql source)))
            (loop for statement across (fhir-cql-test-get indexed "library" "statements" "def")
                  for name = (gethash "name" statement)
                  unless (string= name "Patient")
                    do (fhir-cql-test-equal (format nil "~A in ~A" name file)
                                            (resolve-plan indexed name) (resolve-plan extended name))
                       (incf checked))))))
    (assert (>= checked 30) () "Compared only ~D plans" checked)))

(defun fhir-cql-test-error (label source position &rest fragments)
  (let ((report (handler-case (progn (compile-fhir-cql source) nil)
                  (cql-error (condition) (princ-to-string condition)))))
    (assert report () "~A: expected a CQL error" label)
    (when position
      (assert (eql 0 (search (format nil "CQL ~A: " position) report)) ()
              "~A: expected position ~A in ~S" label position report))
    (dolist (fragment fragments)
      (assert (search fragment report) () "~A: expected ~S in ~S" label fragment report))))

(defun fhir-cql-test-rejections ()
  ;; Expressions start at 13:11.
  (loop for (cql position . fragments) in
        '(;; Unsupported syntax
          ("[Observation] O sort by id" "13:27" "'sort'")
          ("[Observation] O return O.id sort asc" "13:39" "'sort'")
          ("[Observation] O with [Condition] C such that true" "13:27" "'with'")
          ("[Observation] O let x: 1 return x" "13:27" "'let'")
          ("[Observation] O aggregate A: 1" "13:27" "'aggregate'")
          ("[Observation] O, [Condition] C return O" "13:26" "','")
          ("from [Observation] O return O" "13:11" "'from'")
          ("[Observation] union [Condition]" "13:25" "'union'")
          ("[Observation] O where O.code ~ Calcium" "13:40" "'~'")
          ("First([Observation])" "13:11" "Unsupported function 'First'")
          ("Patient.name.first()" "13:24" "Unsupported function 'first'")
          ("C.Helper(1)" "13:13" "Unsupported function 'Helper'")
          ("{ 1, 2 }" "13:11" "'{'")
          ("if true then 1 else 2" "13:11" "'if'")
          ("Patient.active is true" "13:29" "'is null'")
          ("[Observation].id" "13:24" "'.'")
          ("Obs return 1" "13:15" "'return'")
          ("'a' in Ids" "13:18" "Expected a value set")
          ("null in Interval[1, 2]" "13:28" "DateTime literals")
          ("Interval[@2026-01-01T00:00:00.000Z, @2026-01-02T00:00:00.000Z]" "13:11" "only after")
          ("Patient.gender during Labs" "13:33" "Expected Interval")
          ("Patient.active.value and" nil "found end of input")
          ;; Retrieves
          ("[Foo]" "13:12" "Unknown FHIR resource type 'Foo'")
          ("[observation]" "13:12" "'observation'")
          ("[DomainResource]" "13:12" "Unknown FHIR resource type")
          ("[QICore.Observation]" "13:12" "Unknown data model")
          ("[Observation: Missing]" "13:25" "Expected a value set, found 'Missing'")
          ("[Observation: LOINC]" "13:25" "Expected a value set")
          ("[Observation: X.Labs]" "13:25" "Unknown library 'X'")
          ("[Observation: code in Calcium]" "13:30" "Expected a value set after 'in'. Use '~'")
          ("[Observation: code ~ Labs]" "13:30" "Use 'in'")
          ("[Observation: foo in Labs]" "13:25" "property 'foo'")
          ("[Observation: subject in Labs]" "13:25" "has no codes")
          ("[Patient: Labs]" "13:11" "no default code property")
          ("[MedicationRequest: Labs]" "13:11" "Medication references")
          ;; Names and properties
          ("Missing" "13:11" "Unknown name 'Missing'")
          ("Labs" "13:11" "not an expression definition")
          ("R" "13:11" "Circular reference")
          ("[Observation] O where P.id is null" "13:33" "Unknown name 'P'")
          ("O.id" "13:11" "Unknown name 'O'")
          ("Patient.foo" "13:19" "property 'foo' of FHIR.Patient")
          ("Patient.Gender" "13:19" "'Gender'")
          ("[Observation] O return O.valueQuantity" "13:36" "'valueQuantity'")
          ("[Observation] O return O.value.value" "13:42" "Cast the choice element")
          ("[Account] A return A.status" "13:32" "common to all resources")
          ("[Observation] O where (O.status as FHIR.Quantity) is null" nil "Unsupported cast")
          ("[Observation] O where (O.value as FHIR.Patient) is null" nil "Unsupported cast")
          ;; Types. CQFramework rejects most of these as well.
          ("[Observation] O where O.id.value" "13:38" "Expected a Boolean condition, found String")
          ("[Observation] O where null" "13:33" "found null")
          ("Patient P where P.active" "13:29" "Add .value")
          ("not Patient.id" "13:23" "Expected Boolean, found String")
          ("Patient.id.value = 1" "13:30" "Expected String, found Integer")
          ("Patient.active.value > 1" "13:34" "Integer")
          ("Patient.name = 'x'" "13:19" "a list of FHIR.HumanName")
          ("[Observation] O where O.value = 'x'" "13:35" "a choice")
          ("[Observation] O where O.issued = 'x'" nil "Expected DateTime, found String")
          ("null = null" "13:16" "ambiguous")
          ("Count(Patient)" "13:17" "Expected a list")
          ("exists null" "13:18" "Expected a list")
          ("Count([Observation], 1)" "13:30" "Expected ')'")
          ("Patient.active in Labs" "13:19" "Expected a code, concept or String")
          ("[Observation] O where O.value in Labs" "13:35" "Expected a code")
          ;; The type of an included expression is unknown.
          ("C.Events.id" "13:20" "through a query alias")
          ("C.Events O return O.name" "13:31" "one value or a list")
          ("C.Events O where O.value is null" "13:30" "one value or a list")
          ("C.Events O return O.foo" "13:31" "property 'foo'")
          ("C.Events O where O.status = 'final'" "13:30" "one of several FHIR types")
          ("C.Shared in Labs" "13:13" "Expected a code")
          ("C.Events = null" nil "unknown type")
          ("X.Events" "13:11" "Unknown name 'X'"))
        do (apply #'fhir-cql-test-error cql (fhir-cql-test-source "define R: ~A" cql)
                  position fragments))
  (loop for (label source . fragments) in
        '(("not a string" nil "must be a string")
          ("no model" "library T valueset Labs: 'x'" "Declare using FHIR")
          ("other model" "library T using QICore version '6.0.0'" "expected FHIR")
          ("model version" "library T using FHIR version '4.0.0'" "Unsupported version")
          ("other context" "library T using FHIR version '4.0.1' context Unfiltered" "expected Patient")
          ("no context" "library T using FHIR version '4.0.1' define R: 1" "Declare context")
          ("parameter" "library T using FHIR version '4.0.1' parameter P Integer" "'parameter'")
          ("concept" "library T using FHIR version '4.0.1' concept P: { X }" "'concept'")
          ("function" "library T using FHIR version '4.0.1' context Patient define function F(): 1"
           "Function definitions")
          ("self include" "library T using FHIR version '4.0.1' include T version '1'" "includes itself")
          ("helper version" "library T using FHIR version '4.0.1' include FHIRHelpers version '4.3.0'"
           "Unsupported version")
          ("library namespace" "library T using FHIR version '4.0.1' include hl7.Common" "namespaces")
          ("duplicate name" "library T using FHIR version '4.0.1' include A version '1' valueset A: 'x'"
           "already declared")
          ("unknown system" "library T using FHIR version '4.0.1' code A: '1' from B" "Unknown code system 'B'")
          ("unknown system library" "library T using FHIR version '4.0.1' code A: '1' from B.C"
           "Unknown library 'B'")
          ("codesystems" "library T using FHIR version '4.0.1' valueset A: 'x' codesystems { B }"
           "'codesystems'")
          ("late declaration" "library T using FHIR version '4.0.1' context Patient valueset A: 'x'"
           "before the context")
          ("no helpers" "library T using FHIR version '4.0.1' context Patient define R: Patient.id = 'a'"
           "Include FHIRHelpers"))
        do (apply #'fhir-cql-test-error label source nil fragments)))

(defun fhir-cql-test-limits ()
  (flet ((repeat (text count)
           (with-output-to-string (out) (dotimes (index count) (write-string text out)))))
    (fhir-cql-test-error "nesting" (fhir-cql-test-source "define R: ~A" (repeat "(" 1000)) nil
                         "nested levels")
    (fhir-cql-test-error "path" (fhir-cql-test-source "define R: Patient~A" (repeat ".extension" 100))
                         nil "nested levels")
    (fhir-cql-test-error "expansion"
                         (fhir-cql-test-source
                          "define A0: exists Obs~%~{define A~D: A~D and ~:*A~D~%~}"
                          (loop for index from 1 to 40 append (list index (1- index))))
                         nil "1024 nodes"))
  ;; Damaged source has to give either a document or a CQL error.
  (let* ((source (fhir-cql-test-source "define R: exists ([Observation: category in Labs] O
  where (O.value as FHIR.Quantity).value.value >= 1 and not (O.code in C.Labs)
  return all O.component.code.coding) or C.Flag is not null
define S: Count(C.Events E where E.id.value != 'x' return Patient.name.given)"))
         (tokens (cql-tokenize source))
         (texts (loop for token across tokens
                      unless (eq (cql-token-kind token) :end)
                        collect (let ((text (cql-token-text token)))
                                  (case (cql-token-kind token)
                                    (:string (format nil "'~A'" text))
                                    (:identifier (format nil "\"~A\"" text))
                                    (t text))))))
    (flet ((try (texts)
             (handler-case (compile-fhir-cql (format nil "~{~A ~}" texts))
               (cql-error () nil))))
      (assert (try texts))
      (loop for index from 0 below (length texts)
            for start = (subseq texts 0 index) for rest = (nthcdr index texts)
            do (try start)
               (try (append start (rest rest)))
               (try (append start (list (first rest)) rest))
               (try (append start (list (second rest) (first rest)) (cddr rest))))))
  (let ((name "FhirCqlTestNameThatIsNotASymbol"))
    (compile-fhir-cql (fhir-cql-test-source "define ~A: [Observation] ~:*~A return ~:*~A.id" name))
    (assert (null (find-symbol name '#:cqlbase)))
    (assert (null (find-symbol (string-upcase name) '#:cqlbase)))))

(defun test-fhir-cql ()
  (fhir-cql-test-shapes)
  (fhir-cql-test-document)
  (fhir-cql-test-indexed-plans)
  (fhir-cql-test-rejections)
  (fhir-cql-test-limits)
  t)
