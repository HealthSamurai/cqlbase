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

(defun get-resource (db key)
  "Return the exact NDJSON text for Type/id or NIL for an absent key."
  (check-resource-key key)
  (call-with-reader
   db (lambda (reader)
        (let ((json (apply #'find-resource-json (database-stream reader)
                           (append (require-originals reader) (list key)))))
          (when json (validate-original key json))))))

(defun map-originals (reader function)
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

(defun compare-snapshot (db rebuilt)
  "Compare the file descriptor pinned by the handle with a complete rebuild."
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
