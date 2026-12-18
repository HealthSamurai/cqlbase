;; Build a small executable using the same evaluator as the CLI.
(load "src/load.lisp")
(in-package #:cqlbase)

(defun monotonic-ns ()
  ;; Linux CLOCK_MONOTONIC. SBCL's ordinary clock may round short runs to zero.
  (multiple-value-bind (seconds ns) (sb-unix::clock-gettime 1)
    (+ (* seconds 1000000000) ns)))

(defun resident-queries ()
  (destructuring-bind (database rounds &rest files) (cdr sb-ext:*posix-argv*)
    (let ((plans (loop for file in files
                       collect (resolve-plan (read-elm file) "InInitialPopulation"))))
      (with-open-file (db database :external-format :utf-8)
        (loop repeat (parse-integer rounds) do
          (dolist (plan plans)
            (let* ((start (monotonic-ns))
                   (ids (cohort db plan))
                   (elapsed (- (monotonic-ns) start)))
              (format t "[~D," elapsed)
              (yason:encode ids)
              (write-line "]"))))))))

(sb-ext:save-lisp-and-die (second sb-ext:*posix-argv*) :executable t
                           :toplevel #'resident-queries :save-runtime-options t)
