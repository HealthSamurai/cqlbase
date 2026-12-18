;; A separate process for the generation and writer-lock tests.
(load "src/load.lisp")
(in-package #:cqlbase)

(destructuring-bind (path id) (rest sb-ext:*posix-argv*)
  (if (equal id "abort")
      (call-with-publication-lock
       (uiop:pathname-directory-pathname (absolute-path path))
       (lambda () (sb-ext:exit :code 17 :abort t)))
      (with-database (db path)
        (write-line "ready")
        (finish-output)
        (assert (equal "commit" (read-line)))
        (handler-case
            (progn
              (apply-batch db (list (delete-resource id)))
              (write-line "committed"))
          (stale-snapshot () (write-line "stale"))))))
