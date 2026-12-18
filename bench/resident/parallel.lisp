;; Compare EXECUTE-QUERY with EXECUTE-QUERY-PARALLEL on growing synthetic
;; populations. Run from the repository root. See parallel.md for arguments.
(load "src/load.lisp")
(unless (fboundp (find-symbol "EXECUTE-QUERY-PARALLEL" "CQLBASE")) (load "src/parallel.lisp"))
(in-package #:cqlbase)

(defparameter *cases*
  '(("examples/Cohort.cql" "InInitialPopulation")
    ("examples/Cohort.cql" "InInitialPopulation" :count t)
    ("tests/clinical/Clinical.cql" "ObservationCount")
    ("tests/clinical/Clinical.cql" "NoCalcium")
    ("tests/clinical/Clinical.cql" "HighResult")
    ("tests/clinical/Counts.cql" "HighInPeriod")
    ("tests/clinical/Counts.cql" "RepeatHigh" :values t)))

(defun bench-ns ()
  (multiple-value-bind (sec ns) (sb-unix::clock-gettime 1) (+ (* sec 1000000000) ns)))

(defun bench-cpu-ns ()
  ;; Process CPU time covers every thread, including collection.
  (multiple-value-bind (sec ns) (sb-unix::clock-gettime 2) (+ (* sec 1000000000) ns)))

(defun write-population (path patients)
  "Zero to seven Observations per patient. The same size always yields the same bytes."
  (with-open-file (out path :direction :output :if-exists :supersede)
    (dotimes (i patients)
      (format out "{\"resourceType\":\"Patient\",\"id\":\"p~7,'0D\"}~%" i)
      (dotimes (j (mod (* i 5) 8))
        (format out "{\"resourceType\":\"Observation\",\"id\":\"o~D-~D\",\"subject\":{\"reference\":\"Patient/p~7,'0D\"},\"code\":{\"coding\":[{\"system\":\"http://loinc.org\",\"code\":\"~A\"}]},\"effectiveDateTime\":\"~D-~2,'0D-15T10:00:00Z\",\"valueQuantity\":{\"value\":~D.~D,\"unit\":\"mg/dL\",\"system\":\"http://unitsofmeasure.org\",\"code\":\"mg/dL\"}}~%"
                i j i (aref #("17861-6" "29463-7" "718-7") (mod (+ i j) 3))
                (+ 2025 (mod (+ i j) 2)) (1+ (mod (+ i (* 3 j)) 12))
                (+ 7 (mod (* 7 (+ i j)) 6)) (mod (* 3 i) 10))))))

(defun bench-rows (value)
  (etypecase value (integer value) (vector (length value)) (hash-table (hash-table-count value))))

(defun same-result-p (a b)
  (if (hash-table-p a)
      (and (hash-table-p b) (= (hash-table-count a) (hash-table-count b))
           (loop for id being the hash-keys of a using (hash-value value)
                 always (multiple-value-bind (other present) (gethash id b)
                          (and present (equalp value other)))))
      (equalp a b)))

(defun median (values)
  (let* ((sorted (sort (copy-list values) #'<)) (n (length sorted)))
    (/ (+ (nth (floor (1- n) 2) sorted) (nth (floor n 2) sorted)) 2)))

(defun bench-numbers (text)
  (mapcar #'parse-integer (uiop:split-string text :separator ",")))

(destructuring-bind (work sizes workers rounds budget &optional library &rest definitions)
    (rest sb-ext:*posix-argv*)
  (let* ((work (uiop:ensure-directory-pathname work))
         (sizes (sort (bench-numbers sizes) #'<)) (workers (bench-numbers workers))
         (rounds (parse-integer rounds)) (budget (* 1048576 (parse-integer budget)))
         (cases (if library (loop for name in definitions collect (list library name)) *cases*))
         (arms (cons 0 workers))        ; zero denotes the existing evaluator
         (samples (make-hash-table :test 'equal)))
    (assert (and (plusp rounds) cases))
    (format t "patients,query,mode,workers,round,rows,wall_ns,cpu_ns,allocated_bytes~%")
    (dolist (size sizes)
      (let ((input (merge-pathnames (format nil "population-~D.ndjson" size) work))
            (path (merge-pathnames (format nil "population-~D.db" size) work)))
        (unless (probe-file path)
          (write-population input size)
          (import-database path (list input))
          (delete-file input))
        (with-database (db path)
          (loop for (file name . options) in cases
                for query = (prepare-query file name)
                for mode = (if options (string-downcase (first options)) "default") do
            (let ((expected (apply #'execute-query db query options)))
              (flet ((run (arm)
                       (if (zerop arm)
                           (apply #'execute-query db query options)
                           (apply #'execute-query-parallel db query :workers arm
                                  :memory-budget budget options))))
                ;; Check and warm every arm before any timing.
                (dolist (arm arms)
                  (assert (same-result-p expected (run arm)) () "~A differs with ~D workers" name arm))
                (dotimes (round rounds)
                  ;; Rotate the order so that no arm always runs first.
                  (dotimes (k (length arms))
                    (let ((arm (nth (mod (+ round k) (length arms)) arms)))
                      (sb-ext:gc :full t)
                      (let* ((bytes (sb-ext:get-bytes-consed)) (cpu (bench-cpu-ns)) (start (bench-ns))
                             (result (run arm))
                             (wall (- (bench-ns) start)) (used (- (bench-cpu-ns) cpu))
                             (allocated (- (sb-ext:get-bytes-consed) bytes)))
                        (assert (same-result-p expected result))
                        (push wall (gethash (list name mode size arm) samples))
                        (format t "~D,~A,~A,~D,~D,~D,~D,~D,~D~%" size name mode arm round
                                (bench-rows result) wall used allocated)
                        (finish-output)))))))))))
    ;; Report a crossover only when the arm also stays ahead at every larger size.
    (format *error-output* "~&query,mode,workers,crossover_patients,speedup_at_largest~%")
    (loop for (nil name . options) in cases
          for mode = (if options (string-downcase (first options)) "default") do
      (dolist (arm workers)
        (flet ((speedup (size)
                 (/ (median (gethash (list name mode size 0) samples))
                    (median (gethash (list name mode size arm) samples)))))
          (let ((crossover nil))
            (dolist (size (reverse sizes))
              (if (> (speedup size) 1) (setf crossover size) (return)))
            (format *error-output* "~A,~A,~D,~A,~,2F~%" name mode arm (or crossover "none")
                    (float (speedup (car (last sizes)))))))))))
