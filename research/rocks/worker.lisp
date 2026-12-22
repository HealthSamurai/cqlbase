;; Build a separate executable per backend so the file reader never loads RocksDB.
(load "src/load.lisp")
(in-package #:cqlbase)

(defun clock-ns ()
  (multiple-value-bind (sec ns) (sb-unix::clock-gettime 1)
    (+ (* sec 1000000000) ns)))

(defun samples (plans lookup point)
  (loop repeat 9 do
    (dolist (plan plans)
      (let* ((start (clock-ns)) (ids (funcall lookup plan)) (ns (- (clock-ns) start)))
        (format t "[~D," ns)
        (yason:encode ids)
        (write-line "]"))))
  ;; Repeated reads on one known patient. Use both a hit and an absent code.
  (let ((id (aref (funcall lookup (first plans)) 0)))
    (dolist (plan (list (first plans) (fourth plans)))
      (loop repeat 31 do
        (let* ((start (clock-ns)) (value (funcall point plan id)) (ns (- (clock-ns) start)))
          (assert (eq value (eq plan (first plans))))
          (format t "[~D,~A]~%" ns (if value "true" "false")))))))

(defun run-queries (run)
  (destructuring-bind (db &rest sources) (cdr sb-ext:*posix-argv*)
    (let ((plans (loop for path in sources collect (resolve-plan (read-elm path) "InInitialPopulation"))))
      (funcall run db plans))))

(defun snapshot-worker ()
  (run-queries
   (lambda (path plans)
     (with-open-file (db path :external-format :utf-8)
       (samples plans (lambda (plan) (cohort db plan))
                (lambda (plan id) (evaluate-patient db plan id)))))))

(when (third sb-ext:*posix-argv*) (load "research/rocks/store.lisp"))
(defun rocks-worker ()
  (run-queries
   (lambda (path plans)
     (with-rocks path nil
       (lambda (db reader writer)
         (declare (ignore writer))
         (samples plans (lambda (plan) (rock-cohort db reader plan))
                  (lambda (plan id) (rock-patient db reader plan id))))))))

(sb-ext:save-lisp-and-die (second sb-ext:*posix-argv*) :executable t
                           :toplevel (if (third sb-ext:*posix-argv*) #'rocks-worker #'snapshot-worker)
                           :save-runtime-options t)
