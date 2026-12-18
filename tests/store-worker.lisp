;; Kill the writer without stack unwinding, stream cleanup or Lisp exit hooks.
(load "src/load.lisp")
(in-package #:cqlbase)

(destructuring-bind (script path boundary) sb-ext:*posix-argv*
  (declare (ignore script))
  (let ((*store-boundary-hook*
          (lambda (name)
            (when (string= name boundary)
              (sb-posix:kill (sb-posix:getpid) sb-posix:sigkill)))))
    (if (search "VIEWS-" boundary)
        (with-live-database (live path :durable t)
          (materialize-cql live "new" (read-source "tests/clinical/Counts.cql") "CalciumCount"))
        (with-live-database (db path :durable t)
          (apply-batch db (list (delete-resource "Observation/a1")
                                (delete-resource "Observation/a2"))))))
  (error "Unreached store boundary ~A" boundary))
