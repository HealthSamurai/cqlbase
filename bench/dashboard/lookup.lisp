;; One measured point per prepared test on a single open snapshot.
;; A fresh ASDF cache can emit compiler notes. Keep stdout valid JSON Lines.
(let ((*standard-output* *error-output*))
  (load "src/load.lisp"))
(in-package #:cqlbase)

(defun point-clock ()
  (multiple-value-bind (sec ns) (sb-unix::clock-gettime 1) (+ (* sec 1000000000) ns)))

(destructuring-bind (db-file rounds &rest files) (cdr sb-ext:*posix-argv*)
  (let ((patient (read-line))
        (queries (loop for f in files collect (prepare-query f "InInitialPopulation"))))
    (with-database (db db-file)
      (loop repeat (parse-integer rounds) do
        (dolist (query queries)
          (let* ((start (point-clock))
                 (answer (execute-query db query :patient patient))
                 (elapsed (- (point-clock) start)))
            (assert (typep answer 'boolean))
            (format t "[~D,~A]~%" elapsed (if answer "true" "false"))))))))
