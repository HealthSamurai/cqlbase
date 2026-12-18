(in-package #:cqlbase)

;; The optimizer can narrow a positive conjunction to an obligatory coding.
;; A negation, disjunction or value map can also need patients with no postings.
(defstruct scan-plan driver probes)

(defun read-source-plan (plan)
  (if (eq (getf plan :operation) :observation-count) (getf plan :source) plan))

(defun check-reads (counts expr)
  (case (expression-op expr)
    ((:literal :resources) nil)
    (:read
     (let* ((plan (expression-data expr)) (group (read-source-plan plan)))
       (when (and (eq (expression-type expr) :integer) (= (totals-version counts) 1))
         (error "Reimport for per-patient observation counts"))
       (when group (check-coverage counts group))))
    (otherwise
     (check-reads counts (expression-left expr))
     (when (expression-right expr) (check-reads counts (expression-right expr))))))

(defun selection-plan (expr)
  "An indexed Boolean selection may omit patients without matching events."
  (case (expression-op expr)
    (:read (expression-data expr))
    (:greater-equal
     (let ((left (expression-left expr)) (right (expression-right expr)))
       (when (and (eq :read (expression-op left))
                  (getf (expression-data left) :source)
                  (eq :literal (expression-op right))
                  (typep (expression-data right) '(integer 1 *)))
         (expression-plan expr))))))

(defun query-reads (expr &key required)
  "Return distinct reads in source order. REQUIRED keeps only mandatory existence tests."
  (let ((reads nil))
    (labels ((visit (node)
               (case (expression-op node)
                 (:read
                  (when (or (not required) (eq (expression-type node) :boolean))
                    (pushnew (expression-data node) reads :test #'equal)))
                 (:literal nil)
                 (otherwise
                  (when (or (not required) (eq :and (expression-op node)))
                    (visit (expression-left node))
                    (when (expression-right node) (visit (expression-right node))))))))
      (visit expr)
      (nreverse reads))))

(defun posting-cardinality (db group)
  (let ((entry (indexed-group db group)) (edit (group-edit-for db group)))
    (+ (if entry (posting-group-rows entry) 0) (if edit (group-edit-adjustment edit) 0))))

(defun choose-scan (db expr)
  "Choose the smallest mandatory group when it bounds work below a patient scan."
  (let ((selection (selection-plan expr)))
    (when selection
      (return-from choose-scan
        (make-scan-plan :driver (if (eq (getf selection :operation) :count-at-least)
                                    (getf selection :count) selection)))))
  (let ((limit (totals-patients (database-counts db))) (driver nil) (probes nil))
    (dolist (read (query-reads expr :required t))
      (let ((rows (posting-cardinality db read)))
        (when (< rows limit)
          (setf limit rows driver read))))
    (when driver
      (dolist (read (query-reads expr))
        (let ((group (read-source-plan read)))
          ;; Heuristic: charge a binary probe as 64 sequential rows. A filtered
          ;; group still needs a scan to surface errors outside the candidate set.
          (when (and group (not (equal driver read)) (null (getf group :where))
                     (< (* 64 limit) (posting-cardinality db group)))
            (push read probes)))))
    (make-scan-plan :driver driver :probes probes)))

(defun plan-access (scan read)
  (cond ((null (read-source-plan read)) :patient-table)
        ((and scan (equal (scan-plan-driver scan) read)) :driver)
        ((and scan (member read (scan-plan-probes scan) :test #'equal)) :patient-seek)
        (t :code-group-scan)))

(defun describe-filter (filter)
  ;; During bounds are the inclusive universal-time millisecond values tested
  ;; by the reader. Each filter tree belongs to exactly one event.
  (ecase (first filter)
    (:and (cql-object "op" "and" "operands"
                      (vector (describe-filter (second filter)) (describe-filter (third filter)))))
    (:during (cql-object "op" "during" "field" "effectiveDateTime"
                         "startMsSince1900" (second filter) "endMsSince1900" (third filter)))
    (:equal (cql-object "op" "=" "field" (concatenate 'string "valueQuantity." (second filter))
                        "value" (third filter)))
    (:at-least (cql-object "op" ">=" "field" "valueQuantity.value"
                           "value" (coerce (second filter) 'double-float)))))

(defun describe-read (db read scan patient)
  (let* ((group (read-source-plan read))
         (access (cond ((null group) :patient-table)
                       (patient :patient-seek)
                       (t (plan-access scan read))))
         (info (cql-object "access" (string-downcase access)
                           "operation" (string-downcase (getf read :operation)))))
    (when group
      (setf (gethash "system" info) (getf group :system)
            (gethash "code" info) (getf group :code)
            (gethash "postings" info) (posting-cardinality db group))
      (when (getf group :where)
        (setf (gethash "eventFilter" info) (describe-filter (getf group :where)))))
    info))

(defun json-scalar (value)
  (case value ((nil) 'yason:false) ((t) 'yason:true) (:null 'yason:null) (otherwise value)))

(defun describe-expression (expr reads)
  "Keep scalar operators and links to the read list, including repeated uses."
  (let ((op (expression-op expr)))
    (case op
      (:read (cql-object "read" (position (expression-data expr) reads :test #'equal)))
      (:literal (cql-object "literal" (json-scalar (expression-data expr))))
      (otherwise
       (let ((left (describe-expression (expression-left expr) reads))
             (right (expression-right expr)))
         (cql-object "op" (string-downcase op) "operands"
                     (if right (vector left (describe-expression right reads)) (vector left))))))))

(defun explain-query (db query &key (patient nil patient-p) count ((:values all-values) nil))
  "Explain access paths for this handle without reading any event payload."
  (when (or (and patient-p (or count all-values)) (and count all-values))
    (error "Choose one result mode: patient, count or values"))
  (call-with-reader
   db (lambda (reader)
        (when (and patient-p (not (nth-value 1 (patient-total reader (check-id patient)))))
          (error 'unknown-patient :id patient))
        (when (and count (not (eq (query-result-type query) :boolean)))
          (error "--count requires a Boolean expression."))
        (let* ((expr (prepared-query-expression query))
               (mode (cond (patient-p "patient") (count "count")
                           ((or all-values (not (eq :boolean (expression-type expr)))) "values")
                           (t "cohort"))))
          (check-reads (database-counts reader) expr)
          (when (eq :resources (expression-op expr))
            (require-originals reader)
            (return-from explain-query
              (cql-object "version" 1 "mode" mode "strategy" "resource-scan"
                          "resultType" (string-downcase (query-result-type query))
                          "patients" (totals-patients (database-counts reader))
                          "expression" (describe-definition expr) "reads" #())))
          (let* ((reads (query-reads expr))
                 (scan (unless (or patient-p (equal mode "values")) (choose-scan reader expr)))
                 (driver (and scan (scan-plan-driver scan)))
                 (strategy (cond (patient-p (if (some #'read-source-plan reads)
                                               "patient-seek" "patient-lookup"))
                                 ((null driver) "population-scan")
                                 ((zerop (posting-cardinality reader (read-source-plan driver))) "empty-group")
                                 (t "code-group-scan"))))
            (let ((info (cql-object "version" 1 "mode" mode "strategy" strategy
                                    "resultType" (string-downcase (query-result-type query))
                                    "patients" (totals-patients (database-counts reader))
                                    "expression" (describe-expression expr reads)
                                    "reads" (map 'vector
                                                 (lambda (read) (describe-read reader read scan patient-p))
                                                 reads))))
              (when (and driver (getf driver :source))
                (setf (gethash "minimumEvents" info) (expression-data (expression-right expr))))
              info))))))
