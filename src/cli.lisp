(in-package #:cqlbase)

(defun report-counts (counts)
  (format t "{\"patients\":~D,\"observations\":~D,\"codings\":~D,\"skippedOtherTypes\":~D,\"conditions\":~D}~%"
          (totals-patients counts) (totals-observations counts)
          (totals-codings counts) (totals-skipped counts) (totals-conditions counts)))

(defun query (path library definition &rest options)
  (let* ((query (prepare-query library definition))
         (point (and (= 2 (length options)) (equal "--patient" (first options))))
         (count (equal options '("--count"))))
    (unless (or point count (null options))
      (error "Expected --count or --patient Patient/id"))
    (let ((result
            (if point
                (with-database (db path)
                  (execute-query db query :patient (patient-id (second options))))
                ;; Stream a one-shot cohort without indexing every patient first.
                (with-open-file (db (native-path path) :external-format :utf-8)
                  (population-value db query count)))))
      (cond ((and point (eq :boolean (query-result-type query)))
             (write-line (if result "true" "false")))
            (t (yason:encode result) (terpri))))))

(defun main ()
  (handler-case
      (destructuring-bind (command &rest arguments) (cdr sb-ext:*posix-argv*)
        (cond ((equal command "import")
               (report-counts (create-snapshot (first arguments) (rest arguments))))
              ((equal command "translate")
               (destructuring-bind (path) arguments
                 (write-line (with-output-to-string (out)
                               (yason:encode (compile-cql (read-source path)) out)))))
              ((equal command "query") (apply #'query arguments))
              ((equal command "inspect")
               (with-open-file (db (sb-ext:parse-native-namestring (first arguments)))
                 (report-counts (nth-value 1 (read-header db)))))
              (t (error "Unknown engine command ~A" command))))
    (error (cause)
      (format *error-output* "cqlbase: ~A~%" cause)
      (sb-ext:exit :code 1))))
