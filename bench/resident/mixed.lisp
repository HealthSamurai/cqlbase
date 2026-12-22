;; Build a separate executable per backend. Only the optional control needs CFFI.
(load "src/load.lisp")
(in-package #:cqlbase)
(when (third sb-ext:*posix-argv*) (load "research/rocks/store.lisp"))

(defun clock-ns ()
  (multiple-value-bind (sec ns) (sb-unix::clock-gettime 1) (+ (* sec 1000000000) ns)))

(defun live-bytes ()
  (sb-ext:gc :full t)
  (sb-kernel:dynamic-usage))

(defun trials (label cases run)
  (let* ((names '("original" "rare" "frequent" "absent"
                  "calcium_date" "calcium_high" "weight_date" "weight_high"))
         (data (with-open-file (f (merge-pathnames "answers.tsv" cases))
                 (coerce (loop for line = (read-line f nil) while line
                               for (id bits count) = (uiop:split-string line :separator '(#\Tab))
                               collect (list id bits (parse-integer count))) 'vector)))
         (n (length data))
         (answers (make-array n))
         (queries (loop for name in names collect
                    (prepare-query (merge-pathnames (concatenate 'string name ".cql") cases)
                                   "InInitialPopulation"))))
    (assert (and (= n 5000) (= 1 (gcd n 397))))
    (unless (equal label "rocks")
      (setf names (append names '("calcium_count"))
            queries (append queries (list (prepare-query "tests/clinical/Counts.cql" "CalciumCount")))))
    (format t "backend,case,round,patients,positives,wall_ns,allocated_bytes~%")
    (let ((before (live-bytes)) (start (clock-ns)))
      (funcall run
        (lambda (lookup)
          (format *error-output* "open_ns=~D~%" (- (clock-ns) start))
          (format *error-output* "open_lisp_bytes=~D~%" (- (live-bytes) before))
          (dotimes (round 8)
            (loop for name in names for query in queries for column from 0 do
              (let ((bytes (sb-ext:get-bytes-consed)) (time (clock-ns)))
                (dotimes (i n)
                  (let ((j (mod (+ (* 397 i) (* 611 round)) n)))
                    (setf (aref answers j) (funcall lookup query (first (aref data j))))))
                (let ((elapsed (- (clock-ns) time))
                      (allocated (- (sb-ext:get-bytes-consed) bytes))
                      (positive 0))
                  (dotimes (i n)
                    (let* ((row (aref data i))
                           (wanted (if (= column 8) (third row)
                                      (char= #\1 (char (second row) column)))))
                      (unless (eql wanted (aref answers i))
                        (error "Mismatch in ~A on row ~D" name i))
                      (when (if (integerp wanted) (plusp wanted) wanted) (incf positive))))
                  (format t "~A,~A,~D,~D,~D,~D,~D~%" label name round n positive elapsed allocated)))))
          (format *error-output* "after_lisp_bytes=~D~%" (- (live-bytes) before)))))))

(defun file-main ()
  (destructuring-bind (label database cases) (cdr sb-ext:*posix-argv*)
    (trials label (uiop:ensure-directory-pathname cases)
            (lambda (run)
              (with-database (db database)
                (funcall run (lambda (query id) (execute-query db query :patient id))))))))

(defun rocks-main ()
  (destructuring-bind (label database cases) (cdr sb-ext:*posix-argv*)
    (trials label (uiop:ensure-directory-pathname cases)
            (lambda (run)
              (with-rocks database nil
                (lambda (db reader writer)
                  (declare (ignore writer))
                  (funcall run (lambda (query id)
                                 (rock-patient db reader (prepared-query-plan query) id)))))))))

(sb-ext:save-lisp-and-die (second sb-ext:*posix-argv*) :executable t
                           :toplevel (if (third sb-ext:*posix-argv*) #'rocks-main #'file-main)
                           :save-runtime-options t)
