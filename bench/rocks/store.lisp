;; Only loaded by the storage experiment. Nothing in src/ depends on RocksDB.
(in-package #:cqlbase)
(asdf:load-system :cffi)
(cffi:load-foreign-library "librocksdb.so")

;; The RocksDB C API appends char** errptr to fallible calls.
(defmacro checked (name &rest args)
  (let ((err (gensym)) (message (gensym)))
    `(cffi:with-foreign-object (,err :pointer)
       (setf (cffi:mem-ref ,err :pointer) (cffi:null-pointer))
       (prog1 (cffi:foreign-funcall ,name ,@(butlast args) :pointer ,err ,(car (last args)))
         (let ((,message (cffi:mem-ref ,err :pointer)))
           (unless (cffi:null-pointer-p ,message)
             (unwind-protect (error "~A: ~A" ,name (cffi:foreign-string-to-lisp ,message))
               (cffi:foreign-funcall "rocksdb_free" :pointer ,message :void))))))))

(defun with-rocks (path create callback)
  (let ((options (cffi:foreign-funcall "rocksdb_options_create" :pointer))
        (reader (cffi:foreign-funcall "rocksdb_readoptions_create" :pointer))
        (writer (cffi:foreign-funcall "rocksdb_writeoptions_create" :pointer))
        (db nil))
    (unwind-protect
         (progn
           (when create
             (when (eq create :raw)
               (cffi:foreign-funcall "rocksdb_options_set_compression" :pointer options :int 0 :void))
             (cffi:foreign-funcall "rocksdb_options_set_create_if_missing" :pointer options :uint8 1 :void)
             (cffi:foreign-funcall "rocksdb_options_set_error_if_exists" :pointer options :uint8 1 :void))
           (setf db (checked "rocksdb_open" :pointer options :string path :pointer))
           (funcall callback db reader writer))
      (when db (cffi:foreign-funcall "rocksdb_close" :pointer db :void))
      (cffi:foreign-funcall "rocksdb_writeoptions_destroy" :pointer writer :void)
      (cffi:foreign-funcall "rocksdb_readoptions_destroy" :pointer reader :void)
      (cffi:foreign-funcall "rocksdb_options_destroy" :pointer options :void))))

(defun bytes (text)
  (length (sb-ext:string-to-octets text :external-format :utf-8)))

(defun rock-put (db writer key value)
  (checked "rocksdb_put" :pointer db :pointer writer :string key :size (bytes key)
           :string value :size (bytes value) :void))

(defun rock-get (db reader key &optional consume)
  (cffi:with-foreign-object (size :size)
    (let ((p (checked "rocksdb_get" :pointer db :pointer reader :string key :size (bytes key)
                      :pointer size :pointer)))
      (unless (cffi:null-pointer-p p)
        (unwind-protect (let ((n (cffi:mem-ref size :size)))
                          (if consume (funcall consume p n)
                              (cffi:foreign-string-to-lisp p :count n)))
          (cffi:foreign-funcall "rocksdb_free" :pointer p :void))))))

(defun project-snapshot (input emit)
  "Group the existing v2 event rows by directory key and patient."
  (with-open-file (stream input :external-format :utf-8)
    (multiple-value-bind (directory counts) (read-header stream)
      (assert (= 2 (totals-version counts)))
      (patient-rows stream counts
                    (lambda (id n) (funcall emit (concatenate 'string "P" id) (write-to-string n))))
      (file-position stream directory)
      (let ((groups (loop for line = (read-line stream nil) while line
                          collect (uiop:split-string line :separator '(#\Tab))))
            (runs 0))
        (loop for (type-system code offset count) in groups do
          (file-position stream (parse-integer offset))
          (let ((prefix (format nil "~A~C~A~C" type-system #\Tab code #\Tab))
                (out (make-string-output-stream)) (previous nil))
            (flet ((flush-run ()
                     (when previous
                       (incf runs)
                       (funcall emit (concatenate 'string prefix previous)
                                (get-output-stream-string out)))))
              (loop repeat (parse-integer count) for line = (read-line stream)
                    for patient = (subseq line 0 (position #\Tab line)) do
                      (unless (equal previous patient) (flush-run) (setf previous patient))
                      (write-line line out))
              (flush-run))))
        (format *error-output* "~D groups, ~D patient runs~%" (length groups) runs)))))

(defun rock-load (input db writer)
  (project-snapshot input (lambda (key value) (rock-put db writer key value)))
  (let ((flush (cffi:foreign-funcall "rocksdb_flushoptions_create" :pointer)))
    (unwind-protect
         (progn (cffi:foreign-funcall "rocksdb_flushoptions_set_wait" :pointer flush :uint8 1 :void)
                (checked "rocksdb_flush" :pointer db :pointer flush :void))
      (cffi:foreign-funcall "rocksdb_flushoptions_destroy" :pointer flush :void))))

(defun rock-prefix (plan)
  (assert (eq (getf plan :operation) :exists-observation))
  (format nil "X~A~C~A~C" (getf plan :system) #\Tab (getf plan :code) #\Tab))

(defun matches-run (filter data size)
  ;; Copy the borrowed RocksDB value once. Give the same v2 row bytes to
  ;; the file evaluator without decoding unused fields or re-encoding JSON.
  (declare (type fixnum size) (optimize (speed 3)))
  (let ((rows (make-array size :element-type '(unsigned-byte 8))))
    (sb-sys:with-pinned-objects (rows)
      (cffi:foreign-funcall "memcpy" :pointer (sb-sys:vector-sap rows)
                            :pointer data :size size :pointer))
    (loop for start = 0 then (1+ end) while (< start size)
          for end = (or (position 10 rows :start start) (error "Incomplete event row"))
          for tab = (or (position 9 rows :start start :end end) (error "Missing event ID"))
          thereis (eq t (event-test-at filter rows tab end)))))

(defun rock-patient (db reader plan id)
  (unless (rock-get db reader (concatenate 'string "P" id)) (error "Unknown patient"))
  (let ((filter (getf plan :where)))
    (rock-get db reader (concatenate 'string (rock-prefix plan) id)
              (lambda (p n) (or (null filter) (matches-run filter p n))))))

(defun rock-cohort (db reader plan)
  (let* ((prefix (rock-prefix plan)) (width (bytes prefix))
         (filter (getf plan :where)) (ids nil)
         (it (cffi:foreign-funcall "rocksdb_create_iterator" :pointer db :pointer reader :pointer)))
    (unwind-protect
         (cffi:with-foreign-string (key prefix)
           (cffi:with-foreign-object (size :size)
             (cffi:foreign-funcall "rocksdb_iter_seek" :pointer it :pointer key :size width :void)
             (loop while (plusp (cffi:foreign-funcall "rocksdb_iter_valid" :pointer it :uint8))
                   for p = (cffi:foreign-funcall "rocksdb_iter_key" :pointer it :pointer size :pointer)
                   for n = (cffi:mem-ref size :size)
                   while (and (> n width)
                              (zerop (cffi:foreign-funcall "memcmp" :pointer p :pointer key
                                                           :size width :int)))
                   do (when (or (null filter)
                                (let ((v (cffi:foreign-funcall "rocksdb_iter_value" :pointer it
                                                               :pointer size :pointer)))
                                  (matches-run filter v (cffi:mem-ref size :size))))
                        (push (cffi:foreign-string-to-lisp (cffi:inc-pointer p width)
                                                          :count (- n width)) ids))
                      (cffi:foreign-funcall "rocksdb_iter_next" :pointer it :void))
             (checked "rocksdb_iter_get_error" :pointer it :void)
             (coerce (nreverse ids) 'vector)))
      (cffi:foreign-funcall "rocksdb_iter_destroy" :pointer it :void))))
