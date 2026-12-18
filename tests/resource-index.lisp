(in-package #:cqlbase)

;;; Run with (TEST-RESOURCE-INDEX work), where WORK is an existing directory
;;; pathname. The test removes the one file it creates there.

(defun resource-test-octets (text)
  (coerce (sb-ext:string-to-octets text :external-format :utf-8) 'octets))

(defun resource-test-write (path bytes)
  (with-open-file (out path :direction :output :if-exists :supersede
                            :element-type '(unsigned-byte 8))
    (write-sequence bytes out)))

(defun resource-test-entry (path offset key json)
  (with-open-file (out path :direction :output :if-exists :supersede
                            :element-type '(unsigned-byte 8))
    (write-resource-entry out offset key json))
  (with-open-file (in path :element-type '(unsigned-byte 8))
    (let ((bytes (make-array (file-length in) :element-type '(unsigned-byte 8))))
      (read-sequence bytes in)
      bytes)))

(defun resource-test-failure (label fragment function)
  "Require an error whose report contains FRAGMENT."
  (handler-case (funcall function)
    (error (cause)
      (assert (search fragment (princ-to-string cause)) ()
              "~A: expected ~S, got ~A" label fragment cause))
    (:no-error (&rest values)
      (error "~A: expected an error, got ~S" label values))))

(defun test-resource-index (work)
  (let* ((path (merge-pathnames "resource-index.test" (uiop:ensure-directory-pathname work)))
         ;; In key order, where each prefix precedes its extensions.
         (records '(("Observation/a" . "{\"id\":\"a\"}")
                    ("Observation/a-1" . "{ \"id\" :	\"a-1\" }") ; original whitespace
                    ("Observation/a.1" . "{\"id\":\"a.1\",\"n\":1.00}")
                    ("Observation/aa" . "{\"id\":\"aa\",\"note\":\"Zoë 東京 😀\"}")
                    ("Patient/A" . "{\"name\":\"Zoë 東京 😀\"}")
                    ("Patient/a" . "{\"name\":\"\\u0041\\/\"}")))
         (count (length records))
         (prefix (format nil "Header Ω~%"))
         (data (format nil "~:{~A~C~A~%~}"
                       (mapcar (lambda (r) (list (car r) #\Tab (cdr r))) records)))
         (data-start (length (resource-test-octets prefix)))
         (data-end (+ data-start (length (resource-test-octets data))))
         (head (resource-test-octets (concatenate 'string prefix data
                                                  (format nil "Unrelated postings é~%"))))
         (index-start (length head))
         (index-end (+ index-start (* count +resource-entry-size+)))
         (offsets (loop with offset = data-start
                        for (key . json) in records
                        collect offset
                        do (incf offset (+ 2 (length key)
                                           (length (resource-test-octets json)))))))
    (labels ((entry (offset key json) (resource-test-entry path offset key json))
             (call (bytes function)
               (resource-test-write path bytes)
               (with-open-file (db path :external-format :utf-8) (funcall function db)))
             (at (db ordinal) (resource-at db index-start count data-start data-end ordinal))
             (lookup (db key) (find-resource-json db index-start count data-start data-end key))
             (scan (db) (dotimes (i count) (at db i)))
             (rejects (label fragment bytes ordinal)
               (resource-test-failure label fragment
                                      (lambda () (call bytes (lambda (db) (at db ordinal)))))))
      (unwind-protect
           (let* ((index (apply #'concatenate 'octets
                                (mapcar (lambda (offset record)
                                          (entry offset (car record) (cdr record)))
                                        offsets records)))
                  (file (concatenate 'octets head index
                                     (resource-test-octets (format nil "Code directory~%")))))
             ;; The standard check value, then an entry packed and checksummed
             ;; with Python's struct and zlib.
             (assert (= #xCBF43926 (crc32 (resource-test-octets "123456789") 9)))
             (assert (equalp (entry #x0102030405060708 "Patient/A" "{\"name\":\"Zoë 東京 😀\"}")
                             #(#x08 #x07 #x06 #x05 #x04 #x03 #x02 #x01
                               #x1b 0 0 0 0 0 0 0  #x09 0 0 0
                               #xbd #xae #xd2 #x75  #x5c #x37 #x80 #xe5
                               #x1e #x4d #x29 #xa0)))
             (assert (= (length index) (* count +resource-entry-size+)))

             (call file
                   (lambda (db)
                     (read-char db)
                     (let ((position (file-position db)))
                       (loop for (key . json) in records
                             for (offset next) on offsets
                             for i from 0
                             do (assert (equal json (lookup db key)) () "Lookup of ~A" key)
                                (assert (equal (list key json offset (or next data-end))
                                               (multiple-value-list (at db i)))
                                        () "Record ~D" i))
                       ;; Before, between and after the stored keys.
                       (dolist (key '("Account/a" "Observation/" "Observation/a-" "Observation/a-11"
                                      "Observation/A" "Observation/aaa" "Patient/B" "Patient/aa"
                                      "Patient/é" "ZZZ/a"))
                         (assert (null (lookup db key)) () "Unexpected ~A" key))
                       (assert (= position (file-position db)))
                       (assert (char= #\e (read-char db))))
                     (dolist (i (list -1 count))
                       (resource-test-failure "Ordinal" "out of range" (lambda () (at db i))))
                     (assert (null (find-resource-json db index-start 0 data-start data-start
                                                       "Patient/A")))))

             ;; Changing any single octet of a record or an entry must fail a scan.
             (loop for (start end) in (list (list data-start data-end)
                                            (list index-start index-end)) do
               (loop for i from start below end do
                 (let ((bad (copy-seq file)))
                   (setf (aref bad i) (logxor 1 (aref bad i)))
                   (resource-test-failure (format nil "Octet ~D" i) ""
                                          (lambda () (call bad #'scan))))))
             (flet ((flip (i)
                      (let ((bad (copy-seq file)))
                        (setf (aref bad i) (logxor 1 (aref bad i)))
                        bad)))
               (rejects "Entry" "Checksum mismatch in resource index" (flip index-start) 0)
               (rejects "Key" "Checksum mismatch in resource key" (flip data-start) 0)
               (rejects "JSON" "Checksum mismatch in JSON" (flip (- data-end 2)) (1- count))
               (rejects "Tab" "Missing tab" (flip (+ data-start 13)) 0)
               (rejects "Newline" "Missing newline" (flip (1- data-end)) (1- count))
               ;; A lookup must report damage on its path, never a missing key.
               (resource-test-failure "Lookup" "Checksum mismatch in JSON"
                                      (lambda ()
                                        (call (flip (- data-end 2))
                                              (lambda (db) (lookup db "Patient/a"))))))

             ;; Entries with valid checksums can still carry impossible bounds.
             (loop for (field size value) in (list (list 0 8 0)
                                                   (list 0 8 data-end)
                                                   (list 0 8 (1- (expt 2 64)))
                                                   (list 8 8 0)
                                                   (list 8 8 (1- (expt 2 64)))
                                                   (list 16 4 2)
                                                   (list 16 4 (1- (expt 2 32))))
                   do (let ((bad (copy-seq file)) (entry (subseq index 32 64)))
                        (setf (little-endian entry field size) value
                              (little-endian entry 28 4) (crc32 entry 28))
                        (replace bad entry :start1 (+ index-start 32))
                        (rejects "Bounds" "out of bounds" bad 1)))

             (loop for end from 0 below index-end do
               (resource-test-failure "Truncation" "truncated"
                                      (lambda () (call (subseq file 0 end) #'scan))))

             (let ((id (make-string 64 :initial-element #\a))
                   (type (make-string 64 :initial-element #\T)))
               (assert (= 32 (length (entry 0 (format nil "~A/~A" type id) "{}"))))
               (dolist (key (list "Patient" "/a" "Patient/" "Patient/a/b" "Patient/é" "É/a"
                                  (format nil "Patient/~Aa" id) (format nil "T~A/~A" type id)))
                 (resource-test-failure key "Invalid" (lambda () (entry 0 key "{}")))))
             (dolist (json (list "" (format nil "{~%}")))
               (resource-test-failure "JSON line" "one non-empty line"
                                      (lambda () (entry 0 "Patient/a" json)))))
        (uiop:delete-file-if-exists path)))
    t))
