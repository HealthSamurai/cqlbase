(in-package #:cqlbase)

(defun call-with-workspace (directory function)
  "Keep staging files private and on the same filesystem as the target."
  (let* ((template (merge-pathnames ".cqlbase.XXXXXX" directory))
         (name (sb-posix:mkdtemp (sb-ext:native-namestring template)))
         (work (uiop:ensure-directory-pathname (native-path name))))
    (unwind-protect (funcall function work)
      (uiop:delete-directory-tree work :validate t :if-does-not-exist :ignore))))

(defun check-target (target)
  (let ((stat (handler-case (sb-posix:lstat target)
                (sb-posix:syscall-error (e)
                  (unless (= sb-posix:enoent (sb-posix:syscall-errno e)) (error e))))))
    (when stat
      (unless (sb-posix:s-isreg (sb-posix:stat-mode stat))
        (error "Refusing to replace a non-file or symbolic link: ~A" target))
      (when (plusp (sb-posix:stat-size stat))
        (with-open-file (in target :external-format :utf-8)
          (handler-case (read-header in)
            (error () (error "Refusing to replace a non-snapshot: ~A" target))))))))

(define-condition stale-snapshot (error) ()
  (:report (lambda (c out)
             (declare (ignore c))
             (write-string "Database changed. Reopen it and re-evaluate the batch." out))))

;; Linux flock locks an open file description. The directory survives renames
;; of the snapshot and the kernel releases the lock on close or process exit.
(sb-alien:define-alien-routine ("flock" file-lock) sb-alien:int
  (fd sb-alien:int) (operation sb-alien:int))

(defun call-with-publication-lock (directory function)
  "Serialize publication and recovery using a directory descriptor."
  (let ((fd (sb-posix:open directory (logior sb-posix:o-rdonly sb-posix:o-directory))))
    (unwind-protect
         (progn
           ;; LOCK_EX on Linux. Interrupted lock attempts can be retried.
           (loop until (zerop (file-lock fd 2))
                 unless (= (sb-alien:get-errno) sb-unix:eintr) do
                   (error "Cannot lock database directory: ~A" (sb-int:strerror (sb-alien:get-errno))))
           (funcall function))
      (sb-posix:close fd))))

(defun check-generation (target db)
  ;; The old inode cannot be reused while the base handle remains open.
  (let ((base (sb-posix:fstat (sb-sys:fd-stream-fd (database-stream db))))
        (current (handler-case (sb-posix:lstat target)
                   (sb-posix:syscall-error (e)
                     (if (= sb-posix:enoent (sb-posix:syscall-errno e))
                         (error 'stale-snapshot)
                         (error e))))))
    (unless (and (= (sb-posix:stat-dev current) (sb-posix:stat-dev base))
                 (= (sb-posix:stat-ino current) (sb-posix:stat-ino base)))
      (error 'stale-snapshot))))

(defun build-snapshot (work inputs retain prepare)
  (let ((counts (create-snapshot work inputs :retain retain))
        (temp (merge-pathnames "snapshot" work)))
    (sb-posix:chmod temp #o600)
    ;; Validate dependent views on the complete candidate before making it visible.
    (when prepare (funcall prepare temp))
    (values temp counts)))

(defun publish-snapshot (target work inputs retain &optional basis prepare)
  (multiple-value-bind (temp counts) (build-snapshot work inputs retain prepare)
    (call-with-publication-lock
     (uiop:pathname-directory-pathname target)
     (lambda ()
       (if basis (check-generation target basis) (check-target target))
       (sb-posix:rename temp target)))
    counts))

(defun import-database (path inputs &key retain)
  "Build a complete database, then replace the name unconditionally."
  (unless (and (listp inputs) inputs) (error "Supply at least one NDJSON input"))
  (let ((target (absolute-path path)))
    (check-target target)
    (call-with-workspace
     (uiop:pathname-directory-pathname target)
     (lambda (work)
       (publish-snapshot target work
                         (mapcar (lambda (p) (sb-ext:native-namestring (native-path p))) inputs)
                         retain)))))
