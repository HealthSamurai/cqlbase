;; Append one synthetic posting and increment its patient's count atomically.
;; The caller supplies a private disposable copy of the experiment database.
(load "src/load.lisp")
(load "research/rocks/store.lisp")
(in-package #:cqlbase)

(load "research/rocks/batch.lisp")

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
