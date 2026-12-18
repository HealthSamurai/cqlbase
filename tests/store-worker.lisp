;; Pause a compactor for a concurrent writer, or die without stack unwinding.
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
      ((equal boundary "PAUSE-MERGE")
       (let ((*store-boundary-hook*
               (lambda (phase)
                 (when (eq phase :segments-synced)
                   (write-line "ready")
                   (finish-output)
                   (assert (equal (read-line) "publish"))))))
         (compact-segments path)
         (sb-ext:exit)))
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
