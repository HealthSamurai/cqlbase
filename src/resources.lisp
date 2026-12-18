(in-package #:cqlbase)

(defun original-key (json)
  (let* ((record (parse-json json))
         (type (check-type-name (string-field record "resourceType")))
         (id (check-id (string-field record "id"))))
    (format nil "~A/~A" type id)))

(defun validate-original (key json)
  (unless (equal key (original-key json))
    (error "Resource identity mismatch at ~A" key))
  json)

(defun require-originals (db)
  (unless (database-originals db)
    (error "No original resources. Reimport using import-full."))
  (database-originals db))

(defun current-resource (reader key)
  (when (database-overlay reader)
    (multiple-value-bind (json found) (gethash key (overlay-records (database-overlay reader)))
      (when found (return-from current-resource (when json (copy-seq json))))))
  (let ((json (apply #'find-resource-json (database-stream reader)
                     (append (require-originals reader) (list key)))))
    (when json (validate-original key json))))

(defun get-resource (db key)
  "Return the exact NDJSON text for Type/id or NIL for an absent key."
  (check-resource-key key)
  (call-with-reader db (lambda (reader) (current-resource reader key))))

(defun map-base-originals (reader function)
  "Scan every validated record while the caller owns the database handle."
  (destructuring-bind (index count start end) (require-originals reader)
    (let ((expected start) (last nil))
      (dotimes (i count)
        (multiple-value-bind (key json offset next)
            (resource-at (database-stream reader) index count start end i)
          (unless (and (= expected offset) (or (null last) (string< last key)))
            (error "Invalid resource order or offset at entry ~D" i))
          (funcall function key (validate-original key json))
          (setf last key expected next)))
      (unless (= expected end) (error "Incomplete resource index"))
      count)))

(defun map-originals (reader function)
  (if (database-overlay reader)
      (merge-edits (overlay-records (database-overlay reader))
                   (lambda (emit) (map-base-originals reader emit)) function)
      (map-base-originals reader function)))

(defun export-resources (db out)
  "Write verified records in increasing key order. Returns the record count."
  (call-with-reader
   db (lambda (reader)
        (map-originals reader (lambda (key json) (declare (ignore key)) (write-line json out))))))

(defun snapshot-section (db position)
  (destructuring-bind (index count start end) (require-originals db)
    (cond ((<= position +header-width+) "header")
          ((< position start) "patient table")
          ((< position end) "resources")
          ((< position index) "postings")
          ((< position (+ index (* count +resource-entry-size+))) "resource index")
          (t "coding directory"))))

(defun compare-overlay (db rebuilt)
  "Check every logical patient and posting, including duplicate Coding rows."
  (with-database (other rebuilt)
    (unless (equalp (database-counts db) (database-counts other))
      (error "Rebuilt snapshot totals mismatch"))
    (maphash (lambda (id total)
               (unless (eql total (patient-total db id))
                 (error "Rebuilt patient totals differ for ~A" id)))
             (database-patients other))
    (let ((keys (make-hash-table :test 'equal)) (in (database-stream other)))
      (dolist (table (list (database-groups db) (overlay-groups (database-overlay db))
                           (database-groups other)))
        (loop for key being the hash-keys of table do (setf (gethash key keys) t)))
      (loop for key being the hash-keys of keys
            for group = (gethash key (database-groups other))
            for expected = (if group (posting-group-rows group) 0)
            for seen = 0 do
              (let ((original (gethash key (database-groups db)))
                    (edit (gethash key (overlay-groups (database-overlay db)))))
                (unless (= expected (+ (if original (posting-group-rows original) 0)
                                       (if edit (group-edit-adjustment edit) 0)))
                  (error "Rebuilt posting count differs for ~S" key)))
              (when group (file-position in (posting-group-start group)))
              (map-current-group db key
                                 (lambda (row)
                                   (unless (and (< seen expected) (equal row (read-line in)))
                                     (error "Rebuilt posting differs for ~S at ~D" key seen))
                                   (incf seen)))
              (unless (= seen expected) (error "Incomplete postings for ~S" key))))))

(defun compare-snapshot (db rebuilt)
  "Compare the file descriptor pinned by the handle with a complete rebuild."
  (when (database-overlay db) (return-from compare-snapshot (compare-overlay db rebuilt)))
  (with-open-file (other rebuilt :element-type '(unsigned-byte 8))
    (unless (= (file-length other) (file-length (database-stream db)))
      (error "Rebuilt snapshot size mismatch"))
    (let ((a (make-array 65536 :element-type '(unsigned-byte 8)))
          (b (make-array 65536 :element-type '(unsigned-byte 8))))
      (loop with offset = 0 for n = (read-sequence b other) while (plusp n) do
        (read-exactly (sb-sys:fd-stream-fd (database-stream db)) a offset n)
        (let ((where (mismatch a b :end1 n :end2 n)))
          (when where
            (error "Rebuilt snapshot differs in ~A at byte ~D"
                   (snapshot-section db (+ where offset)) (+ where offset))))
        (incf offset n)))))

(defun verify-database (db &key (scratch (uiop:temporary-directory)))
  "Check every original, reconstruct projections and compare the entire snapshot."
  (call-with-workspace
   (uiop:ensure-directory-pathname (native-path scratch))
   (lambda (work)
     (let* ((input (merge-pathnames "export.ndjson" work))
            (count (with-open-file (out input :direction :output :external-format :utf-8)
                     (export-resources db out))))
       (create-snapshot work (list (sb-ext:native-namestring input)) :retain t)
       (call-with-reader db (lambda (reader)
                              (compare-snapshot reader (merge-pathnames "snapshot" work))))
       count))))
