(in-package #:cqlbase)

;; A live database owns its current pinned reader and a set of patient-local
;; scalar expressions. Ordinary open-database handles never switch generation.
(defstruct (live-database (:constructor %live (reader)))
  reader (views nil) (catalog-revision 0) (lock (sb-thread:make-mutex :name "CQLbase live database")))

(defstruct (materialization (:constructor %view (name query rows matches)))
  name query rows matches source definition libraries value-sets)

(defgeneric restore-views (live))
(defgeneric record-view-changes (live root frame slot deltas))

(defun open-live-database (path &key durable)
  (let ((reader (if durable (open-store path) (open-database path))))
    (handler-case
        (progn (require-originals reader)
               (check-current-snapshot reader)
               (let ((live (%live reader)))
                 (when durable (restore-views live))
                 live))
      (error (cause) (close-database reader) (error cause)))))

(defun close-live-database (live)
  (sb-thread:with-mutex ((live-database-lock live))
    (when (live-database-reader live)
      (close-database (live-database-reader live))
      (setf (live-database-reader live) nil (live-database-views live) nil)))
  t)

(defmacro with-live-database ((name path &rest options) &body body)
  (let ((handle (gensym "LIVE")))
    `(let ((,handle (open-live-database ,path ,@options)))
       (unwind-protect (let ((,name ,handle)) ,@body)
         (close-live-database ,handle)))))

(defun current-reader (live)
  "Writers outside this handle must never leave a silently outdated view."
  (let ((reader (or (live-database-reader live) (error 'database-closed))))
    (check-current-snapshot reader)
    reader))

(defun find-view (live name)
  (find name (live-database-views live) :key #'materialization-name :test #'equal))

(defun materialize-query (live name query)
  "Evaluate once for every patient. Subsequent batches refresh only affected rows."
  (check-type name string)
  (when (zerop (length name)) (error "Expected a view name"))
  (sb-thread:with-mutex ((live-database-lock live))
    (let ((reader (current-reader live)))
      (when (find-view live name) (error "View ~S already exists" name))
      (unless (member (query-result-type query) '(:boolean :integer :null))
        (error "Only patient-local scalar views are supported"))
      (let* ((rows (execute-query reader query :values t))
             (n (loop for value being the hash-values of rows count (eq t value))))
        (push (%view (copy-seq name) query rows n) (live-database-views live))
        (hash-table-count rows)))))

(defun copy-view-rows (rows)
  (let ((copy (make-hash-table :test 'equal :size (hash-table-count rows))))
    (maphash (lambda (id value) (setf (gethash (copy-seq id) copy) value)) rows)
    copy))

(defun view-result (live name &key (patient nil patient-p) count)
  "Read one stored value, a Boolean cohort size or an independent copy of the value map."
  (when (and patient-p count) (error "Choose either a patient or a cohort count"))
  (sb-thread:with-mutex ((live-database-lock live))
    (current-reader live)
    (let* ((view (or (find-view live name) (error "Unknown view ~S" name)))
           (rows (materialization-rows view)))
      (cond (patient-p
             (multiple-value-bind (value found) (gethash (check-id patient) rows)
               (unless found (error 'unknown-patient :id patient))
               value))
            (count
             (unless (eq :boolean (query-result-type (materialization-query view)))
               (error "A cohort count requires a Boolean expression"))
             (materialization-matches view))
            (t (copy-view-rows rows))))))

(defun affected-patients (reader changes views)
  ;; For a correction, invalidate both the old and new subject, even if the
  ;; resource ID and all of its codings stayed the same.
  (let ((ids (make-hash-table :test 'equal))
        (types (loop for view in views
                     append (expression-resource-types
                             (prepared-query-expression (materialization-query view))))))
    (flet ((note (json)
             (when json
               (let ((record (parse-document json)))
                 (if (and (equal (j record "resourceType") "Medication")
                          (member "Medication" types :test #'equal))
                     (map-current-patients reader (database-counts reader)
                       (lambda (id total)
                         (declare (ignore total))
                         (setf (gethash (copy-seq id) ids) t)))
                     (let ((id (resource-patient record types)))
                       (when id (setf (gethash id ids) t))))))))
      (dolist (change changes)
        (unless (eq :insert (resource-change-operation change))
          (note (get-resource reader (resource-change-key change))))
        (note (resource-change-json change))))
    (sort (loop for id being the hash-keys of ids collect id) #'string<)))

(defun view-deltas (view candidate ids)
  (let ((query (materialization-query view)))
    ;; Losing coverage affects the validity of the entire query.
    (check-reads (database-counts candidate) (prepared-query-expression query))
    (loop for id in ids
          for before = (gethash id (materialization-rows view) :absent)
          for after = (if (nth-value 1 (patient-total candidate id))
                          (execute-query candidate query :patient id)
                          :absent)
          unless (eql before after)
          collect (list :view (copy-seq (materialization-name view))
                        :patient (copy-seq id) :before before :after after))))

(defun install-deltas (live deltas)
  (dolist (delta deltas)
    (let* ((view (find-view live (getf delta :view)))
           (rows (materialization-rows view))
           (id (getf delta :patient))
           (after (getf delta :after)))
      (when (eq (getf delta :before) t) (decf (materialization-matches view)))
      (when (eq after t) (incf (materialization-matches view)))
      (if (eq after :absent)
          (remhash id rows)
          (setf (gethash (copy-seq id) rows) after)))))

(defmethod apply-batch ((live live-database) changes)
  "Return the batch size, changed cells and unique affected patient IDs.
A failed candidate leaves the file and all materializations unchanged."
  (sb-thread:with-mutex ((live-database-lock live))
    (let* ((base (current-reader live))
           (pending (index-changes changes))
           (ids (affected-patients base changes (live-database-views live)))
           (candidate nil) (deltas nil))
      (unwind-protect
           (let ((size
                   (commit-batch
                    base pending
                    (lambda (source &optional frame)
                      ;; An incremental candidate inherits the pinned base catalog.
                      ;; Give it its own descriptor before handing it to the live reader.
                      (setf candidate
                            (if (database-p source)
                                (progn
                                  (setf (database-stream source)
                                        (open (database-path base) :external-format :utf-8))
                                  source)
                                (open-database source))
                            (database-generation candidate) (when frame (frame-generation frame))
                            (database-frame candidate) frame
                            (database-path candidate) (if frame
                                                          (store-file (store-root base) (frame-slot frame))
                                                          (database-path base))
                            deltas (loop for view in (live-database-views live)
                                         append (view-deltas view candidate ids))))
                    (lambda (root frame slot)
                      (record-view-changes live root frame slot deltas)))))
             ;; The handle lock excludes readers until every view is current.
             ;; If interrupted before the switch, current-reader detects the stale inode.
             (install-deltas live deltas)
             (setf (live-database-reader live) candidate candidate nil)
             (close-database base)
             (values size deltas ids))
        (when candidate (close-database candidate))))))
