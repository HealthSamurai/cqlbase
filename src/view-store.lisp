(in-package #:cqlbase)

;; The catalog is authoritative for registered CQL. Its rows are a derived
;; checkpoint. Writes to the underlying store can safely run ahead of it.
;; Bump this identity for any change to the meaning of an accepted expression.
(defparameter *view-semantics* "CQLbase/scalar-2;FHIR/4.0.1;QICore/6.0.0;terminology/expansion-1")
(defconstant +catalog-limit+ (* 64 1024 1024))

(defun view-document (view)
  (let ((rows (make-hash-table :test 'equal)))
    (maphash (lambda (id value) (setf (gethash id rows) (json-scalar value)))
             (materialization-rows view))
    (cql-object "name" (materialization-name view) "source" (materialization-source view)
                "definition" (materialization-definition view) "rows" rows
                "libraries" (coerce (materialization-libraries view) 'vector)
                "valueSets" (coerce (materialization-value-sets view) 'vector))))

(defun write-view-document (root document target stages)
  (let* ((path (merge-pathnames "views.tmp" root))
         (data (sb-ext:string-to-octets (with-output-to-string (out) (yason:encode document out))
                                        :external-format :utf-8))
         (header (make-array 8 :element-type '(unsigned-byte 8))))
    (when (> (length data) +catalog-limit+) (error "View checkpoint exceeds 64 MiB"))
    (setf (little-endian header 0 4) (length data)
          (little-endian header 4 4) (crc32 data (length data)))
    (when (probe-file path) (delete-file path))
    (with-open-file (out path :direction :output :if-exists :error :element-type '(unsigned-byte 8))
      (sb-posix:fchmod (sb-sys:fd-stream-fd out) #o600)
      (write-sequence header out)
      (write-sequence data out)
      (finish-output out)
      (sb-posix:fsync (sb-sys:fd-stream-fd out)))
    (store-boundary (first stages))
    (sb-posix:rename path target)
    (store-boundary (second stages))
    (sync-path root)
    (store-boundary (third stages))))

(defun write-view-catalog (root document)
  (write-view-document root document (merge-pathnames "views.catalog" root)
                       '(:views-synced :views-renamed :views-published)))

(defun catalog-id (frame)
  ;; The native JSON reader accepts signed integers. Store IDs use all 64 bits.
  (format nil "~16,'0X" (frame-identity frame)))

(defun read-view-document (path)
  (with-open-file (in path :element-type '(unsigned-byte 8)
                      :if-does-not-exist nil)
    (when in
      (let* ((header (read-octets in 0 8))
             (length (little-endian header 0 4)))
        (unless (and (<= length +catalog-limit+) (= (file-length in) (+ 8 length)))
          (error "Invalid view checkpoint length"))
        (let ((data (read-octets in 8 length)))
          (unless (= (crc32 data length) (little-endian header 4 4))
            (error "Invalid view checkpoint checksum"))
          (parse-document (sb-ext:octets-to-string data :external-format :utf-8)))))))

(defun read-view-catalog (root frame)
  (let ((doc (read-view-document (merge-pathnames "views.catalog" root))))
    (when doc
      (unless (and (eql 1 (gethash "format" doc))
                   (typep (gethash "revision" doc) '(integer 1 *))
                   (typep (gethash "views" doc) 'simple-vector))
        (error "Invalid view catalog"))
      (unless (equal (catalog-id frame) (gethash "store" doc))
        (error "View catalog belongs to a different store"))
      (unless (<= 0 (natural-number (gethash "generation" doc)) (frame-generation frame))
        (error "View catalog is ahead of the store"))
      doc)))

(defun save-views (live frame views)
  (let* ((reader (live-database-reader live))
         (revision (1+ (live-database-catalog-revision live)))
         (persistent (remove-if-not #'materialization-source views))
         (document (cql-object "format" 1 "revision" revision "store" (catalog-id frame)
                               "generation" (write-to-string (frame-generation frame)) "snapshotCRC" (little-endian frame 32 4)
                               "semantics" *view-semantics* "views" (map 'vector #'view-document persistent))))
    (write-view-catalog (store-root reader) document)
    (setf (live-database-catalog-revision live) revision)
    (frame-generation frame)))

(defun call-with-catalog (live function &key opening)
  "Serialize registration and checkpoint replacement with generation publication."
  (let ((reader (or (live-database-reader live) (error 'database-closed))))
    (unless (database-generation reader) (error "Persistent views require a durable store"))
    (let ((root (store-root reader)))
      (call-with-publication-lock
       root (lambda ()
              (let* ((frame (read-store-log root))
                     (doc (read-view-catalog root frame))
                     (revision (if doc (gethash "revision" doc) 0)))
                (require-store-generation reader frame)
                (when opening
                  (let ((temp (merge-pathnames "views.tmp" root)))
                    (when (probe-file temp) (delete-file temp))))
                (if opening
                    (setf (live-database-catalog-revision live) revision)
                    (unless (= revision (live-database-catalog-revision live))
                      (error 'stale-snapshot)))
                (funcall function frame doc)))))))

(defun restored-rows (reader query rows)
  (unless (and (hash-table-p rows)
               (= (hash-table-count rows) (totals-patients (database-counts reader))))
    (error "Invalid view checkpoint population"))
  (maphash
   (lambda (id raw)
     (unless (nth-value 1 (patient-total reader id)) (error 'unknown-patient :id id))
     (setf (gethash id rows)
           (cond ((eq raw :null) :null)
                 ((eq (query-result-type query) :boolean)
                  (ecase raw (yason:true t) (yason:false nil)))
                 ((and (eq (query-result-type query) :integer) (typep raw '(integer 0 *))) raw)
                 (t (error "Invalid checkpoint value for Patient/~A" id)))))
   rows)
  rows)

(defun make-persistent-view (reader name source definition &optional cached libraries value-sets)
  (unless (and (stringp name) (plusp (length name))) (error "Expected a view name"))
  ;; Checkpoints contain documents, never file paths supplied by the catalog.
  (unless (and (every #'hash-table-p libraries) (every #'hash-table-p value-sets))
    (error "Invalid embedded view dependencies"))
  (let* ((query (prepare-cql source definition :libraries libraries :value-sets value-sets))
         (rows (progn
                 (unless (member (query-result-type query) '(:boolean :integer :null))
                   (error "Only patient-local scalar views are supported"))
                 (if cached (restored-rows reader query cached)
                     (execute-query reader query :values t))))
         (matches (loop for value being the hash-values of rows count (eq t value)))
         (view (%view (copy-seq name) query rows matches)))
    (setf (materialization-source view) (copy-seq source)
          (materialization-definition view) (copy-seq definition)
          (materialization-libraries view) libraries
          (materialization-value-sets view) value-sets)
    view))

(defmethod restore-views ((live live-database))
  (call-with-catalog
   live
   (lambda (frame doc)
     (when doc
       (let ((reuse (and (= (natural-number (gethash "generation" doc)) (frame-generation frame))
                         (= (gethash "snapshotCRC" doc) (little-endian frame 32 4))
                         (equal (gethash "semantics" doc) *view-semantics*))))
         (loop for item across (gethash "views" doc)
               for name = (gethash "name" item) do
                 (when (find-view live name) (error "Duplicate view ~S" name))
                 (push (make-persistent-view (live-database-reader live) name (gethash "source" item)
                                             (gethash "definition" item) (and reuse (gethash "rows" item))
                                             (coerce (gethash "libraries" item) 'list)
                                             (coerce (gethash "valueSets" item) 'list))
                       (live-database-views live)))
         (setf (live-database-views live) (nreverse (live-database-views live)))
         (unless reuse (save-views live frame (live-database-views live))))))
   :opening t))

(defun materialize-cql (live name source definition &key libraries value-sets)
  "Register a durable view by name, CQL source text and definition. Return its patient count."
  (sb-thread:with-mutex ((live-database-lock live))
    (call-with-catalog
     live (lambda (frame doc)
            (declare (ignore doc))
            (when (find-view live name) (error "View ~S already exists" name))
            (let* ((view (make-persistent-view
                          (live-database-reader live) name source definition nil
                          (mapcar (lambda (item) (local-document item t)) libraries)
                          (mapcar #'local-document value-sets)))
                   (views (cons view (live-database-views live))))
              (save-views live frame views)
              (setf (live-database-views live) views)
              (hash-table-count (materialization-rows view)))))))

(defun checkpoint-views (live)
  "Persist the latest results for registered CQL views. Return the incorporated generation."
  (sb-thread:with-mutex ((live-database-lock live))
    (call-with-catalog live (lambda (frame doc)
                              (declare (ignore doc))
                              (save-views live frame (live-database-views live))))))
