;; Kill the writer without stack unwinding, stream cleanup or Lisp exit hooks.
(load "src/load.lisp")
(in-package #:cqlbase)

(destructuring-bind (script path boundary) sb-ext:*posix-argv*
  (declare (ignore script))
  (let* ((compact (uiop:string-prefix-p "COMPACT-" boundary))
         (*store-boundary-hook*
           (lambda (name)
             (when (string= name boundary :start2 (if compact 8 0))
               (sb-posix:kill (sb-posix:getpid) sb-posix:sigkill)))))
    (cond
      (compact (compact-store path))
      ((search "SEGMENTS-" boundary) (compact-segments path))
      ((search "VIEWS-" boundary)
       (with-live-database (live path :durable t)
         (materialize-cql live "new" (read-source "tests/clinical/Counts.cql") "CalciumCount")))
      (t
       (with-live-database (db path :durable t)
         (apply-batch db (list (delete-resource "Observation/a1")
                               (delete-resource "Observation/a2")))))))
  (error "Unreached store boundary ~A" boundary))
