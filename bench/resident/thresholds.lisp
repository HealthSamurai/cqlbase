;; Measure prepared count-only execution. Pass a build label and a v2 snapshot.
(load "src/load.lisp")
(in-package #:cqlbase)

(defun wall-ns ()
  (multiple-value-bind (sec ns) (sb-unix::clock-gettime 1) (+ (* sec 1000000000) ns)))

(defun check-and-time-count (db build name query)
  (let* ((ids (execute-query db query))
         (matches (length ids)))
    (assert (= matches (execute-query db query :count t)))
    (sb-ext:gc :full t)
    (dotimes (round 7)
      (let* ((bytes (sb-ext:get-bytes-consed)) (start (wall-ns))
             (n (execute-query db query :count t)) (elapsed (- (wall-ns) start))
             (allocated (- (sb-ext:get-bytes-consed) bytes)))
        (assert (= n matches))
        (format t "~A,~A,~D,~D,~D,~D~%" build name round n elapsed allocated)))))

(destructuring-bind (build path) (cdr sb-ext:*posix-argv*)
  (with-database (db path)
    (format t "build,query,round,matches,wall_ns,allocated_bytes~%")
    (dolist (item '(("tests/clinical/Clinical.cql" "Frequent")
                    ("tests/clinical/Counts.cql" "RepeatCalcium")))
      (check-and-time-count db build (second item) (apply #'prepare-query item)))
    (let ((text (read-source "tests/clinical/Counts.cql")))
      (loop for i = (search "@2026-" text) while i do (setf (char text (+ i 4)) #\5))
      (check-and-time-count db build "RepeatHigh2025"
                            (prepare-cql text "RepeatHigh")))))
