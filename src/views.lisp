(in-package #:cqlbase)

;; A live database owns its current pinned reader and a set of patient-local
;; scalar expressions. Ordinary open-database handles never switch generation.
(defstruct (live-database (:constructor %live (reader)))
  reader (views nil) (catalog-revision 0)
  ;; Derived (kind system code patient) counts, filled on first touch. Never persisted.
  (counts (make-hash-table :test 'equal)) (lock (sb-thread:make-mutex :name "CQLbase live database")))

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
      (setf (live-database-reader live) nil (live-database-views live) nil)
      (clrhash (live-database-counts live))))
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
  "Return sorted patient IDs and every old (-1) or new (1) record as (sign . json)."
  ;; For a correction, invalidate both the old and new subject, even if the
  ;; resource ID and all of its codings stayed the same.
  (let ((ids (make-hash-table :test 'equal)) (records nil)
        (types (loop for view in views
                     append (expression-resource-types
                             (prepared-query-expression (materialization-query view))))))
    (flet ((note (json sign)
             (when json
               (push (cons sign json) records)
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
          (note (get-resource reader (resource-change-key change)) -1))
        (note (resource-change-json change) 1)))
    (values (sort (loop for id being the hash-keys of ids collect id) #'string<) records)))

;; Delta operators cover scalar expressions over unfiltered, indexed existence
;; and count reads. Event filters and resource collections are re-evaluated.
(defstruct count-delta
  stored                                ; The live handle's counts, read only before commit.
  (adjustments (make-hash-table :test 'equal))
  (updates (make-hash-table :test 'equal)))

(defun count-key (group id)
  (list (getf group :operation) (getf group :system) (getf group :code) id))

(defun incremental-expression-p (expr)
  (case (expression-op expr)
    (:literal t)
    (:resources nil)
    (:read (let ((group (read-source-plan (expression-data expr))))
             (or (null group)
                 (and (member (getf group :operation) '(:exists-observation :exists-condition))
                      (null (getf group :where))))))
    (otherwise (and (incremental-expression-p (expression-left expr))
                    (or (null (expression-right expr))
                        (incremental-expression-p (expression-right expr)))))))

(defun incremental-view-p (view)
  (incremental-expression-p (prepared-query-expression (materialization-query view))))

(defun stage-count (delta key count)
  (when (minusp count) (error "Inconsistent incremental count for Patient/~A" (fourth key)))
  (setf (gethash key (count-delta-updates delta)) count))

(defun prepare-count-delta (stored records)
  "Net the old and new postings of validated RECORDS without changing STORED."
  (let* ((delta (make-count-delta :stored stored)) (adjustments (count-delta-adjustments delta)))
    (loop for (sign . json) in records do
      ;; Use the importer's projection. A duplicate Coding is still one event.
      (let ((keys (make-hash-table :test 'equal)))
        (with-input-from-string
            (in (with-output-to-string (out) (import-resource json out (make-totals) :sparse t)))
          (loop for row = (read-line in nil) while row do
            (let ((kind (case (char row 0) (#\X :exists-observation) (#\Y :exists-condition))))
              (when kind
                (destructuring-bind (system code id &rest event)
                    (uiop:split-string (subseq row 1) :separator '(#\Tab))
                  (declare (ignore event))
                  (setf (gethash (list kind system code id) keys) t))))))
        (loop for key being the hash-keys of keys do (incf (gethash key adjustments 0) sign))))
    (maphash (lambda (key adjustment)
               (let ((count (gethash key stored)))
                 (when count (stage-count delta key (+ count adjustment)))))
             adjustments)
    delta))

(defun candidate-count (delta candidate group id)
  "Use an adjusted count, or read the candidate index the first time it is needed."
  (let ((key (count-key group id)))
    (or (gethash key (count-delta-updates delta))
        (gethash key (count-delta-stored delta))
        (stage-count delta key (call-with-reader
                                candidate (lambda (reader) (patient-hits reader group id t)))))))

(defun incremental-value (expr delta candidate id total before)
  (flet ((adjustment (read)
           (gethash (count-key (read-source-plan read) id) (count-delta-adjustments delta) 0)))
    (let ((reads (query-reads expr)))
      (cond
        ;; Without a relevant posting change the stored value is still exact.
        ((and (not (eq before :absent))
              (every (lambda (read) (and (read-source-plan read) (zerop (adjustment read)))) reads))
         before)
        ;; The row of a plain count is its own operator state.
        ((and (integerp before) (eq :read (expression-op expr))
              (read-source-plan (expression-data expr)))
         (let ((value (+ before (adjustment (expression-data expr)))))
           (when (minusp value) (error "Inconsistent incremental count for Patient/~A" id))
           value))
        (t (labels ((value (node)
                      (case (expression-op node)
                        (:literal (expression-data node))
                        (:read (let* ((read (expression-data node)) (group (read-source-plan read)))
                                 (if group
                                     (let ((n (candidate-count delta candidate group id)))
                                       (if (eq :observation-count (getf read :operation)) n (plusp n)))
                                     total)))
                        (otherwise
                         (scalar-result (expression-op node) (value (expression-left node))
                                        (when (expression-right node)
                                          (value (expression-right node))))))))
             (value expr)))))))

(defparameter *view-count-limit* 65536)

(defun install-counts (live delta)
  (when delta
    ;; This is a cache, so forgetting counts is safe. Bound growth even for
    ;; long-lived writers with a steady stream of new patients and codes.
    (let ((stored (live-database-counts live)))
      (maphash (lambda (key count)
                 (cond ((zerop count) (remhash key stored))
                       (t (when (>= (hash-table-count stored) *view-count-limit*) (clrhash stored))
                          (setf (gethash key stored) count))))
               (count-delta-updates delta)))))

(defun view-deltas (view candidate ids delta changed-types)
  "Maintain supported views from DELTA. Otherwise re-evaluate each affected patient."
  (let* ((query (materialization-query view)) (expr (prepared-query-expression query))
         (incremental (and delta (incremental-view-p view))))
    ;; Losing coverage affects the validity of the entire query.
    (check-reads (database-counts candidate) expr)
    ;; Population membership can change even for definitions with no Retrieve.
    (when (and (eq (expression-op expr) :resources)
               (not (member "Patient" changed-types :test #'equal))
               (not (intersection (expression-resource-types expr) changed-types :test #'equal)))
      (return-from view-deltas nil))
    (loop for id in ids
          for before = (gethash id (materialization-rows view) :absent)
          for after = (multiple-value-bind (total present) (patient-total candidate id)
                        (cond ((not present)
                               ;; Removing a patient must not leave a dangling
                               ;; Task, Encounter or other retained view input.
                               (when (eq (expression-op expr) :resources)
                                 (group-resources candidate expr id))
                               :absent)
                              (incremental
                               (incremental-value (prepared-query-expression query)
                                                  delta candidate id total before))
                              (t (execute-query candidate query :patient id))))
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
           (views (live-database-views live))
           (changed-types (loop with types = nil for change in changes
                                for key = (resource-change-key change)
                                do (pushnew (subseq key 0 (position #\/ key)) types :test #'equal)
                                finally (return types)))
           (candidate nil) (deltas nil) (counts nil))
      (multiple-value-bind (ids records) (affected-patients base changes views)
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
                              counts (when (some #'incremental-view-p views)
                                       (prepare-count-delta (live-database-counts live) records))
                              deltas (loop for view in views
                                           append (view-deltas view candidate ids counts changed-types))))
                      (lambda (root frame slot)
                        (record-view-changes live root frame slot deltas)))))
               ;; The handle lock excludes readers until every view is current.
               ;; If interrupted before the switch, current-reader detects the stale inode.
               (install-deltas live deltas)
               (install-counts live counts)
               (setf (live-database-reader live) candidate candidate nil)
               (close-database base)
               (values size deltas ids))
          (when candidate (close-database candidate)))))))
