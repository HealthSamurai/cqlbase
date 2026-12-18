;; Append one synthetic posting and increment its patient's count atomically.
;; The caller supplies a private disposable copy of the experiment database.
(load "src/load.lisp")
(load "bench/rocks/store.lisp")
(in-package #:cqlbase)

(defun append-test (db reader writer plan id)
  (let* ((patient (concatenate 'string "P" id))
         (next (1+ (parse-integer (rock-get db reader patient))))
         (key (concatenate 'string (rock-prefix plan) id))
         (row (format nil "~A~Cprobe-~A~%" id #\Tab id))
         (batch (cffi:foreign-funcall "rocksdb_writebatch_create" :pointer)))
    (unwind-protect
         (progn
           (assert (null (rock-get db reader key)))
           (flet ((put (k v)
                    (cffi:foreign-funcall "rocksdb_writebatch_put" :pointer batch
                                          :string k :size (bytes k) :string v :size (bytes v) :void)))
             (put patient (write-to-string next))
             (put key row))
           (checked "rocksdb_write" :pointer db :pointer writer :pointer batch :void)
           next)
      (cffi:foreign-funcall "rocksdb_writebatch_destroy" :pointer batch :void))))

(defun now-ns ()
  (multiple-value-bind (sec ns) (sb-unix::clock-gettime 1) (+ (* sec 1000000000) ns)))

(destructuring-bind (path elm) (cdr sb-ext:*posix-argv*)
  (let ((absent (resolve-plan (read-elm elm) "InInitialPopulation"))
        (changed nil))
    (assert (equal (getf absent :code) "absent-synthetic-control"))
    (with-rocks path nil
      (lambda (db reader writer)
        (assert (zerop (length (rock-cohort db reader absent))))
        (cffi:foreign-funcall "rocksdb_writeoptions_set_sync" :pointer writer :uint8 1 :void)
        (let ((plan (list :operation :exists-observation :system "http://loinc.org" :code "17861-6")))
          (loop for id across (subseq (rock-cohort db reader plan) 0 31)
                for start = (now-ns)
                for total = (append-test db reader writer absent id)
                do (write-line (write-to-string (- (now-ns) start)))
                   (push (cons id total) changed)))))
    (with-rocks path nil
      (lambda (db reader writer)
        (declare (ignore writer))
        (assert (equal (mapcar #'car (reverse changed))
                       (coerce (rock-cohort db reader absent) 'list)))
        (loop for (id . total) in changed
              do (assert (= total (parse-integer (rock-get db reader (concatenate 'string "P" id)))))
                 (assert (rock-patient db reader absent id)))))))
