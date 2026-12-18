(in-package #:cqlbase)

;; A layer contains its parent frame followed by sorted I/R/D records.
;; Each record is followed by the removal (-) and addition (+) of the same
;; posting rows the bulk importer generates. Source JSON may contain tabs.
(defun duplicate-map (table)
  (let ((result (make-hash-table :test 'equal :size (hash-table-count table))))
    (maphash (lambda (k v) (setf (gethash k result) v)) table)
    result))

(defun fork-overlay (previous)
  (if previous
      (make-overlay :records (duplicate-map (overlay-records previous))
                    :patients (duplicate-map (overlay-patients previous))
                    :groups (duplicate-map (overlay-groups previous))
                    :bytes (overlay-bytes previous))
      (make-overlay)))

(defun collect-edit (edits row sign)
  (let* ((a (position #\Tab row)) (b (position #\Tab row :start (1+ a)))
         (kind (if (char= (char row 0) #\X) :exists-observation :exists-condition))
         (key (list kind (subseq row 1 a) (subseq row (1+ a) b)))
         (entry (or (gethash key edits) (setf (gethash key edits) (make-group-edit)))))
    (incf (group-edit-adjustment entry) sign)
    (when (plusp sign) (push (subseq row (1+ b)) (group-edit-rows entry)))))

(defun merge-group-edits (overlay edits pending)
  (let ((groups (overlay-groups overlay)))
    (maphash
     (lambda (key edit)
       (let ((prior (gethash key groups)))
         (when prior
           (incf (group-edit-adjustment edit) (group-edit-adjustment prior))
           (dolist (row (group-edit-rows prior))
             (unless (gethash (posting-resource (first key) row) pending)
               (push row (group-edit-rows edit)))))
         (setf (group-edit-rows edit) (sort (group-edit-rows edit) #'string<)
               (gethash key groups) edit)))
     edits)))

(defun condition-reference-p (db id)
  ;; v3 has Observation totals per patient but no Condition totals. Only a
  ;; Patient deletion needs to probe the remaining Condition code groups.
  (when (plusp (totals-conditions (database-counts db)))
    (dolist (groups (list (database-groups db) (overlay-groups (database-overlay db))))
      (maphash (lambda (key entry)
                 (declare (ignore entry))
                 (destructuring-bind (kind system code) key
                   (when (and (eq kind :exists-condition)
                              (patient-hits db (list :operation kind :system system :code code) id nil))
                     (return-from condition-reference-p t))))
               groups))))

(defun update-patients (base candidate patients references)
  (when (zerop (totals-patients (database-counts candidate))) (error "Expected at least one Patient"))
  (let ((table (overlay-patients (database-overlay candidate))))
    (maphash
     (lambda (id operation)
       (let ((n (+ (or (patient-total base id) 0) (gethash id references 0))))
         (when (and (eq operation :delete)
                    (or (plusp n) (condition-reference-p candidate id)))
           (error "Unresolved Patient/~A" id))
         (setf (gethash id table) (unless (eq operation :delete) n))))
     patients)
    (maphash
     (lambda (id difference)
       (unless (gethash id patients)
         (let ((n (patient-total base id)))
           (unless n (error "Unresolved Patient/~A" id))
           (setf (gethash id table) (+ n difference)))))
     references)))

(defun project-batch (base pending)
  "Prepare a private sparse candidate without scanning the base snapshot."
  (let* ((candidate (copy-database base))
         (overlay (fork-overlay (database-overlay base)))
         (counts (copy-totals (database-counts base)))
         (edits (make-hash-table :test 'equal))
         (patients (make-hash-table :test 'equal))
         (references (make-hash-table :test 'equal))
         (out (make-string-output-stream)))
    ;; Only the descriptor is borrowed while validating. The caller owns the
    ;; base lock. A retained live successor opens its own descriptor.
    (setf (database-overlay candidate) overlay
          (database-counts candidate) counts
          (database-lock candidate) (sb-thread:make-mutex :name "CQLbase candidate")
          (database-seek-buffer candidate) nil)
    (labels ((project (text sign)
               (let* ((n (make-totals))
                      (projection (with-output-to-string (s) (import-resource text s n))))
                 (incf (totals-patients counts) (* sign (totals-patients n)))
                 (incf (totals-observations counts) (* sign (totals-observations n)))
                 (incf (totals-conditions counts) (* sign (totals-conditions n)))
                 (incf (totals-codings counts) (* sign (totals-codings n)))
                 (incf (totals-skipped counts) (* sign (totals-skipped n)))
                 (with-input-from-string (in projection)
                   (loop for row = (read-line in nil) while row do
                     (write-char (if (plusp sign) #\+ #\-) out)
                     (write-line row out)
                     (case (char row 0)
                       (#\P
                        (let ((tab (position #\Tab row)))
                          (when tab
                            (incf (gethash (subseq row 1 tab) references 0)
                                  (if (char= #\O (char row (1+ tab))) sign 0)))))
                       ((#\X #\Y) (collect-edit edits row sign))))))))
      (dolist (key (sort (loop for k being the hash-keys of pending collect k) #'string<))
        (let* ((change (gethash key pending))
               (op (resource-change-operation change))
               (old (current-resource base key))
               (new (resource-change-json change)))
          (if (eq op :insert)
              (when old (error "Resource already exists: ~A" key))
              (unless old (error "Unknown resource ~A" key)))
          (when (uiop:string-prefix-p "Patient/" key)
            (setf (gethash (subseq key 8) patients) op))
          (setf (gethash key (overlay-records overlay)) new)
          (write-char (ecase op (:insert #\I) (:replace #\R) (:delete #\D)) out)
          (write-string key out)
          (when new (write-char #\Tab out) (write-string new out))
          (terpri out)
          (when old (project old -1))
          (when new (project new 1)))))
    (merge-group-edits overlay edits pending)
    (update-patients base candidate patients references)
    (let ((data (sb-ext:string-to-octets (get-output-stream-string out) :external-format :utf-8)))
      (incf (overlay-bytes overlay) (+ +frame-size+ (length data)))
      (values candidate data))))

(defun decode-batch (data)
  (let ((changes nil))
    (with-input-from-string (in (sb-ext:octets-to-string data :start +frame-size+ :external-format :utf-8))
      (loop for row = (read-line in nil) while row do
        (case (char row 0)
          ((#\I #\R)
           (let* ((tab (position #\Tab row)) (key (subseq row 1 tab))
                  (json (validate-original key (subseq row (1+ tab)))))
             (push (%change (if (char= (char row 0) #\I) :insert :replace) key json) changes)))
          (#\D (push (delete-resource (subseq row 1)) changes))
          ((#\+ #\-) nil)
          (otherwise (error "Invalid layer operation")))))
    (index-changes changes)))

(defmethod restore-layer ((reader database) data)
  ;; Verify persisted index changes using the same validation as new batches.
  (multiple-value-bind (candidate expected) (project-batch reader (decode-batch data))
    (when (mismatch expected data :start2 +frame-size+) (error "Inconsistent layer projections"))
    (setf (database-counts reader) (database-counts candidate)
          (database-overlay reader) (database-overlay candidate))))

(defmethod commit-layer ((reader database) work pending prepare record-changes)
  (let* ((parent (database-frame reader))
         (depth (1+ (frame-depth parent))))
    (when (and (incremental-frame-p parent) (<= depth +max-layers+)
               (<= (loop for change being the hash-values of pending
                         sum (length (resource-change-json change))) +max-layer-bytes+))
      (multiple-value-bind (candidate data) (project-batch reader pending)
        (when (<= (overlay-bytes (database-overlay candidate)) +max-layer-bytes+)
          (let ((temp (merge-pathnames "layer" work)))
            (with-open-file (out temp :direction :output :element-type '(unsigned-byte 8))
              (sb-posix:fchmod (sb-sys:fd-stream-fd out) #o600)
              (write-sequence parent out)
              (write-sequence data out))
            (let ((frame (store-frame temp (1+ (frame-generation parent)) (frame-identity parent)
                                      :slot (frame-slot parent) :depth depth)))
              (when prepare (funcall prepare candidate frame))
              (publish-commit (store-root reader) temp frame record-changes)
              t)))))))

(defun compact-store (path)
  "Replace the base and all layers by a verified full snapshot at the same generation."
  (with-store (reader path)
    (call-with-batch-workspace
     reader (lambda (work)
              (let ((input (merge-pathnames "export.ndjson" work)))
                (with-open-file (out input :direction :output :external-format :utf-8)
                  (export-resources reader out))
                (commit-store reader work (list (sb-ext:native-namestring input)) nil nil :compact t))))
    (database-generation reader)))
