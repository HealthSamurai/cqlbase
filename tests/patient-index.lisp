(in-package #:cqlbase)

;;; Run with (TEST-PATIENT-INDEX work). Every point read is compared with the
;;; full population scan, which never uses the index.

(defparameter *patient-index-source* "library Links version '1'
using FHIR version '4.0.1'
include FHIRHelpers version '4.0.1' called H
context Patient
define Mixed: exists [Observation] or exists [Task] or exists [Medication] or exists [Patient]
define Ids: [Observation] O return all O.id.value
define Tasks: Count([Task])
define Allergies: exists [AllergyIntolerance]
define Constant: 1 = 1")

(defun patient-index-json (type id &optional field reference)
  (format nil "{\"resourceType\":\"~A\",\"id\":\"~A\"~A~A}"
          type id
          (if field (format nil ",\"~A\":{\"reference\":\"~A\"}" field reference) "")
          (if (equal type "Observation")
              ",\"status\":\"final\",\"code\":{\"coding\":[{\"system\":\"s\",\"code\":\"c\"}]}" "")))

(defun patient-index-outcome (function)
  (handler-case (list :value (funcall function))
    (error (cause) (list :error (princ-to-string cause)))))

(defun patient-index-keys (groups id)
  (map 'list (lambda (item) (format nil "~A/~A" (j item "resourceType") (j item "id")))
       (gethash id groups #())))

(defun compare-patient-reads (db query patients)
  "Require the same rows, order and first error as a full scan. Return the outcome kind."
  (let* ((expr (prepared-query-expression query))
         (full (patient-index-outcome (lambda () (group-resources db expr)))))
    (dolist (id patients (first full))
      (let ((point (patient-index-outcome (lambda () (group-resources db expr id)))))
        (if (eq :error (first full))
            (assert (equal full point) () "~A: expected ~S, got ~S" id full point)
            (progn
              (assert (eq :value (first point)) () "~A: ~S" id point)
              (dolist (key (list id :global))
                (assert (equal (patient-index-keys (second full) key)
                               (patient-index-keys (second point) key)))
                (assert (equalp (gethash key (second full)) (gethash key (second point)))))
              (assert (subsetp (loop for k being the hash-keys of (second point) collect k)
                               (list id :global) :test #'equal))))))))

(defun call-counting-base-scans (function)
  (let ((scans (list 0)))
    (sb-int:encapsulate 'map-base-originals 'patient-index-test
                        (lambda (original &rest args)
                          (sb-ext:atomic-incf (car scans))
                          (apply original args)))
    (unwind-protect (funcall function (lambda () (car scans)))
      (sb-int:unencapsulate 'map-base-originals 'patient-index-test))))

(defun test-patient-index (work)
  (let* ((input (merge-pathnames "patient-index.ndjson" work))
         (path (merge-pathnames "patient-index.db" work))
         (set (prepare-library (compile-cql *patient-index-source*)))
         (mixed (prepare-definition set "Mixed")) (ids (prepare-definition set "Ids"))
         (tasks (prepare-definition set "Tasks")) (allergies (prepare-definition set "Allergies"))
         (people '("A" "AA" "B" "a")))
    (flet ((import-rows (rows)
             (with-open-file (out input :direction :output :if-exists :supersede)
               (dolist (row rows) (write-line row out)))
             (import-database path (list (namestring input)) :retain t))
           (edit (db &rest changes) (values (project-batch db (index-changes changes))))
           (task (id patient) (patient-index-json "Task" id "for" (format nil "Patient/~A" patient)))
           (observation (id patient)
             (patient-index-json "Observation" id "subject" (format nil "Patient/~A" patient))))
      (let ((clean (append (mapcar (lambda (id) (patient-index-json "Patient" id)) people)
                           (list (patient-index-json "Medication" "m1")
                                 (patient-index-json "Medication" "m2")
                                 ;; Type names that extend each other stay separate.
                                 (patient-index-json "MedicationRequest" "r" "subject" "Patient/A")
                                 (task "t1" "A") (task "t2" "AA"))
                           (loop for i below 40
                                 collect (observation (format nil "o~D" i) (elt people (mod i 3)))))))
        (import-rows clean)
        (with-database (db path)
          (call-counting-base-scans
           (lambda (scans)
             (let ((before (execute-query db ids :patient "A")))
               (assert (= 14 (length before)))
               (assert (= 1 (funcall scans)))
               (dolist (id people) (execute-query db ids :patient id))
               (assert (equalp #() (execute-query db ids :patient "a")))
               (assert (= 1 (funcall scans)))
               ;; Only the missing types need another scan.
               (execute-query db mixed :patient "A")
               (execute-query db tasks :patient "A")
               (assert (= 2 (funcall scans)))
               (assert (eq t (execute-query db (prepare-definition set "Constant") :patient "A")))
               (assert (= 2 (funcall scans)))
               (check-error "Unknown Patient" (execute-query db ids :patient "ghost"))
               (let* ((moved (edit db (replace-resource "Observation/o0" (observation "o0" "B"))
                                   (delete-resource "Observation/o3")
                                   (insert-resource (observation "o00" "A"))
                                   (insert-resource (observation "zz" "A"))
                                   (insert-resource (patient-index-json "Patient" "New"))
                                   (insert-resource (task "t0" "New"))
                                   (delete-resource "Medication/m1")
                                   (insert-resource (patient-index-json "Medication" "m0"))))
                      (again (edit moved (replace-resource "Observation/o0" (observation "o0" "A"))
                                   (delete-resource "Observation/zz"))))
                 (assert (= 14 (length (execute-query moved ids :patient "A"))))
                 (assert (find "o0" (execute-query moved ids :patient "B") :test #'equal))
                 (assert (= 1 (execute-query moved tasks :patient "New")))
                 ;; Successors share the base links. Older handles keep their own view.
                 (assert (= 2 (funcall scans)))
                 (dolist (reader (list db moved again))
                   (dolist (query (list ids mixed tasks))
                     (assert (eq :value (compare-patient-reads
                                         reader query
                                         (if (eq reader db) people (cons "New" people)))))))
                 (assert (equalp before (execute-query db ids :patient "A")))
                 (let ((values (execute-query again ids :values t)))
                   (assert (equalp values (execute-query-parallel again ids :workers 4 :values t
                                                                  :memory-budget (* 256 1024 1024))))
                   (dolist (id people)
                     (assert (equalp (gethash id values) (execute-query again ids :patient id))))))
               ;; Deleting a patient exposes a base reference unless it goes too.
               (let ((lost (edit db (delete-resource "Patient/a") (insert-resource (task "t9" "B"))))
                     (dangling (edit (edit db (replace-resource "Task/t2" (task "t2" "a")))
                                     (delete-resource "Patient/a"))))
                 (assert (eq :value (compare-patient-reads lost tasks '("A" "AA" "B"))))
                 (assert (eq :error (compare-patient-reads dangling tasks '("A" "AA" "B")))))))))
        ;; Concurrent first reads through separate handles build one index.
        (with-database (db path)
          (let ((readers (loop repeat 4 collect (fork-reader db))) (expected (execute-query db ids :values t)))
            (unwind-protect
                 (call-counting-base-scans
                  (lambda (scans)
                    (let ((threads (mapcar (lambda (reader)
                                             (sb-thread:make-thread
                                              (lambda ()
                                                (loop repeat 5 always
                                                  (every (lambda (id)
                                                           (equalp (gethash id expected)
                                                                   (execute-query reader ids :patient id)))
                                                         people)))))
                                           readers)))
                      (assert (every #'identity (mapcar #'sb-thread:join-thread threads)))
                      (assert (= 1 (funcall scans))))))
              (mapc #'close-database readers))
            (assert (= 14 (length (execute-query db ids :patient "A"))))))
        ;; A base patient removed after indexing leaves an unedited reference.
        (import-rows (append clean (list (task "t3" "a"))))
        (with-database (db path)
          (assert (= 1 (execute-query db tasks :patient "a")))
          (let ((lost (edit db (delete-resource "Patient/a"))))
            (assert (eq :error (compare-patient-reads lost tasks '("A" "B"))))
            (check-error "Unresolved patient" (execute-query lost tasks :patient "A"))
            (assert (eq :value (compare-patient-reads (edit lost (delete-resource "Task/t3"))
                                                      tasks '("A" "B"))))
            (assert (= 1 (execute-query db tasks :patient "a")))))
        ;; Errors in the base persist until an edit corrects them.
        (import-rows (append clean
                             (list (task "t3" "ghost") (task "t4" "ghost")
                                   (patient-index-json "AllergyIntolerance" "x" "patient"
                                                       "https://example.org/Patient/A"))))
        (with-database (db path)
          (dolist (query (list tasks mixed allergies))
            (dotimes (i 2) (assert (eq :error (compare-patient-reads db query people)))))
          (assert (eq :value (compare-patient-reads db ids people)))
          (let ((partial (edit db (delete-resource "Task/t3")))
                (found (edit db (insert-resource (patient-index-json "Patient" "ghost"))
                             (replace-resource "AllergyIntolerance/x"
                                               (patient-index-json "AllergyIntolerance" "x"
                                                                   "patient" "Patient/A")))))
            (assert (eq :error (compare-patient-reads partial tasks people)))
            (dolist (query (list tasks mixed allergies))
              (assert (eq :value (compare-patient-reads found query (cons "ghost" people)))))
            (assert (= 2 (execute-query found tasks :patient "ghost")))
            (assert (eq t (execute-query found allergies :patient "A")))))
        ;; A damaged base never publishes partial links.
        (import-rows clean)
        (let ((bytes (with-open-file (in path :element-type '(unsigned-byte 8))
                       (read-octets in 0 (file-length in)))))
          (let ((at (search (sb-ext:string-to-octets (task "t2" "AA")) bytes)))
            (setf (aref bytes at) (logxor 1 (aref bytes at))))
          (with-open-file (out path :direction :output :if-exists :supersede
                                    :element-type '(unsigned-byte 8))
            (write-sequence bytes out)))
        (with-database (db path)
          (dotimes (i 2) (check-error "Checksum mismatch in JSON" (execute-query db ids :patient "A")))
          (assert (zerop (hash-table-count (patient-index-types (database-patient-index db))))))))
    t))
