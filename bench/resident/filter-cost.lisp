;; Run with an open snapshot and the independent source answers from mixed.py.
(load "src/load.lisp")
(in-package #:cqlbase)

(defun elapsed-ns ()
  (multiple-value-bind (sec ns) (sb-unix::clock-gettime 1) (+ (* sec 1000000000) ns)))

(destructuring-bind (label path cases) (cdr sb-ext:*posix-argv*)
  (let* ((dir (uiop:ensure-directory-pathname cases))
         (answers (with-open-file (in (merge-pathnames "answers.tsv" dir))
                    (loop for row = (read-line in nil) while row
                          collect (uiop:split-string row :separator '(#\Tab))))))
    (assert (= 5000 (length answers)))
    (format t "build,query,mode,round,matches,wall_ns,allocated_bytes~%")
    (with-database (db path)
      (loop for name in '("calcium_date" "calcium_high" "weight_date" "weight_high")
            for column from 4
            for query = (prepare-query (merge-pathnames (concatenate 'string name ".cql") dir)
                                       "InInitialPopulation")
            for ids = (coerce (loop for (patient flags) in answers
                                    when (char= #\1 (char flags column)) collect patient) 'vector)
            do (dolist (count '(nil t))
                 (sb-ext:gc :full t)
                 (dotimes (round 8)
                   (let* ((bytes (sb-ext:get-bytes-consed)) (start (elapsed-ns))
                          (actual (execute-query db query :count count))
                          (ns (- (elapsed-ns) start))
                          (allocated (- (sb-ext:get-bytes-consed) bytes)))
                     (assert (if count (= actual (length ids))
                                 (and (= (length actual) (length ids)) (every #'string= actual ids))))
                     (format t "~A,~A,~A,~D,~D,~D,~D~%" label name (if count "count" "list")
                             round (length ids) ns allocated))))))))
