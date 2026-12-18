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

(defun read-source-plan (plan)
  (if (eq (getf plan :operation) :observation-count) (getf plan :source) plan))

(defun point-read (db plan patient total)
  (let ((count-p (eq (getf plan :operation) :observation-count))
        (group (read-source-plan plan)))
    (when (and count-p (null total)) (error "Reimport for per-patient observation counts"))
    (if group (patient-hits db group patient count-p) total)))

(defun patient-value (db expr patient)
  (multiple-value-bind (total present) (gethash patient (database-patients db))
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

(defun population-function (source expr)
  "Scan each distinct coding descriptor once and reuse it across references."
  (let ((columns (make-hash-table :test 'equal)))
    (labels ((prepare (node)
               (let ((op (expression-op node)) (data (expression-data node)))
                 (case op
                   (:literal (lambda (id total) (declare (ignore id total)) data))
                   (:read
                    (if (read-source-plan data)
                        (or (gethash data columns)
                            (setf (gethash data columns) (group-column source data)))
                        (lambda (id total) (declare (ignore id)) total)))
                   (otherwise
                    (let ((left (prepare (expression-left node)))
                          (right (when (expression-right node) (prepare (expression-right node)))))
                      (lambda (id total)
                        (scalar-result op (funcall left id total)
                                       (and right (funcall right id total))))))))))
      (prepare expr))))

(defun check-reads (counts expr)
  (case (expression-op expr)
    (:literal nil)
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
    (let ((fn (population-function source expr))
          (table (when (or all-values (not boolean)) (make-hash-table :test 'equal)))
          (ids nil) (n 0))
      (read-header in)
      (patient-rows in counts
                    (lambda (id total)
                      (let ((value (funcall fn id total)))
                        (cond (table (setf (gethash id table) value))
                              ((eq value t) (if count (incf n) (push id ids)))))))
      (cond (table table) (count n) (t (coerce (nreverse ids) 'vector))))))

(defun execute-query (db query &key (patient nil patient-p) count ((:values all-values) nil))
  "PATIENT is a bare ID. COUNT counts true results. VALUES retains every patient's result."
  (when (or (and patient-p (or count all-values)) (and count all-values))
    (error "Choose one result mode: patient, count or values"))
  (call-with-reader
   db (lambda (reader)
        (if patient-p
            (patient-value reader (prepared-query-expression query) (check-id patient))
            (population-value reader query count all-values)))))
