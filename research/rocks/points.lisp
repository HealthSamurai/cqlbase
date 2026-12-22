;; Outside the timers, compare every point result to the verified file cohorts.
(load "src/load.lisp")
(load "research/rocks/store.lisp")
(in-package #:cqlbase)

(destructuring-bind (snapshot path &rest sources) (cdr sb-ext:*posix-argv*)
  (with-open-file (source snapshot :external-format :utf-8)
    (let ((people (observation-counts source)))
      (with-rocks path nil
        (lambda (db reader writer)
          (declare (ignore writer))
          (dolist (file sources)
            (let* ((plan (resolve-plan (read-elm file) "InInitialPopulation"))
                   (matches (make-hash-table :test 'equal)))
              (loop for id across (cohort source plan) do (setf (gethash id matches) t))
              (loop for id being the hash-keys of people
                    unless (eq (gethash id matches) (rock-patient db reader plan id))
                      do (error "Point lookup disagrees with cohort for ~A" file))
              (format t "~A ~D patients, ~D hits~%" (pathname-name file)
                      (hash-table-count people) (hash-table-count matches)))))))))
