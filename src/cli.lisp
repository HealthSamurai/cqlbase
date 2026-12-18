(in-package #:cqlbase)

(defun report-counts (counts)
  (format t "{\"patients\":~D,\"observations\":~D,\"codings\":~D,\"skippedOtherTypes\":~D,\"conditions\":~D}~%"
          (totals-patients counts) (totals-observations counts)
          (totals-codings counts) (totals-skipped counts) (totals-conditions counts)))

(defun json-scalar (value)
  (case value ((nil) 'yason:false) ((t) 'yason:true) (:null 'yason:null) (otherwise value)))

(defun write-result (result)
  (if (hash-table-p result)
      (progn
        (maphash (lambda (key value) (setf (gethash key result) (json-scalar value))) result)
        (yason:encode result))
      (yason:encode (json-scalar result)))
  (terpri))

(defun query (command path library definition &rest options)
  (let* ((query (prepare-query library definition))
         (point (and (= 2 (length options)) (equal "--patient" (first options))))
         (all-values (equal options '("--values")))
         (count (equal options '("--count"))))
    (unless (or point count all-values (null options))
      (error "Expected --values, --count or --patient Patient/id"))
    (cond
      ((equal command "explain")
       (with-database (db path)
         (yason:encode (if point
                           (explain-query db query :patient (patient-id (second options)))
                           (explain-query db query :count count :values all-values)))
         (terpri)))
      (point
       (with-database (db path)
         (write-result (execute-query db query :patient (patient-id (second options))))))
      ((and (not all-values) (eq :and (expression-op (prepared-query-expression query))))
       ;; A conjunction can use a sparse driver and indexed probes.
       (with-database (db path)
         (write-result (execute-query db query :count count))))
      (t
       (with-open-file (db (native-path path) :external-format :utf-8)
         (write-result (population-value db query count all-values)))))))

(defun usage ()
  (error "Usage: cqlbase import|import-full DB FILE_OR_DIR...
       cqlbase inspect|verify|export DB
       cqlbase get DB TYPE/ID
       cqlbase translate LIBRARY.cql
       cqlbase query|explain DB LIBRARY.cql|ELM.json DEFINITION [--count | --values | --patient Patient/id]"))

(defun run-command (command args)
  (cond
    ((and (member command '("import" "import-full") :test #'equal) (rest args))
     (report-counts (import-database (first args) (rest args) :retain (equal command "import-full"))))
    ((and (equal command "translate") (= 1 (length args)))
     (write-line (with-output-to-string (out)
                   (yason:encode (compile-cql (read-source (first args))) out))))
    ((and (member command '("query" "explain") :test #'equal) (>= (length args) 3))
     (apply #'query command args))
    ((and (equal command "inspect") (= 1 (length args)))
     (with-open-file (db (native-path (first args)) :external-format :utf-8)
       (report-counts (nth-value 1 (read-header db)))))
    ((and (equal command "get") (= 2 (length args)))
     (with-database (db (first args))
       (write-line (or (get-resource db (second args))
                       (error "Unknown resource ~A" (second args))))))
    ((and (equal command "export") (= 1 (length args)))
     (with-database (db (first args)) (export-resources db *standard-output*)))
    ((and (equal command "verify") (= 1 (length args)))
     (with-database (db (first args))
       (format t "{\"verifiedResources\":~D}~%" (verify-database db))))
    (t (usage))))

(defun main ()
  (handler-case (run-command (second sb-ext:*posix-argv*) (cddr sb-ext:*posix-argv*))
    (error (cause)
      (format *error-output* "cqlbase: ~A~%" cause)
      (sb-ext:exit :code 1))))
