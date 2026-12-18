(in-package #:cqlbase)

(defun lab-expansion (version code &optional (total 1))
  (cql-object "resourceType" "ValueSet" "url" "urn:labs" "version" version
              "expansion" (cql-object "total" total "contains"
                                      (vector (cql-object "system" "http://loinc.org" "code" code)))))

(defun test-retained-changes (work)
  (let* ((root (create-store (merge-pathnames "sparse/" work) '("tests/data")))
         (source "library Samples version '1'
using FHIR version '4.0.1'
include FHIRHelpers version '4.0.1' called H
valueset Labs: 'urn:labs' version '1'
context Patient
define HasLab: exists [Observation: Labs]
define Results: [Observation] O return all (O.value as FHIR.boolean).value
define GivenNames: Patient.name.given.value
define Categories: [Observation] O where O.category in Labs return all O.id.value
define SampleCount: Count([Observation])")
         (ca (lab-expansion "1" "17861-6"))
         (set (prepare-library (compile-cql source) :value-sets (list ca)))
         (sample "{\"resourceType\":\"Observation\",\"id\":\"sample\",\"subject\":{\"reference\":\"Patient/C\"},\"valueBoolean\":false,\"category\":[{\"coding\":[{\"system\":\"http://loinc.org\",\"code\":\"17861-6\"}]}]}")
         (person "{\"resourceType\":\"Patient\",\"id\":\"C\",\"name\":[{\"given\":[\"Test\",\"One\"]},{\"given\":[\"Two\"]}]}")
         (token nil))
    (with-live-database (live root :durable t)
      (materialize-cql live "labs" source "HasLab" :value-sets (list ca))
      (setf token (nth-value 1 (subscribe-view live "labs")))
      (apply-batch live (list (insert-resource sample) (replace-resource "Patient/C" person)))
      (assert (null (view-result live "labs" :patient "C"))))
    (clrhash ca)
    (with-store (db root)
      (flet ((run (name) (execute-query db (prepare-definition set name) :patient "C")))
        (assert (equalp #(nil) (run "Results")))
        (assert (equalp #("Test" "One" "Two") (run "GivenNames")))
        (assert (equalp #("sample") (run "Categories")))
        (assert (= 1 (run "SampleCount")))
        (assert (= 1 (execute-query db (prepare-query "tests/clinical/Clinical.cql" "ObservationCount")
                                    :patient "C")))))
    (with-live-database (live root :durable t)
      (let ((record (parse-document sample)))
        (setf (gethash "code" record) (aref (j record "category") 0))
        (apply-batch live (list (replace-resource "Observation/sample"
                                                  (with-output-to-string (s) (yason:encode record s))))))
      (assert (eq t (view-result live "labs" :patient "C")))
      (assert (= 3 (view-result live "labs" :count t)))
      (apply-batch live (list (delete-resource "Observation/sample")))
      (assert (null (view-result live "labs" :patient "C"))))
    (assert (equal '(2 3 2) (mapcar (lambda (item) (getf item :after-count))
                                    (view-changes root "labs" token))))))

(defun test-resource-values (work)
  (let* ((input (merge-pathnames "values.ndjson" work))
         (path (merge-pathnames "values.db" work))
         (source "library Values version '1'
using FHIR version '4.0.1'
include FHIRHelpers version '4.0.1' called H
valueset StatusVS: 'urn:labs' version '1'
context Patient
define Threshold: Count([Observation] O where (O.value as FHIR.Quantity).value >= 7.3)
define Exact: Count([Observation] O where (O.value as FHIR.Quantity).value = 7.3)
define Small: Count([Observation] O where (O.value as FHIR.Quantity).value < 7.3)
define Five: Count([Observation] O where (O.value as FHIR.Quantity).value = 5)
define Codes: Count([Observation] O return distinct O.code)
define FinalCount: Count([Observation] O where O.status in StatusVS)
define HasTask: exists [Task]
define HasAllergy: exists [AllergyIntolerance]
define AppointmentCount: Count([Appointment])
define ValueCount: Count([Observation] O where O.value is not null)
define EffectiveCount: Count([Observation] O where O.effective is not null)
define OnsetCount: Count([Condition] C where C.onset is not null)
define Issued: Count([Observation] O where O.issued.value = @2024-02-01T00:00:00.000Z)
define Inside: Count([Observation] O where O.issued.value in Interval[@2024-01-01T00:00:00.000Z, @2024-02-01T00:00:00.000Z])")
         (doc (compile-cql source))
         (vs (lab-expansion "1" "final"))
         (set (prepare-library doc :value-sets (list vs))))
    (with-open-file (out input :direction :output :if-exists :supersede)
      (write-line "{\"resourceType\":\"Patient\",\"id\":\"A\"}" out)
      (write-line "{\"resourceType\":\"Task\",\"id\":\"t\",\"for\":{\"reference\":\"Patient/A\"}}" out)
      (write-line "{\"resourceType\":\"AllergyIntolerance\",\"id\":\"x\",\"patient\":{\"reference\":\"https://example.org/Patient/A\"}}" out)
      (write-line "{\"resourceType\":\"Condition\",\"id\":\"c\",\"subject\":{\"reference\":\"Patient/A\"},\"onsetAge\":{\"value\":20}}" out)
      (loop for i from 1
            for value in '("7.3" "5" "5.0" nil)
            do (format out "{\"resourceType\":\"Observation\",\"id\":\"o~D\",\"subject\":{\"reference\":\"Patient/A\"},\"status\":\"final\",\"code\":{\"coding\":[{\"system\":\"s\",\"code\":\"~D\"}]},~A,~A}~%"
                       i (mod i 2)
                       (if value (format nil "\"valueQuantity\":{\"value\":~A}" value) "\"valueRange\":{\"low\":{\"value\":4}}")
                       (if (= i 1) "\"issued\":\"2024-02-01T00:00:00Z\""
                           "\"effectiveInstant\":\"2024-01-01T00:00:00Z\""))))
    (import-database path (list (namestring input)) :retain t)
    (with-database (db path)
      (flet ((run (name &optional (graph set))
               (execute-query db (prepare-definition graph name) :patient "A")))
        (loop for (name expected) in '(("Threshold" 1) ("Exact" 1) ("Small" 2) ("Five" 2)
                                       ("Codes" 2) ("FinalCount" 4) ("HasTask" t) ("ValueCount" 4)
                                       ("EffectiveCount" 3) ("OnsetCount" 1) ("Issued" 1) ("Inside" 1))
              do (assert (eql expected (run name)) () "Wrong result for ~A" name))
        (check-error "Expected a relative Patient" (run "HasAllergy"))
        (check-error "Unsupported patient link" (run "AppointmentCount"))
        (let* ((expr (j (qi-declaration (j doc "library") "statements" "Inside") "expression"))
               (interval (aref (j (j (j expr "source") "where") "operand") 1)))
          (setf (gethash "highClosed" interval) 'yason:false)
          (check-error "Unsupported open interval"
            (prepare-definition (prepare-library doc :value-sets (list vs)) "Inside")))
        (let ((exp (j vs "expansion")))
          (setf (gethash "total" exp) 2
                (gethash "contains" exp) (vector (aref (j exp "contains") 0)
                                                 (cql-object "system" "other" "code" "final")))
          (check-error "Ambiguous code" (run "FinalCount" (prepare-library doc :value-sets (list vs)))))))))

(defun test-libraries (work)
  (test-resource-values work)
  (test-retained-changes work)
  (let* ((path (merge-pathnames "library.db" work))
         (one (compile-cql "library Terms version '1'
using FHIR version '4.0.1'
valueset Labs: 'urn:labs' version '1'
context Patient
define Selected: [Observation: Labs]"))
         (two (compile-cql "library Terms version '2'
using FHIR version '4.0.1'
valueset Labs: 'urn:labs' version '2'
context Patient
define Selected: [Observation: Labs]"))
         (source "library Study version '6'
using FHIR version '4.0.1'
include FHIRHelpers version '4.0.1' called H
include Terms version '2' called Ref
valueset Calcium: 'urn:labs' version '1'
context Patient
define Old: exists [Observation: Calcium]
define New: exists Ref.Selected
define Matches: [Observation] O where O.code in Calcium return all O.id.value
define Filter: [Observation] O where O.status = 'final' return all O.id.value
define Number: Count(Ref.Selected)
define Ids: Ref.Selected O return all O.id.value")
         (ca (lab-expansion "1" "17861-6"))
         (hb (lab-expansion "2" "718-7"))
         (doc (compile-cql source))
         (graph (prepare-library doc :libraries (list one two) :value-sets (list hb ca))))
    (check-error "Missing library" (prepare-library doc :libraries (list one) :value-sets (list ca hb)))
    (check-error "Missing ValueSet" (prepare-library doc :libraries (list two) :value-sets (list ca)))
    (check-error "Incomplete ValueSet"
      (prepare-library one :value-sets (list (lab-expansion "1" "17861-6" 2))))
    (check-error "Duplicate ValueSet" (prepare-library one :value-sets (list ca ca)))
    (check-error "Ambiguous ValueSet"
      (prepare-library (compile-cql "library Sample using FHIR version '4.0.1'
valueset Labs: 'urn:labs' context Patient define Selected: [Observation: Labs]")
                       :value-sets (list ca hb)))
    (check-error "Circular library include"
      (prepare-library (compile-cql "library Root version '1' using FHIR version '4.0.1'
include Leaf version '1' called L context Patient define R: L.X")
                       :libraries (list (compile-cql "library Leaf version '1' using FHIR version '4.0.1'
include Root version '1' called R context Patient define X: R.R"))))
    (let ((invalid (local-document two)))
      (setf (gethash "version" (aref (elm-definitions (j invalid "library") "usings") 1)) "5.0.0")
      (check-error "data model" (prepare-library doc :libraries (list invalid) :value-sets (list hb ca))))
    (import-database path '("tests/data") :retain t)
    ;; Neither the source objects nor their expansion objects alias a prepared query.
    (clrhash two)
    (clrhash hb)
    (with-database (db path)
      (flet ((run (name &rest args) (apply #'execute-query db (prepare-definition graph name) args)))
        (assert (equalp #("A" "D") (run "Old")))
        (assert (equalp #("E") (run "New")))
        (assert (equalp #("a1" "a2") (run "Matches" :patient "A")))
        (assert (equalp #() (run "Matches" :patient "E")))
        (assert (equalp #("a1" "a2") (run "Filter" :patient "A")))
        (assert (equalp #("e1") (run "Ids" :patient "E")))
        (assert (= 0 (run "Number" :patient "C")))
        (assert (= 1 (run "Number" :patient "E")))
        (check-error "Unknown Patient" (run "Ids" :patient "Unknown"))
        (dolist (name '("Old" "New" "Matches" "Filter" "Ids" "Number"))
          (let ((query (prepare-definition graph name)))
            (dolist (workers '(1 2 4))
              (assert (equalp (run name)
                              (execute-query-parallel db query :workers workers
                                                      :memory-budget (* 256 1024 1024)))))))))
    t))
