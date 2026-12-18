(in-package #:cqlbase)

;;; Load after src/load.lisp and run (TEST-PLANNER WORK). WORK is a directory
;;; pathname. The only input is synthetic NDJSON written there.
;;;
;;; Each expression is answered three ways. The oracle reads the raw NDJSON with
;;; Yason and evaluates plain Lisp predicates, without the engine's JSON reader,
;;; plans or postings. PLANNER-BASELINE materializes every operand in source
;;; order through MEMBERSHIP and OBSERVATION-COUNTS. EXECUTE-QUERY is under test.

(defparameter +planner-loinc+ "http://loinc.org")
(defparameter +planner-other+ "https://example.org/codes")
(defparameter +planner-icd+ "http://hl7.org/fhir/sid/icd-10-cm")
(defparameter +planner-ucum+ "http://unitsofmeasure.org")
(defparameter +planner-common+ "17861-6")

;;; Synthetic data

(defun planner-resources ()
  "Return NDJSON lines. Bulk patients are skewed, edge patients are explicit."
  (let ((lines nil) (events 0)
        (dates #("2026-01-01T00:00:00.000Z" "2025-12-31T23:59:59.999Z" "2026-12-31T23:59:59.999Z"
                 "2027-01-01T00:00:00.000Z" "2025-12-31T22:00:00-02:00" "2026-01-01T01:59:59.9+02:00" nil))
        ;; Seven dates and nine quantities, so consecutive events cover all pairs.
        (quantities `#(("10" ,+planner-ucum+ "mg/dL") ("9.99" ,+planner-ucum+ "mg/dL")
                       ("12.5" ,+planner-ucum+ "mg/dL") ("12.5" ,+planner-ucum+ "mmol/L")
                       ("11" "urn:other-units" "mg/dL") ("11" nil "mg/dL") ("11" ,+planner-ucum+ nil)
                       (nil ,+planner-ucum+ "mg/dL") nil)))
    (labels ((patient (id)
               (push (format nil "{\"resourceType\":\"Patient\",\"id\":\"~A\"}" id) lines))
             (event (type id codings &optional date quantity)
               (push (format nil "{\"resourceType\":\"~A\",\"id\":\"e~D\",\"subject\":{\"reference\":\"Patient/~A\"},~
                                  \"code\":{\"coding\":[~:{{\"system\":\"~A\",\"code\":\"~A\"}~:^,~}]}~
                                  ~@[,\"effectiveDateTime\":\"~A\"~]~@[,\"valueQuantity\":{~{~A~^,~}}~]}"
                             type (incf events) id codings date
                             (destructuring-bind (&optional value system code) quantity
                               (remove nil (list (and value (format nil "\"value\":~A" value))
                                                 (and system (format nil "\"system\":\"~A\"" system))
                                                 (and code (format nil "\"code\":\"~A\"" code))))))
                     lines))
             (obs (id code &optional (date (aref dates (mod events 7)))
                             (quantity (aref quantities (mod events 9))))
               (event "Observation" id `((,+planner-loinc+ ,code)) date quantity)))
      ;; P1, P10 and P100 share prefixes. 90% have the common code, P7 very often.
      (loop for i from 1 to 600 for id = (format nil "P~D" i) do
        (patient id)
        (if (= 3 (mod i 10))
            (when (oddp (floor i 10))
              (event "Observation" id `((,+planner-other+ ,+planner-common+))))
            (loop repeat (if (= i 7) 300 (1+ (mod i 3))) do (obs id +planner-common+)))
        (when (= 3 (mod i 97)) (obs id "rare"))
        (when (zerop (mod i 17)) (obs id "17861"))
        (when (evenp i) (event "Condition" id `((,+planner-icd+ "E11.9")))))
      (let ((in "2026-06-01T12:00:00Z") (out "2024-06-01T12:00:00Z")
            (high `("12" ,+planner-ucum+ "mg/dL")) (low `("5" ,+planner-ucum+ "mg/dL"))
            (common `(,+planner-loinc+ ,+planner-common+)))
        (mapc #'patient (list "edge" "edge-split" "edge-repeat" "edge-wrong" "edge-high" "edge-null"
                              "p1" "P1-0" "P1.0"
                              (make-string 63 :initial-element #\Z) (make-string 64 :initial-element #\Z)))
        ;; The date and the quantity match on different Observations.
        (obs "edge-split" +planner-common+ in low)
        (obs "edge-split" +planner-common+ out high)
        ;; One Observation repeats the Coding and also carries the rare code.
        (event "Observation" "edge-repeat" `(,common (,+planner-loinc+ "rare") ,common) in high)
        ;; System and code match only in separate Codings.
        (event "Observation" "edge-wrong" `((,+planner-other+ ,+planner-common+) (,+planner-loinc+ "718-7")) in high)
        (event "Condition" "edge-wrong" `((,+planner-other+ "E11.9") (,+planner-icd+ "X")))
        (obs "edge-high" +planner-common+ in high)
        (obs "edge-high" +planner-common+ in high)
        (obs "edge-high" "rare" in low)
        (event "Condition" "edge-high" `((,+planner-other+ "X") (,+planner-icd+ "E11.9")))
        (obs "edge-null" +planner-common+ nil high)
        (obs "P1.0" "rare" in high)
        (obs (make-string 64 :initial-element #\Z) +planner-common+ in high)))
    (nreverse lines)))

(defun planner-write (path lines)
  (with-open-file (out path :direction :output :if-exists :supersede :external-format :utf-8)
    (format out "~{~A~%~}" lines))
  path)

;;; Oracle over raw resources. RS is the list of one patient's events.

(defun planner-get (value &rest keys)
  (dolist (key keys value)
    (setf value (and (hash-table-p value) (gethash key value)))))

(defun planner-instant (text)
  "Milliseconds in UTC for the timestamps written above."
  (flet ((num (start end) (parse-integer text :start start :end end)))
    (let* ((zone (position-if (lambda (c) (find c "Z+-")) text :start 19))
           (fraction (subseq text (min zone 20) zone))
           (west (if (char= #\Z (char text zone)) 0
                     (* (if (char= #\+ (char text zone)) -1 1)
                        (+ (num (+ zone 1) (+ zone 3)) (/ (num (+ zone 4) (+ zone 6)) 60))))))
      (+ (* 1000 (encode-universal-time (num 17 19) (num 14 16) (num 11 13)
                                        (num 8 10) (num 5 7) (num 0 4) west))
         (if (string= "" fraction) 0
             (* (parse-integer fraction) (expt 10 (- 3 (length fraction)))))))))

(defun planner-year-p (r)
  (let ((date (planner-get r "effectiveDateTime")))
    (and date (<= (planner-instant "2026-01-01T00:00:00.000Z") (planner-instant date)
                  (planner-instant "2026-12-31T23:59:59.999Z")))))

(defun planner-amount-p (r)
  (let ((value (planner-get r "valueQuantity" "value")))
    (and (equal +planner-ucum+ (planner-get r "valueQuantity" "system"))
         (equal "mg/dL" (planner-get r "valueQuantity" "code"))
         (realp value) (>= value 10))))

(defun planner-high-p (r) (and (planner-year-p r) (planner-amount-p r)))

(defun planner-tally (rs &optional code (test #'identity) (system +planner-loinc+) (type "Observation"))
  "Count resources, not Codings. Both parts must match in one Coding."
  (count-if (lambda (r)
              (and (equal type (planner-get r "resourceType"))
                   (or (null code)
                       (some (lambda (coding) (and (equal system (planner-get coding "system"))
                                                   (equal code (planner-get coding "code"))))
                             (planner-get r "code" "coding")))
                   (funcall test r)))
            rs))

(defun planner-queries ()
  "Rows of (name shape CQL oracle). SHAPE keeps the fixture from becoming vacuous."
  (let* ((common +planner-common+)
         (year "(O.effective as FHIR.dateTime).value during Interval[@2026-01-01T00:00:00.000Z, @2026-12-31T23:59:59.999Z]")
         (unit "(O.value as FHIR.Quantity).system.value = 'http://unitsofmeasure.org' and (O.value as FHIR.Quantity).code.value = 'mg/dL'")
         (ten "(O.value as FHIR.Quantity).value.value >= 10.0"))
    (labels ((codes (code &optional (system "LOINC")) (format nil "[Observation: Code '~A' from ~A]" code system))
             (where (code &rest tests) (format nil "(~A O where ~{~A~^ and ~})" (codes code) tests))
             (any (source) (format nil "exists ~A" source))
             (tally (source) (format nil "Count(~A)" source))
             (row (name shape cql oracle) (list name shape cql oracle))
             (has (&rest arguments) (lambda (rs) (plusp (apply #'planner-tally rs arguments))))
             (tallies (&rest arguments) (lambda (rs) (apply #'planner-tally rs arguments)))
             (both (&rest tests) (lambda (rs) (every (lambda (test) (funcall test rs)) tests)))
             (at-least (n f) (lambda (rs) (>= (funcall f rs) n))))
      (let ((has-common (has common)) (has-rare (has "rare")) (has-year (has common #'planner-year-p))
            (has-high (has common #'planner-high-p))
            (diabetic (has "E11.9" #'identity +planner-icd+ "Condition")))
        (list
         (row "Common" :some (any (codes common)) has-common)
         (row "Rare" :some (any (codes "rare")) has-rare)
         (row "Absent" :none (any (codes "absent")) (has "absent"))
         (row "CodePrefix" :some (any (codes "17861")) (has "17861"))
         (row "OtherSystem" :some (any (codes common "OTHER")) (has common #'identity +planner-other+))
         (row "RareWrongSystem" :none (any (codes "rare" "OTHER")) (has "rare" #'identity +planner-other+))
         (row "Diagnosis" :some "exists [Condition: Code 'E11.9' from ICD]" diabetic)
         (row "Year" :some (any (where common year)) has-year)
         (row "High" :some (any (where common year unit ten)) has-high)
         (row "HighReversed" :some (any (where common ten unit year)) has-high)
         (row "Amount" :some (any (where common unit ten)) (has common #'planner-amount-p))
         (row "AbsentHigh" :none (any (where "absent" year unit ten)) (has "absent" #'planner-high-p))
         (row "NotCommon" :some "not Common" (complement has-common))
         (row "NotAbsent" :all "not Absent" (constantly t))
         (row "NotHigh" :some "not High" (complement has-high))
         (row "RareAndCommon" :some "Rare and Common" (both has-rare has-common))
         (row "CommonAndRare" :some "Common and Rare" (both has-rare has-common))
         (row "AbsentAndCommon" :none "Absent and Common" (constantly nil))
         (row "CommonAndAbsent" :none "Common and Absent" (constantly nil))
         (row "RareNotCommon" :some "Rare and not Common" (both has-rare (complement has-common)))
         (row "NotCommonRare" :some "not Common and Rare" (both has-rare (complement has-common)))
         (row "NotBoth" :some "not (Rare and Common)" (complement (both has-rare has-common)))
         (row "Neither" :some "not Rare and not Common" (both (complement has-rare) (complement has-common)))
         (row "Contradiction" :none "Common and not Common" (constantly nil))
         ;; These filters match on possibly different events, unlike High.
         (row "YearAndAmount" :some "Year and Amount" (both has-year (has common #'planner-amount-p)))
         (row "Gap" :some "Diagnosis and not Year" (both diabetic (complement has-year)))
         (row "HighRareDiagnosis" :some "Diagnosis and Common and High and Rare" (both diabetic has-high has-rare))
         (row "AbsentDiagnosis" :none "Absent and Diagnosis" (constantly nil))
         (row "Total" :integer "Count([Observation])" (tallies))
         (row "CommonCount" :integer (tally (codes common)) (tallies common))
         (row "RareCount" :integer (tally (codes "rare")) (tallies "rare"))
         (row "AbsentCount" :integer (tally (codes "absent")) (tallies "absent"))
         (row "YearCount" :integer (tally (where common year)) (tallies common #'planner-year-p))
         (row "HighCount" :integer (tally (where common year unit ten)) (tallies common #'planner-high-p))
         (row "RepeatCommon" :some "CommonCount >= 2" (at-least 2 (tallies common)))
         (row "RepeatHigh" :some "HighCount >= 2" (at-least 2 (tallies common #'planner-high-p)))
         (row "ZeroOrMore" :all "AbsentCount >= 0" (constantly t))
         (row "AbsentOnce" :none "AbsentCount >= 1" (constantly nil))
         (row "RareRepeatHigh" :some "Rare and RepeatHigh"
              (both has-rare (at-least 2 (tallies common #'planner-high-p)))))))))

(defun planner-library (queries)
  (format nil "library Planner version '1.0.0'~%using FHIR version '4.0.1'~%~
               include FHIRHelpers version '4.0.1' called FHIRHelpers~%~
               codesystem LOINC: '~A'~%codesystem OTHER: '~A'~%codesystem ICD: '~A'~%context Patient~%~
               ~:{define ~A: ~*~A~%~}"
          +planner-loinc+ +planner-other+ +planner-icd+ queries))

(defun planner-expected (path queries)
  "Return sorted patient IDs and a table of query name to (id . value) rows."
  (let ((ids nil) (events (make-hash-table :test 'equal)) (answers (make-hash-table :test 'equal)))
    (with-open-file (in path :external-format :utf-8)
      (loop for line = (read-line in nil) while line
            for r = (yason:parse line :json-arrays-as-vectors nil) do
              (if (equal "Patient" (planner-get r "resourceType"))
                  (push (planner-get r "id") ids)
                  (push r (gethash (subseq (planner-get r "subject" "reference") 8) events)))))
    (setf ids (sort ids #'string<))
    (loop for (name nil nil oracle) in queries do
      (setf (gethash name answers)
            (loop for id in ids collect (cons id (funcall oracle (gethash id events))))))
    (values ids answers)))

;;; Comparison

(defun planner-baseline (in plan)
  "Evaluate PLAN on a plain snapshot stream without choosing an access path.
Keep this independent of strategy selection if MEMBERSHIP starts to use it."
  (if (eq :observation-count (getf plan :operation))
      (observation-counts in nil plan)
      (let ((predicate (membership in plan)) (ids nil))
        (patient-rows in (nth-value 1 (read-header in))
                      (lambda (id n) (declare (ignore n))
                        (when (funcall predicate id) (push id ids))))
        (coerce (nreverse ids) 'vector))))

(defun planner-rows (value)
  "Comparable lists: (id . n) sorted by ID for integers, else IDs in result order."
  (if (hash-table-p value)
      (sort (loop for id being the hash-keys of value using (hash-value n) collect (cons id n))
            #'string< :key #'car)
      (coerce value 'list)))

(defun planner-compare (where expected function)
  "Call FUNCTION. Report a difference or an engine error with its context."
  (let ((actual (handler-case (funcall function)
                  (error (cause) (error "Planner test, ~A: engine failed: ~A" where cause)))))
    (unless (equal expected actual)
      (if (and (listp expected) (listp actual) (or expected actual) (not (eq actual t)))
          (flet ((sample (rows)
                   (let ((*print-pretty* nil))
                     (prin1-to-string (subseq rows 0 (min 5 (length rows)))))))
            (let ((missing (set-difference expected actual :test #'equal))
                  (extra (set-difference actual expected :test #'equal)))
              (error "Planner test, ~A: expected ~D rows, got ~D. ~:[Order or duplicates differ~;~
                      ~D missing, for example ~A. ~D unexpected, for example ~A~]"
                     where (length expected) (length actual) (or missing extra)
                     (length missing) (sample missing) (length extra) (sample extra))))
          (error "Planner test, ~A: expected ~S, got ~S" where expected actual)))))

(defun planner-fails (where text function)
  "FUNCTION must signal an error that mentions TEXT."
  (let ((message (handler-case (progn (funcall function) nil)
                   (error (cause) (princ-to-string cause)))))
    (unless (and message (search text message))
      (error "Planner test, ~A: expected an error with ~S, got ~S" where text message))))

(defun planner-check-oracle (answers queries)
  "Pin hand-computed edge answers and reject a fixture that proves nothing."
  (loop for (id . values) in
        '(("edge" ("Common") ("NotCommon" . t) ("Total" . 0) ("CommonCount" . 0) ("ZeroOrMore" . t))
          ("edge-split" ("High") ("YearAndAmount" . t) ("YearCount" . 1) ("CommonCount" . 2))
          ("edge-repeat" ("High" . t) ("RareAndCommon" . t) ("CommonCount" . 1) ("RepeatCommon"))
          ("edge-wrong" ("Common") ("OtherSystem" . t) ("Diagnosis") ("Total" . 1))
          ("edge-high" ("HighCount" . 2) ("RepeatHigh" . t) ("Diagnosis" . t) ("Gap"))
          ("edge-null" ("Year") ("Amount" . t) ("NotHigh" . t))
          ("P1.0" ("RareNotCommon" . t)) ("P7" ("CommonCount" . 300)) ("p1" ("Common")))
        do (loop for (name . value) in values
                 for actual = (cdr (assoc id (gethash name answers) :test #'equal))
                 do (unless (equal value actual)
                      (error "Planner oracle, ~A for ~A: expected ~S, got ~S" name id value actual))))
  (loop for (name shape) in queries
        for rows = (gethash name answers) for n = (count-if #'cdr rows) do
          (unless (ecase shape
                    (:integer t) (:none (zerop n)) (:all (= n (length rows)))
                    (:some (< 0 n (length rows))))
            (error "Planner fixture: ~A matches ~D of ~D patients, expected ~(~A~)"
                   name n (length rows) shape))))

(defun test-planner (work)
  (let* ((lines (planner-resources))
         (input (planner-write (merge-pathnames "planner.ndjson" work) lines))
         (partial (planner-write (merge-pathnames "planner-partial.ndjson" work)
                                 (remove-if (lambda (line) (search "\"Condition\"" line)) lines)))
         (compact (merge-pathnames "planner-v2.db" work))
         (full (merge-pathnames "planner-v3.db" work))
         (uncovered (merge-pathnames "planner-partial.db" work))
         (queries (planner-queries))
         (library (planner-library queries)))
    (multiple-value-bind (ids answers) (planner-expected input queries)
      (planner-check-oracle answers queries)
      (import-database compact (list input))
      (import-database full (list input) :retain t)
      (import-database uncovered (list partial))
      ;; Interleave handles so a prepared query cannot keep one snapshot's state.
      (with-database (v2 compact)
        (with-database (v3 full)
          (with-database (no-conditions uncovered)
            (loop for (name shape cql) in queries
                  for query = (prepare-cql library name)
                  for integer = (eq shape :integer)
                  for rows = (gethash name answers)
                  for expected = (if integer rows (loop for (id . value) in rows when value collect id))
                  do
              (flet ((check-cohort (label db)
                       (planner-compare (format nil "~A ~A cohort" label name) expected
                                        (lambda () (planner-rows (execute-query db query))))
                       (if integer
                           (planner-fails (format nil "~A ~A count" label name) "requires a Boolean"
                                          (lambda () (execute-query db query :count t)))
                           (planner-compare (format nil "~A ~A count" label name) (length expected)
                                            (lambda () (execute-query db query :count t))))))
                (loop for (label db path) in (list (list "v2" v2 compact) (list "v3" v3 full)) do
                  (with-open-file (in path :external-format :utf-8)
                    (planner-compare (format nil "~A ~A unoptimized" label name) expected
                                     (lambda () (planner-rows (planner-baseline in (prepared-query-plan query))))))
                  (check-cohort label db)
                  (loop for (id . value) in rows do
                    (planner-compare (format nil "~A ~A Patient/~A" label name id) value
                                     (lambda () (execute-query db query :patient id))))
                  ;; Prefixes and extensions of known IDs are still unknown.
                  (dolist (id '("P" "P1000" "edge-" "ZZZ"))
                    (assert (not (member id ids :test #'equal)))
                    (planner-fails (format nil "~A ~A" label name) (format nil "Unknown Patient/~A" id)
                                   (lambda () (execute-query db query :patient id)))))
                ;; Skipping an operand must not hide missing Condition coverage.
                (if (or (search "Diagnosis" cql) (search "[Condition" cql))
                    (loop for options in '(() (:count t) (:patient "edge")) do
                      (planner-fails (format nil "partial ~A ~S" name options) "No Condition coverage"
                                     (lambda () (apply #'execute-query no-conditions query options))))
                    (check-cohort "partial" no-conditions)))))))))
  t)

(defun test-explain (work)
  (let ((library (planner-library (planner-queries))))
    ;; An empty driver must not hide a malformed date in another group.
    (let* ((bad (merge-pathnames "planner-date.db" work))
           (input (planner-write (merge-pathnames "planner-date.ndjson" work)
                                 '("{\"resourceType\":\"Patient\",\"id\":\"A\"}"
                                   "{\"resourceType\":\"Observation\",\"id\":\"b\",\"subject\":{\"reference\":\"Patient/A\"},\"code\":{\"coding\":[{\"system\":\"http://loinc.org\",\"code\":\"17861-6\"}]},\"effectiveDateTime\":\"2026\"}")))
           (query (prepare-cql (format nil "~A~%define Probe: Absent and Year~%" library) "Probe")))
      (import-database bad (list input))
      (with-database (db bad)
        (assert (equal "empty-group" (gethash "strategy" (explain-query db query))))
        (planner-fails "empty driver" "Expected full effectiveDateTime"
                       (lambda () (execute-query db query)))))
    (with-database (db (merge-pathnames "planner-v3.db" work))
      (labels ((plan (name &rest args) (apply #'explain-query db (prepare-cql library name) args))
               (read-for (doc code)
                 (find code (gethash "reads" doc) :key (lambda (item) (gethash "code" item)) :test #'equal)))
        (dolist (name '("CommonAndRare" "RareAndCommon"))
          (let ((doc (plan name)))
            (assert (equal "code-group-scan" (gethash "strategy" doc)))
            (assert (equal "driver" (gethash "access" (read-for doc "rare"))))
            (assert (equal "patient-seek" (gethash "access" (read-for doc "17861-6"))))
            (assert (< (gethash "postings" (read-for doc "rare")) (gethash "patients" doc)))
            (assert (equal "population-scan" (gethash "strategy" (plan name :values t))))))
        (assert (equal "population-scan" (gethash "strategy" (plan "NotCommon"))))
        (assert (equal "empty-group" (gethash "strategy" (plan "CommonAndAbsent"))))
        (assert (equal "patient-lookup" (gethash "strategy" (plan "Total" :patient "P1"))))
        (assert (equal "patient-seek" (gethash "strategy" (plan "High" :patient "P1"))))
        (assert (equal "count" (gethash "mode" (plan "Rare" :count t))))
        (assert (equal "and" (planner-get (read-for (plan "High") "17861-6") "eventFilter" "op")))
        (assert (handler-case (progn (plan "Common" :patient "Missing") nil) (unknown-patient () t)))
        (let ((doc (plan "HighRareDiagnosis")))
          (assert (find-if (lambda (r) (and (gethash "eventFilter" r)
                                            (equal "code-group-scan" (gethash "access" r))))
                           (gethash "reads" doc)))
          (assert (equalp doc (parse-document (with-output-to-string (out) (yason:encode doc out)))))))))
  t)
