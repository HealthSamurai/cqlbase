(in-package #:cqlbase)

(define-condition cursor-gap (error) ()
  (:report (lambda (c out)
             (declare (ignore c))
             (write-string "Change history unavailable. Subscribe again for a current snapshot." out))))

(defun feed-prefix (frame name)
  ;; A view name is immutable within one store. Bind cursors to that identity
  ;; and the current semantics. Cursors are positions, not access credentials.
  (let ((bytes (sb-ext:string-to-octets (format nil "~A/~A" *view-semantics* name)
                                         :external-format :utf-8)))
    (format nil "c1-~A-~8,'0X-" (catalog-id frame) (crc32 bytes (length bytes)))))

(defun feed-cursor (prefix generation)
  (format nil "~A~D" prefix generation))

(defun subscribe-view (live name)
  "Return an initial patient map, a resume cursor and the Boolean count if applicable."
  (sb-thread:with-mutex ((live-database-lock live))
    (call-with-catalog
     live (lambda (frame doc)
            (declare (ignore doc))
            (let ((view (find-view live name)))
              (unless (and view (materialization-source view))
                (error "Expected a persistent view named ~S" name))
              (values (copy-view-rows (materialization-rows view))
                      (feed-cursor (feed-prefix frame name) (frame-generation frame))
                      (when (eq :boolean (query-result-type (materialization-query view)))
                        (materialization-matches view))))))))

(defun encode-change-value (value)
  (if (eq value :absent) "absent" (json-scalar value)))

(defun decode-change-value (value)
  (cond ((equal value "absent") :absent)
        ((eq value 'yason:true) t)
        ((eq value 'yason:false) nil)
        ((or (eq value :null) (typep value '(integer 0 *))) value)
        (t (error "Invalid change value"))))

(defun view-commit (view deltas)
  (let* ((name (materialization-name view))
         (before (materialization-matches view))
         (after before)
         (changes
           (loop for delta in deltas when (equal (getf delta :view) name)
                 collect (let ((old (getf delta :before)) (new (getf delta :after)))
                           (when (eq old t) (decf after))
                           (when (eq new t) (incf after))
                           (vector (getf delta :patient) (encode-change-value old)
                                   (encode-change-value new)))))
         (doc (cql-object "rows" (coerce changes 'vector))))
    (when (eq :boolean (query-result-type (materialization-query view)))
      (setf (gethash "before" doc) before (gethash "after" doc) after))
    doc))

(defmethod record-view-changes ((live live-database) root frame slot deltas)
  ;; Stage and sync before committing the data. Readers cap replay at the WAL
  ;; generation, so even a complete feed file cannot expose an aborted commit.
  (let ((views (make-hash-table :test 'equal)))
    (dolist (view (live-database-views live))
      (when (materialization-source view)
        (setf (gethash (materialization-name view) views) (view-commit view deltas))))
    (when (plusp (hash-table-count views))
      (write-view-document
       root (cql-object "generation" (write-to-string (frame-generation frame))
                        "store" (catalog-id frame) "semantics" *view-semantics* "views" views)
       slot '(:feed-synced :feed-renamed :feed-published)))))

(defun decode-change (row)
  (let ((old (decode-change-value (aref row 1))) (new (decode-change-value (aref row 2))))
    (list :patient (aref row 0)
          :operation (cond ((eq old :absent) :insert) ((eq new :absent) :remove) (t :update))
          :before old :after new)))

(defun read-view-commit (root frame name generation)
  (let* ((doc (read-view-document (change-file root generation)))
         (data (and doc (gethash name (gethash "views" doc)))))
    (unless (and data (equal (gethash "store" doc) (catalog-id frame))
                 (equal (gethash "semantics" doc) *view-semantics*)
                 (= generation (natural-number (gethash "generation" doc))))
      (error 'cursor-gap))
    (list :generation generation :before-count (gethash "before" data)
          :after-count (gethash "after" data)
          :changes (map 'list #'decode-change (gethash "rows" data)))))

(defun view-changes (path name cursor &key (limit 8))
  "Poll up to LIMIT committed batches. Return the ordered batches and next cursor.
An empty list leaves the cursor unchanged. CURSOR-GAP requires a new subscription."
  (check-type limit (integer 1 32))
  (let ((root (uiop:ensure-directory-pathname (absolute-path path))))
    (call-with-publication-lock
     root
     (lambda ()
       (multiple-value-bind (frame dirty) (read-store-log root)
         (when dirty (setf frame (recover-store root)))
         (let* ((prefix (feed-prefix frame name))
                (offset (length prefix)) (current (frame-generation frame)))
           (unless (and (stringp cursor) (< offset (length cursor) (+ offset 21))
                        (uiop:string-prefix-p prefix cursor)
                        (every #'digit-char-p (subseq cursor offset)))
             (error 'cursor-gap))
           (let* ((start (parse-integer cursor :start offset)) (end (min (+ start limit) current)))
             (unless (<= 0 (- current start) +change-retention+) (error 'cursor-gap))
             (values (loop for i from (1+ start) to end collect (read-view-commit root frame name i))
                     (feed-cursor prefix end)))))))))
