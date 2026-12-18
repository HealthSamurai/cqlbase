(in-package #:cqlbase)

(define-condition database-closed (error) ()
  (:report (lambda (c out) (declare (ignore c)) (write-string "Database is closed" out))))

(define-condition unknown-patient (error)
  ((id :initarg :id :reader unknown-patient-id))
  (:report (lambda (c out) (format out "Unknown Patient/~A" (unknown-patient-id c)))))

(defun native-path (path)
  (etypecase path
    (pathname path)
    (string (sb-ext:parse-native-namestring path))))

(defun absolute-path (path)
  (uiop:ensure-absolute-pathname (native-path path) (uiop:getcwd)))

(defun open-database (path)
  "Pin a single snapshot. Build indexes over patient IDs and coding groups once."
  (let* ((target (absolute-path path))
         (in (open target :external-format :utf-8))
         (ready nil))
    (unwind-protect
         (multiple-value-bind (directory counts originals) (read-header in)
           (let* ((db (%make-database in counts target))
                  (end (index-patients db)))
             (when originals
               (unless (= end (third originals)) (error "Invalid resource section start"))
               (setf (database-originals db) originals))
             (index-groups db directory (or (fourth originals) end) (or (first originals) directory))
             (setf ready t)
             db))
      (unless ready (close in)))))

(defun close-database (db)
  "Wait for any active operation, then release the file and indexes."
  (sb-thread:with-mutex ((database-lock db))
    (when (database-stream db)
      (close (database-stream db))
      (setf (database-stream db) nil (database-seek-buffer db) nil)
      (clrhash (database-patients db))
      (clrhash (database-groups db))))
  t)

(defmacro with-database ((name path) &body body)
  (let ((handle (gensym "HANDLE")))
    `(let ((,handle (open-database ,path)))
       (unwind-protect (let ((,name ,handle)) ,@body)
         (close-database ,handle)))))

(defun call-with-reader (db function)
  (sb-thread:with-mutex ((database-lock db))
    (unless (database-stream db) (error 'database-closed))
    (funcall function db)))

(defun read-elm (path)
  (parse-document (uiop:read-file-string (native-path path) :external-format :utf-8)))

(defstruct (prepared-query (:constructor %prepare (plan)))
  (plan nil :read-only t))

(defun query-result-type (query)
  "The result type for one patient, independent of how a cohort is returned."
  (if (eq (getf (prepared-query-plan query) :operation) :observation-count)
      :integer :boolean))

(defun prepare-query-json (text definition)
  "Prepare a named expression from ELM JSON without reading a file."
  (%prepare (resolve-plan (parse-document text) definition)))

(defun prepare-cql (source definition)
  "Prepare CQL text and return its ELM document as a second value."
  (let ((elm (compile-cql source)))
    (values (%prepare (resolve-plan elm definition)) elm)))

(defun read-source (path)
  (with-open-file (in (native-path path) :external-format :utf-8)
    ;; Bound the allocation even for malformed input and oversized files.
    (let* ((buffer (make-string (1+ +cql-max-characters+)))
           (n (read-sequence buffer in)))
      (subseq buffer 0 n))))

(defun prepare-query (path definition)
  "Read CQL or ELM once. The result can be used after removing the file."
  (let ((type (pathname-type (native-path path))))
    (cond ((equal type "cql") (values (prepare-cql (read-source path) definition)))
          ((equal type "json") (%prepare (resolve-plan (read-elm path) definition)))
          (t (error "Expected a .cql or .json library")))))

(defun patient-hits (db plan patient count-p)
  "Search one pinned coding group and evaluate only this patient's rows."
  (let ((group (indexed-group db plan)) (matches 0))
    (when group
      (let* ((in (database-stream db)) (fd (sb-sys:fd-stream-fd in))
             (start (posting-group-start group)) (end (posting-group-end group))
             (block (or (database-seek-buffer db)
                        (setf (database-seek-buffer db)
                              (make-array +seek-block+ :element-type '(unsigned-byte 8)))))
             (filter (getf plan :where)))
        ;; The group bounds refer to the same immutable descriptor for the handle's lifetime.
        (unless (posting-group-splits group)
          (check-group in fd start end)
          (setf (posting-group-splits group) (make-splits start end)))
        (let ((pos (find-patient-row fd start end patient block (posting-group-splits group))))
          (when pos
            (unless (or filter count-p) (return-from patient-hits t))
            (map-events in pos (posting-group-rows group) filter count-p
                        (lambda (id)
                          (declare (ignore id))
                          (unless count-p (return-from patient-hits t))
                          (incf matches))
                        :patient patient :end-offset end :block block)))))
    (if count-p matches nil)))

(defun patient-value (db plan patient)
  (multiple-value-bind (total present) (gethash patient (database-patients db))
    (unless present (error 'unknown-patient :id patient))
    (labels ((value (node)
               (ecase (getf node :operation)
                 ((:exists-observation :exists-condition) (patient-hits db node patient nil))
                 (:observation-count
                  (unless total (error "Reimport for per-patient observation counts"))
                  (let ((source (getf node :source)))
                    (if source (patient-hits db source patient t) total)))
                 (:count-at-least (>= (value (getf node :count)) (getf node :minimum)))
                 (:not (not (value (getf node :operand))))
                 ;; Validate both sides even when the first is false. Missing
                 ;; Condition coverage must never become a valid negative result.
                 (:and (let ((a (value (getf node :left))) (b (value (getf node :right))))
                         (and a b))))))
      (value plan))))

(defun population-value (source query count)
  (let ((plan (prepared-query-plan query)))
    (cond ((eq :integer (query-result-type query))
           (when count (error "Count returns an integer per patient. --count requires a Boolean expression."))
           (observation-counts source nil plan))
          (count (cohort-count source plan))
          (t (cohort source plan)))))

(defun execute-query (db query &key (patient nil patient-p) count)
  "Execute a prepared expression. PATIENT is a bare ID. COUNT counts Boolean matches."
  (when (and patient-p count) (error "Choose either a patient or a cohort count"))
  (call-with-reader
   db (lambda (reader)
        (if patient-p
            (patient-value reader (prepared-query-plan query) (check-id patient))
            (population-value reader query count)))))
