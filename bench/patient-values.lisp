;; Untimed parity check for the first engine. Read one bare patient ID per line.
(load "src/load.lisp")
(in-package #:cqlbase)

(destructuring-bind (db-path elm-path) (cdr sb-ext:*posix-argv*)
  (let ((plan (resolve-plan (read-elm elm-path) "InInitialPopulation")))
    (with-open-file (db db-path :external-format :utf-8)
      (loop for patient = (read-line *standard-input* nil) while patient
            do (write-line (if (evaluate-patient db plan patient) "true" "false"))))))
