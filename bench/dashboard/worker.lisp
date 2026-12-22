;; Compile one worker per store. Only the RocksDB control needs CFFI.
(load "src/load.lisp")
(in-package #:cqlbase)
(when (third sb-ext:*posix-argv*) (load "research/rocks/store.lisp"))

(defun clock-ns ()
  (multiple-value-bind (sec ns) (sb-unix::clock-gettime 1) (+ (* sec 1000000000) ns)))

(defun run-queries (rounds files execute)
  (let ((queries (loop for f in files collect (prepare-query f "InInitialPopulation"))))
    (loop repeat (parse-integer rounds) do
      (dolist (query queries)
        (let* ((start (clock-ns))
               (ids (funcall execute query))
               (ns (- (clock-ns) start)))
          (format t "[~D," ns)
          (yason:encode ids)
          (write-line "]"))))))

(defun file-main ()
  (destructuring-bind (path rounds &rest files) (cdr sb-ext:*posix-argv*)
    (with-database (db path)
      (run-queries rounds files (lambda (query) (execute-query db query))))))

(defun rocks-main ()
  (destructuring-bind (path rounds &rest files) (cdr sb-ext:*posix-argv*)
    (with-rocks path nil
      (lambda (db reader writer)
        (declare (ignore writer))
        (run-queries rounds files
                     (lambda (query) (rock-cohort db reader (prepared-query-plan query))))))))

(sb-ext:save-lisp-and-die (second sb-ext:*posix-argv*) :executable t
                           :toplevel (if (third sb-ext:*posix-argv*) #'rocks-main #'file-main)
                           :save-runtime-options t)
