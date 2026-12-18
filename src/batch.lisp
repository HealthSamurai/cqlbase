(in-package #:cqlbase)

;; One change per identity. References are resolved against the final state,
;; so inserts and deletions in the same batch can appear in any order.
(defstruct (resource-change (:constructor %change (operation key &optional json))
                            (:copier nil))
  (operation nil :read-only t)
  (key nil :read-only t)
  (json nil :read-only t))

(defun resource-line (json)
  (check-type json string)
  (when (find #\Newline json) (error "Expected a single NDJSON resource line"))
  (copy-seq json))

(defun insert-resource (json)
  "Prepare an insertion. The resource must be absent in the base snapshot."
  (let ((text (resource-line json)))
    (%change :insert (original-key text) text)))

(defun replace-resource (key json)
  "Prepare replacement of an existing resource without changing its identity."
  (let ((id (copy-seq (check-resource-key key))))
    (%change :replace id (validate-original id (resource-line json)))))

(defun delete-resource (key)
  "Prepare deletion of an existing resource."
  (%change :delete (copy-seq (check-resource-key key))))

(defun index-changes (changes)
  (unless (and (consp changes) (list-length changes)) (error "Expected a non-empty batch"))
  (let ((pending (make-hash-table :test 'equal)))
    (dolist (change changes pending)
      (check-type change resource-change)
      (let ((key (resource-change-key change)))
        (when (gethash key pending) (error "Multiple changes for ~A" key))
        (setf (gethash key pending) change)))))

(defun write-batch-input (db pending out)
  "Stream the old records, replacing or omitting touched keys, then add new keys."
  (map-originals
   db (lambda (key json)
        (let ((change (gethash key pending)))
          (if (null change)
              (write-line json out)
              (progn
                (ecase (resource-change-operation change)
                  (:insert (error "Resource already exists: ~A" key))
                  (:replace (write-line (resource-change-json change) out))
                  (:delete nil))
                (remhash key pending))))))
  (maphash (lambda (key change)
             (unless (eq :insert (resource-change-operation change))
               (error "Unknown resource ~A" key))
             (write-line (resource-change-json change) out))
           pending))

(defgeneric commit-layer (reader work pending prepare record-changes))

(defun commit-batch (db pending &optional prepare record-changes)
  "Commit a nonempty list of changes to the path opened by DB. Return its size.
DB remains pinned to the original snapshot. Open a new handle after success.
Signal STALE-SNAPSHOT if another writer has replaced the file."
  (call-with-reader
   db (lambda (reader)
        (require-originals reader)
        (let* ((target (database-path reader))
               (size (hash-table-count pending)))
          (call-with-batch-workspace
           reader
           (lambda (work)
             (unless (and (database-generation reader)
                          (commit-layer reader work pending prepare record-changes))
               (let ((input (merge-pathnames "batch.ndjson" work)))
                 (with-open-file (out input :direction :output :external-format :utf-8)
                   (write-batch-input reader pending out))
                 (let ((inputs (list (sb-ext:native-namestring input))))
                   (if (database-generation reader)
                       (commit-store reader work inputs prepare record-changes)
                       (publish-snapshot target work inputs t reader prepare)))))))
          ;; Let a runnable worker take the just-released flock on a shared
          ;; CPU before the caller starts another batch in a tight loop.
          (when (database-generation reader) (sb-thread:thread-yield))
          size))))

(defgeneric apply-batch (db changes)
  (:documentation "Commit a nonempty list of changes. Return the number of submitted changes."))

(defmethod apply-batch ((db database) changes)
  (commit-batch db (index-changes changes)))
