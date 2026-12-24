;; Use the console's actual histogram, including the zero bin.
(require :asdf)
(asdf:load-system :hunchentoot)
(asdf:load-system :cl-ppcre)
(load "src/load.lisp")
(defpackage #:cqlbase-console
  (:use #:cl)
  (:local-nicknames (#:ht #:hunchentoot) (#:engine #:cqlbase)))
(in-package #:cqlbase-console)
(load "web/query.lisp")

(defun clock-ns ()
  (multiple-value-bind (sec ns) (sb-unix::clock-gettime 1) (+ (* sec 1000000000) ns)))

(defun emit (start result)
  (yason:encode (vector (- (clock-ns) start) result))
  (terpri))

(destructuring-bind (path rounds) (cdr sb-ext:*posix-argv*)
  (engine:with-database (db path)
    (let* ((ids (engine:prepare-query "web/examples/weight.cql" "Result"))
           (dist (engine:prepare-query "web/examples/distribution.cql" "Result"))
           (read (engine::selection-plan (engine::prepared-query-expression dist))))
      (engine:explain-query db dist)
      (loop repeat (parse-integer rounds) do
        (emit (clock-ns) (engine:execute-query db ids))
        (let ((start (clock-ns)))
          (multiple-value-bind (matches bins events)
              (engine::call-with-reader db (lambda (reader) (population-distribution reader read)))
            (emit start (vector matches events bins))))))))
