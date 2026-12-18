(in-package #:cqlbase)

;; NIL is false. :NULL denotes unknown. A missing patient is always an error.
(defun scalar-result (op a b)
  (case op
    (:is-null (eq a :null))
    (:not (if (eq a :null) :null (not a)))
    (:and (cond ((or (null a) (null b)) nil)
                ((or (eq a :null) (eq b :null)) :null)
                (t t)))
    (:or (cond ((or (eq a t) (eq b t)) t)
               ((or (eq a :null) (eq b :null)) :null)
               (t nil)))
    (otherwise
     (if (or (eq a :null) (eq b :null)) :null
         (ecase op
           (:equal (eql a b))
           (:less (< a b)) (:less-equal (<= a b))
           (:greater (> a b)) (:greater-equal (>= a b)))))))

(defun point-read (db plan patient total)
  (let ((count-p (eq (getf plan :operation) :observation-count))
        (group (read-source-plan plan)))
    (when (and count-p (null total)) (error "Reimport for per-patient observation counts"))
    (if group (patient-hits db group patient count-p) total)))

(defun patient-value (db expr patient)
  (multiple-value-bind (total present) (patient-total db patient)
    (unless present (error 'unknown-patient :id patient))
    (labels ((value (node)
               (case (expression-op node)
                 (:read (point-read db (expression-data node) patient total))
                 (:literal (expression-data node))
                 ;; Evaluate both operands so missing data never becomes a negative answer.
                 (otherwise
                  (scalar-result (expression-op node) (value (expression-left node))
                                 (when (expression-right node) (value (expression-right node))))))))
      (value expr))))

(defun group-column (source plan)
  "Materialize only matching IDs. Missing IDs have zero events or false membership."
  (let ((table (make-hash-table :test 'equal))
        (group (read-source-plan plan))
        (count-p (eq :observation-count (getf plan :operation))))
    (map-postings source group
                  (if count-p
                      (lambda (id) (incf (gethash id table 0)))
                      (lambda (id) (setf (gethash id table) t)))
                  :per-event count-p)
    (lambda (id total)
      (declare (ignore total))
      (gethash id table (if count-p 0 nil)))))

(defun population-function (source expr scan)
  "Scan each distinct coding descriptor once and reuse it across references."
  (let ((columns (make-hash-table :test 'equal)))
    (labels ((prepare (node)
               (let ((op (expression-op node)) (data (expression-data node)))
                 (case op
                   (:literal (lambda (id total) (declare (ignore id total)) data))
                   (:read
                    (ecase (plan-access scan data)
                      (:driver (lambda (id total) (declare (ignore id total)) t))
                      (:patient-table (lambda (id total) (declare (ignore id)) total))
                      (:patient-seek (lambda (id total) (point-read source data id total)))
                      (:code-group-scan
                       (or (gethash data columns)
                           (setf (gethash data columns) (group-column source data))))))
                   (otherwise
                    (let ((left (prepare (expression-left node)))
                          (right (when (expression-right node) (prepare (expression-right node)))))
                      (lambda (id total)
                        (scalar-result op (funcall left id total)
                                       (and right (funcall right id total))))))))))
      (prepare expr))))

(defun population-value (source query count &optional all-values)
  (let* ((expr (prepared-query-expression query))
         (boolean (eq :boolean (expression-type expr)))
         (in (population-stream source))
         (counts (if (database-p source) (database-counts source) (nth-value 1 (read-header in)))))
    (when (and count (not boolean)) (error "--count requires a Boolean expression."))
    (check-reads counts expr)
    (let ((plan (and boolean (not all-values) (selection-plan expr))))
      (when plan
        (return-from population-value
          (if count (cohort-count source plan) (cohort source plan)))))
    (let* ((scan (and boolean (not all-values) (database-p source) (choose-scan source expr)))
           (driver (and scan (scan-plan-driver scan)))
           (fn (population-function source expr scan))
           (table (when (or all-values (not boolean)) (make-hash-table :test 'equal)))
           (ids nil) (n 0))
      (flet ((emit (id total)
               (let ((value (funcall fn id total)))
                 (cond (table (setf (gethash id table) value))
                       ((eq value t) (if count (incf n) (push id ids)))))))
        (if driver
            (map-postings source driver
                          (lambda (id) (emit id (patient-total source id))))
            (map-current-patients source counts #'emit)))
      (cond (table table) (count n) (t (coerce (nreverse ids) 'vector))))))

(defun execute-query (db query &key (patient nil patient-p) count ((:values all-values) nil))
  "PATIENT is a bare ID. COUNT counts true results. VALUES retains every patient's result."
  (when (or (and patient-p (or count all-values)) (and count all-values))
    (error "Choose one result mode: patient, count or values"))
  (call-with-reader
   db (lambda (reader)
        (let ((expr (prepared-query-expression query)))
          (cond ((eq :resources (expression-op expr))
                 (collection-result reader expr (and patient-p (check-id patient)) count all-values))
                (patient-p (patient-value reader expr (check-id patient)))
                (t (population-value reader query count all-values)))))))
