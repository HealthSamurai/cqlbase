;; Run from the engine checkout. The ELM files are produced by compare.py.
(load "src/load.lisp")
(in-package #:cqlbase)

(destructuring-bind (build database directory &rest names) (cdr sb-ext:*posix-argv*)
  (with-open-file (db database :external-format :utf-8)
    (dolist (name (or names '("original" "rare" "frequent" "absent")))
      (let* ((elm (read-elm (format nil "~A/~A.json" directory name)))
             (plan (resolve-plan elm "InInitialPopulation"))
             (expected (cohort db plan))
             (iterations 30))
        (sb-ext:gc :full t)
        (let ((cpu (get-internal-run-time))
              (gc sb-ext:*gc-run-time*)
              (bytes (sb-ext:get-bytes-consed))
              (actual nil))
          (loop repeat iterations do (setf actual (cohort db plan)))
          (let ((cpu-time (- (get-internal-run-time) cpu))
                (gc-time (- sb-ext:*gc-run-time* gc))
                (allocated (- (sb-ext:get-bytes-consed) bytes)))
            (assert (equalp actual expected))
            (format t "~A,~A,~D,~D,~D,~D,~D,~D~%"
                    build name iterations (length actual) cpu-time gc-time
                    internal-time-units-per-second allocated)))))))
