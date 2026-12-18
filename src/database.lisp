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
      ;; A live successor can share the immutable base catalog.
      (setf (database-patients db) nil (database-groups db) nil (database-overlay db) nil)))
  t)

(defmacro with-database ((name path) &body body)
  (let ((handle (gensym "HANDLE")))
    `(let ((,handle (open-database ,path)))
       (unwind-protect (let ((,name ,handle)) ,@body)
         (close-database ,handle)))))

(declaim (inline call-with-reader))
(defun call-with-reader (db function)
  (sb-thread:with-mutex ((database-lock db))
    (unless (database-stream db) (error 'database-closed))
    (funcall function db)))

(defun read-elm (path)
  (parse-document (uiop:read-file-string (native-path path) :external-format :utf-8)))

(defstruct (prepared-query (:constructor %prepare (expression)))
  (expression nil :read-only t))

(defun prepared-query-plan (query)
  (expression-plan (prepared-query-expression query)))

(defun query-result-type (query)
  "The result type for one patient, independent of how a cohort is returned."
  (expression-type (prepared-query-expression query)))

(defun prepare-query-json (text definition)
  "Prepare a named expression from ELM JSON without reading a file."
  (%prepare (lower-elm (parse-document text) definition)))

(defun prepare-cql (source definition)
  "Prepare CQL text and return its ELM document as a second value."
  (let ((elm (compile-cql source)))
    (values (%prepare (lower-elm elm definition)) elm)))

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
          ((equal type "json") (%prepare (lower-elm (read-elm path) definition)))
          (t (error "Expected a .cql or .json library")))))

(defun patient-hits (db plan patient count-p)
  "Search one pinned coding group and evaluate only this patient's rows."
  (when (group-edit-for db plan)
    (let ((n (map-edited-matches db plan nil count-p nil patient)))
      (return-from patient-hits (if count-p n (plusp n)))))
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
        (multiple-value-bind (pos from size)
            (find-patient-row fd start end patient block (posting-group-splits group))
          (when pos
            (unless (or filter count-p) (return-from patient-hits t))
            (map-events in from (posting-group-rows group) filter count-p
                        (lambda (id)
                          (declare (ignore id))
                          (unless count-p (return-from patient-hits t))
                          (incf matches))
                        :patient patient :end-offset end :block block :pos (- pos from) :end size)))))
    (if count-p matches nil)))
