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
