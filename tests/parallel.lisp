(in-package #:cqlbase)

;;; Load after src/parallel.lisp and tests/planner.lisp, then run
;;; (TEST-PARALLEL WORK). WORK is a directory pathname. All input is synthetic.

(defparameter +parallel-budget+ (* 512 1024 1024))

(defun parallel-rows (value)
  "Keep the result shape, order and every value, including NIL and :NULL."
  (etypecase value
    (integer (list :count value))
    (vector (list :cohort (coerce value 'list)))
    (hash-table (list :values (loop for id being the hash-keys of value using (hash-value v)
                                    collect (cons id v))))))

(defun parallel-agrees (label db query &rest options)
  "Compare every worker count with the single-thread population evaluator."
  (let ((expected (parallel-rows (apply #'execute-query db query options))))
    (dolist (workers '(1 2 3 8))
      (let ((actual (parallel-rows (apply #'execute-query-parallel db query :workers workers
                                          :memory-budget +parallel-budget+ options))))
        (assert (equal expected actual) () "~A ~S, ~D workers: expected ~S, got ~S"
                label options workers expected actual)))
    expected))

(defun parallel-fails (text function)
  (let ((message (handler-case (progn (funcall function) nil)
                   (error (cause) (princ-to-string cause)))))
    (assert (and message (search text message)) () "Expected ~S, got ~S" text message)))

(defun parallel-resources ()
  "Threads and descriptors that a finished call must give back."
  (list (count "CQLbase query worker" (sb-thread:list-all-threads)
               :key #'sb-thread:thread-name :test #'equal)
        #+linux (length (directory "/proc/self/fd/*" :resolve-symlinks nil))))

(defun parallel-literal (type value)
  (%prepare (%expression :literal type "test" nil value nil nil)))

(defun test-parallel-results (db queries library)
  (loop for (name shape) in queries
        for query = (prepare-cql library name) do
          (parallel-agrees name db query)
          (parallel-agrees name db query :values t)
          (if (eq shape :integer)
              (parallel-fails "requires a Boolean"
                              (lambda () (execute-query-parallel db query :workers 2 :count t
                                                                 :memory-budget +parallel-budget+)))
              (parallel-agrees name db query :count t)))
  ;; Null, false, zero and an empty list are four different answers.
  (loop for (type value) in '((:boolean :null) (:boolean nil) (:integer 0) (:integer :null)
                              (:null :null) (:list nil) (:list :null) (:list (1 nil :null "x" (2)))) do
    (let ((rows (parallel-agrees type db (parallel-literal type value) :values t)))
      (assert (every (lambda (row) (equal value (cdr row))) (second rows)))))
  (assert (eq :values (first (parallel-agrees "list" db (parallel-literal :list '(1 2)))))))

(defun test-parallel-bounds (db query)
  (flet ((run (&rest options) (lambda () (apply #'execute-query-parallel db query options))))
    (parallel-fails "Supply :workers" (run :memory-budget +parallel-budget+))
    (parallel-fails "Supply :memory-budget" (run :workers 1))
    (dolist (workers (list 0 -1 1.5 nil (1+ +max-query-workers+)))
      (parallel-fails "Workers must be" (run :workers workers :memory-budget +parallel-budget+)))
    (dolist (budget '(0 -1 nil 1.5))
      (parallel-fails "Memory budget must be" (run :workers 1 :memory-budget budget)))
    (parallel-fails "Choose one result mode"
                    (run :workers 1 :memory-budget +parallel-budget+ :count t :values t)))
  ;; The exact reservation is enough for scalars. One byte less starts nothing.
  (let ((exact (reserved-bytes db 2 :cohort)))
    (assert (equalp (execute-query db query)
                    (execute-query-parallel db query :workers 2 :memory-budget exact)))
    (handler-case (progn (execute-query-parallel db query :workers 2 :memory-budget (1- exact))
                         (error "Expected a memory error"))
      (memory-budget-exceeded (cause)
        (assert (= exact (memory-budget-required cause)))
        (assert (= (1- exact) (memory-budget-limit cause))))))
  ;; Collections are charged as they are retained.
  (let* ((big (parallel-literal :list (make-list 1000 :initial-element 7)))
         (n (hash-table-count (database-patients db)))
         (exact (+ (reserved-bytes db 2 :values) (* n 16000))))
    (assert (= 16000 (retained-bytes (expression-data (prepared-query-expression big)))))
    (assert (= n (hash-table-count (execute-query-parallel db big :workers 2 :memory-budget exact))))
    (handler-case (progn (execute-query-parallel db big :workers 2 :memory-budget (1- exact))
                         (error "Expected a memory error"))
      (memory-budget-exceeded () t))))

(defun parallel-blocked (db query function)
  "Call FUNCTION with a one-worker run whose reader stays locked until the run fails or returns."
  (let* ((run (make-parallel-run :query query :budget 1 :partition 1
                                 :ids (vector "edge") :values (vector nil)))
         (reader (fork-reader db)) (held (sb-thread:make-semaphore)) (done nil)
         (holder (sb-thread:make-thread
                  (lambda ()
                    (sb-thread:with-mutex ((database-lock reader))
                      (sb-thread:signal-semaphore held)
                      (loop until (or done (parallel-run-failure run)) do (sb-thread:thread-yield))
                      ;; Leave time to observe a caller that returns without joining.
                      (sleep 0.1))))))
    (sb-thread:wait-on-semaphore held)
    (unwind-protect (funcall function run (list reader))
      (setf done t)
      (sb-thread:join-thread holder)
      (close-database reader))))

(defun test-parallel-failures (work lines)
  "An error on any patient fails the run with its original condition and leaves no worker."
  (let ((path (merge-pathnames "parallel-bad.db" work))
        (query (prepare-query "tests/clinical/Clinical.cql" "InPeriod")))
    (import-database
     path (list (planner-write
                 (merge-pathnames "parallel-bad.ndjson" work)
                 (append lines
                         (list "{\"resourceType\":\"Patient\",\"id\":\"zz-bad\"}"
                               "{\"resourceType\":\"Observation\",\"id\":\"bad\",\"subject\":{\"reference\":\"Patient/zz-bad\"},\"code\":{\"coding\":[{\"system\":\"http://loinc.org\",\"code\":\"17861-6\"}]},\"effectiveDateTime\":\"2026\"}")))))
    (with-database (db path)
      (let ((before (parallel-resources))
            (message (handler-case (progn (execute-query db query) nil)
                       (error (cause) (princ-to-string cause)))))
        (assert (search "Expected full effectiveDateTime" message))
        (dolist (workers '(1 2 8))
          (parallel-fails message (lambda () (execute-query-parallel db query :workers workers
                                                                     :memory-budget +parallel-budget+))))
        ;; The condition object itself crosses the thread boundary.
        (let ((run (make-parallel-run :query query :budget 1 :partition 1
                                      :ids (vector "absent-patient") :values (vector nil)))
              (reader (fork-reader db)))
          (unwind-protect
               (assert (equal "absent-patient"
                              (handler-case (run-partitions run (list reader))
                                (unknown-patient (cause) (unknown-patient-id cause)))))
            (close-database reader)))
        ;; A caller that times out must stop and join its workers before returning.
        (parallel-blocked db query
          (lambda (run readers)
            (assert (eq :timeout (handler-case (sb-ext:with-timeout 0.2 (run-partitions run readers))
                                   (sb-ext:timeout () :timeout))))
            (assert (eq :cancelled (parallel-run-failure run)))
            (assert (zerop (first (parallel-resources))))))
        ;; A worker killed from outside must not turn into a partial answer.
        (parallel-blocked db query
          (lambda (run readers)
            (let ((killer (sb-thread:make-thread
                           (lambda ()
                             (loop for worker = (find "CQLbase query worker" (sb-thread:list-all-threads)
                                                      :key #'sb-thread:thread-name :test #'equal)
                                   until worker do (sb-thread:thread-yield)
                                   finally (sb-thread:terminate-thread worker))))))
              (parallel-fails "stopped before finishing" (lambda () (run-partitions run readers)))
              (sb-thread:join-thread killer))))
        (assert (equal before (parallel-resources)))
        ;; A failed run does not poison the handle.
        (parallel-agrees "after failure" db (prepare-query "examples/Cohort.cql" "InInitialPopulation"))))))

(defun test-parallel-snapshots (work)
  (let* ((path (merge-pathnames "parallel-pinned.db" work))
         (query (prepare-query "examples/Cohort.cql" "InInitialPopulation"))
         (other (planner-write (merge-pathnames "parallel-other.ndjson" work)
                               '("{\"resourceType\":\"Patient\",\"id\":\"Other\"}"))))
    (flet ((run (db) (execute-query-parallel db query :workers 3 :memory-budget +parallel-budget+)))
      (import-database path '("tests/data"))
      (with-database (old path)
        (import-database path (list other))
        #+linux (assert (equalp #("A" "D") (run old)))
        #-linux (parallel-fails "Cannot reopen the pinned snapshot" (lambda () (run old)))
        (with-database (new path) (assert (equalp #() (run new))))
        (delete-file path)
        #+linux (assert (equalp #("A" "D") (run old)))
        (close-database old)
        (assert (handler-case (progn (run old) nil) (database-closed () t))))
      ;; A forked reader outlives the handle and its catalog slots.
      (import-database path '("tests/data"))
      (let* ((db (open-database path)) (reader (fork-reader db)))
        (close-database db)
        (unwind-protect (assert (eq t (execute-query reader query :patient "A")))
          (close-database reader)))
      ;; Sparse store edits: delete, insert, zero-event and out-of-order patients.
      (let ((root (create-store (merge-pathnames "parallel-store/" work) '("tests/data"))))
        (with-store (old root)
          (apply-batch old
                       (list (delete-resource "Observation/a1") (delete-resource "Observation/a2")
                             (delete-resource "Patient/C")
                             (insert-resource "{\"resourceType\":\"Patient\",\"id\":\"AA\"}")
                             (insert-resource "{\"resourceType\":\"Patient\",\"id\":\"0\"}")
                             (insert-resource "{\"resourceType\":\"Observation\",\"id\":\"new\",\"subject\":{\"reference\":\"Patient/AA\"},\"code\":{\"coding\":[{\"system\":\"http://loinc.org\",\"code\":\"17861-6\"}]}}")))
          (assert (equalp #("A" "D") (run old)))
          (with-store (new root)
            (assert (equalp #("AA" "D") (run new)))
            (dolist (definition '("ObservationCount" "NoCalcium" "InPeriod"))
              (let ((q (prepare-query "tests/clinical/Clinical.cql" definition)))
                (parallel-agrees definition old q)
                (parallel-agrees definition new q)
                (parallel-agrees definition new q :values t)))
            (assert (equal '(:values (("0" . 0) ("A" . 0) ("AA" . 1) ("B" . 1) ("D" . 1) ("E" . 1)))
                           (parallel-agrees "counts" new
                                            (prepare-query "tests/clinical/Clinical.cql" "ObservationCount"))))))))))

(defun test-parallel (work)
  (let* ((lines (planner-resources)) (queries (planner-queries)) (library (planner-library queries))
         (path (merge-pathnames "parallel.db" work)) (before nil))
    (import-database path (list (planner-write (merge-pathnames "parallel.ndjson" work) lines)))
    (with-database (db path)
      (setf before (parallel-resources))
      (test-parallel-results db queries library)
      (let ((query (prepare-cql library "HighRareDiagnosis")))
        (test-parallel-bounds db query)
        ;; Independent calls can share one handle.
        (let* ((expected (execute-query db query))
               (callers (loop repeat 3 collect
                 (sb-thread:make-thread
                  (lambda () (loop repeat 5 always
                    (equalp expected (execute-query-parallel db query :workers 2
                                                             :memory-budget +parallel-budget+))))))))
          (assert (every #'sb-thread:join-thread callers))))
      (assert (equal before (parallel-resources))))
    (test-parallel-failures work lines)
    (test-parallel-snapshots work))
  t)
