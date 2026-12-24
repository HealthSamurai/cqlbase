(in-package #:cqlbase)

(defun report-counts (counts)
  (format t "{\"patients\":~D,\"observations\":~D,\"codings\":~D,\"skippedOtherTypes\":~D,\"conditions\":~D}~%"
          (totals-patients counts) (totals-observations counts)
          (totals-codings counts) (totals-skipped counts) (totals-conditions counts)))

(defun json-result (value)
  (cond ((elm-array-p value) (map 'vector #'json-result value))
        ((typep value 'ratio) (coerce value 'double-float))
        ((hash-table-p value)
         (let ((result (make-hash-table :test 'equal)))
           (maphash (lambda (k v) (setf (gethash k result) (json-result v))) value)
           result))
        (t (json-scalar value))))

(defun write-result (result)
  (yason:encode (json-result result))
  (terpri))

(defun query-inputs (options)
  (let ((libraries nil) (sets nil) (mode nil))
    (loop while options for option = (pop options) do
      (cond ((equal option "--library")
             (push (or (pop options) (error "Expected a library path")) libraries))
            ((equal option "--value-set")
             (push (or (pop options) (error "Expected a ValueSet path")) sets))
            (t (push option mode))))
    (values (nreverse mode) libraries sets)))

(defun open-input (path)
  (if (uiop:directory-exists-p path) (open-store path) (open-database path)))

(defmacro with-input ((db path) &body body)
  `(let ((,db (open-input ,path)))
     (unwind-protect (progn ,@body) (close-database ,db))))

(defun insert-file (path file)
  ;; One small file is one commit. Use a live handle to maintain saved queries.
  (let ((changes nil))
    (map-lines file
      (lambda (octets start end)
        (push (insert-resource (sb-ext:octets-to-string octets :start start :end end
                                                               :external-format :utf-8))
              changes)))
    (with-live-database (live path :durable t)
      (write-result (apply-batch live (nreverse changes))))))

(defun query (command path library definition &rest args)
  (multiple-value-bind (options libraries sets) (query-inputs args)
    (let* ((query (prepare-query library definition :libraries libraries :value-sets sets))
          (point (and (= 2 (length options)) (equal "--patient" (first options))))
          (all-values (equal options '("--values")))
          (count (equal options '("--count"))))
     (unless (or point count all-values (null options))
        (error "Expected --values, --count or --patient Patient/id"))
      (cond
        ((equal command "explain")
         (with-input (db path)
           (yason:encode (if point
                             (explain-query db query :patient (patient-id (second options)))
                             (explain-query db query :count count :values all-values)))
           (terpri)))
        (point
         (with-input (db path)
           (write-result (execute-query db query :patient (patient-id (second options))))))
        ((or (uiop:directory-exists-p path)
             (eq :resources (expression-op (prepared-query-expression query)))
             (and (not all-values) (eq :and (expression-op (prepared-query-expression query)))))
         ;; A conjunction can use a sparse driver and indexed probes.
         (with-input (db path)
           (write-result (execute-query db query :count count :values all-values))))
        (t
         (with-open-file (db (native-path path) :external-format :utf-8)
           (write-result (population-value db query count all-values))))))))

(defun usage ()
  (error "Usage: cqlbase import|import-full DB FILE_OR_DIR...
       cqlbase create STORE FILE_OR_DIR...
       cqlbase insert STORE FILE.ndjson[.gz]
       cqlbase ui DB
       cqlbase inspect|verify DB
       cqlbase get DB TYPE/ID
       cqlbase translate LIBRARY.cql
       cqlbase query|explain DB LIBRARY.cql|ELM.json DEFINITION [--library FILE]... [--value-set FILE]...
                             [--count | --values | --patient Patient/id]"))

(defun run-command (command args)
  (cond
    ((and (member command '("import" "import-full") :test #'equal) (rest args))
     (report-counts (import-database (first args) (rest args) :retain (equal command "import-full"))))
    ((and (equal command "create") (rest args))
     (create-store (first args) (rest args))
     (with-store (db (first args)) (report-counts (database-counts db))))
    ((and (equal command "insert") (= 2 (length args)) (ndjson-p (second args)))
     (insert-file (first args) (second args)))
    ((and (equal command "ui") (= 1 (length args)))
     (uiop:symbol-call :cqlbase-console :start (first args)))
    ((and (equal command "translate") (= 1 (length args)))
     (write-line (with-output-to-string (out)
                   (yason:encode (compile-cql (read-source (first args))) out))))
    ((and (member command '("query" "explain") :test #'equal) (>= (length args) 3))
     (apply #'query command args))
    ((and (equal command "inspect") (= 1 (length args)))
     (if (uiop:directory-exists-p (first args))
         (with-store (db (first args)) (report-counts (database-counts db)))
         (with-open-file (db (native-path (first args)) :external-format :utf-8)
           (report-counts (nth-value 1 (read-header db))))))
    ((and (equal command "get") (= 2 (length args)))
     (with-database (db (first args))
       (write-line (or (get-resource db (second args))
                       (error "Unknown resource ~A" (second args))))))
    ((and (equal command "verify") (= 1 (length args)))
     (with-database (db (first args))
       (format t "{\"verifiedResources\":~D}~%" (verify-database db))))
    (t (usage))))

(defun main ()
  (handler-case (run-command (second sb-ext:*posix-argv*) (cddr sb-ext:*posix-argv*))
    (error (cause)
      (format *error-output* "cqlbase: ~A~%" cause)
      (sb-ext:exit :code 1))))
