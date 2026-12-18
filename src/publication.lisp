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

(defun import-database (path inputs &key retain)
  "Build a complete database, then replace the name atomically. Single writer."
  (unless (and (listp inputs) inputs) (error "Supply at least one NDJSON input"))
  (let* ((target (uiop:ensure-absolute-pathname (native-path path) (uiop:getcwd)))
         (directory (uiop:pathname-directory-pathname target)))
    (check-target target)
    (call-with-workspace
     directory
     (lambda (work)
       (let ((counts (create-snapshot work
                                      (mapcar (lambda (p) (sb-ext:native-namestring (native-path p))) inputs)
                                      :retain retain))
             (temp (merge-pathnames "snapshot" work)))
         (sb-posix:chmod temp #o600)
         (check-target target)
         (sb-posix:rename temp target)
         counts)))))
