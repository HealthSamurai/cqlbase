;; Run from the repository root with a synthetic v2 or v3 database.
(load "src/load.lisp")
(in-package #:cqlbase)

(defun point-control (db query)
  "Check cohort shape and construct a reference keyed by patient ID."
  (let ((values (execute-query db query)))
    (ecase (query-result-type query)
      (:integer
       (assert (= (hash-table-count values) (hash-table-count (database-patients db))))
       (maphash (lambda (id ignored)
                  (declare (ignore ignored))
                  (assert (typep (gethash id values) 'unsigned-byte)))
                (database-patients db))
       values)
      (:boolean
       (assert (= (length values) (execute-query db query :count t)))
       (let ((set (make-hash-table :test 'equal)))
         (loop for id across values do
           (assert (nth-value 1 (gethash id (database-patients db))))
           (assert (not (gethash id set)))
           (setf (gethash id set) t))
         set)))))

(with-database (db (second sb-ext:*posix-argv*))
  (let* ((ids (coerce (sort (loop for id being the hash-keys of (database-patients db) collect id)
                            #'string<) 'vector))
         (n (length ids))
         (stride (loop for i from 397 when (= (gcd n i) 1) return i))
         (libraries '(("examples/Cohort.cql" "InInitialPopulation")
                      ("tests/clinical/Clinical.cql" "ObservationCount" "NoCalcium"
                       "NoAbsent" "Frequent" "InPeriod" "HighResult")
                      ("tests/clinical/Counts.cql" "CalciumCount" "RepeatCalcium"
                       "TestsInPeriod" "HighInPeriod" "RepeatHigh" "IncludesZero")))
         (total 0))
    (dolist (library libraries)
      (dolist (definition (rest library))
        (let* ((query (prepare-query (first library) definition))
               (expected (point-control db query))
               (results (make-array n))
               (start (get-internal-run-time)))
          ;; Touch every patient once in a reproducible permutation, with warm file cache.
          (dotimes (i n)
            (let ((j (mod (* stride i) n)))
              (setf (aref results j) (execute-query db query :patient (aref ids j)))))
          (let ((elapsed (- (get-internal-run-time) start)))
            (dotimes (i n)
              (let ((id (aref ids i)))
                (assert (eql (gethash id expected) (aref results i)) ()
                        "Mismatch for ~A, patient ~A" definition id)))
            (incf total n)
            (format t "~A ~D patients, ~,2F CPU us/read~%" definition n
                    (/ (* elapsed 1000000) n internal-time-units-per-second))))))
    (format t "~D point results matched the corresponding population results~%" total)))
