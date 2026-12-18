(in-package #:cqlbase)

;; The redo record references an immutable full after-image. Its application
;; does not depend on the original input, Lisp code or order of changes.
;; commits.wal holds one checkpoint and at most one following publication.
(defconstant +frame-size+ 48)
(defvar *store-boundary-hook* nil)

(defun store-boundary (name)
  (when *store-boundary-hook* (funcall *store-boundary-hook* name)))

(defun store-root (reader)
  (uiop:pathname-directory-pathname (database-path reader)))

(defun store-file (root generation)
  (merge-pathnames (if (oddp generation) "state-1.db" "state-0.db") root))

(defun sync-path (path)
  (let ((fd (sb-posix:open path sb-posix:o-rdonly)))
    (unwind-protect (sb-posix:fsync fd) (sb-posix:close fd))))

(defun file-fingerprint (path)
  (with-open-file (in path :element-type '(unsigned-byte 8))
    (let ((buffer (make-array 65536 :element-type '(unsigned-byte 8)))
          (crc #xffffffff))
      (loop for n = (read-sequence buffer in) while (plusp n)
            do (setf crc (extend-crc crc buffer n)))
      (values (file-length in) (logxor crc #xffffffff)))))

(defun frame-generation (frame) (little-endian frame 8 8))
(defun frame-identity (frame) (little-endian frame 16 8))

(defun store-frame (path generation identity)
  (check-type generation (unsigned-byte 64))
  (let ((frame (make-array +frame-size+ :element-type '(unsigned-byte 8))))
    (multiple-value-bind (size checksum) (file-fingerprint path)
      (setf (little-endian frame 0 4) #x314c5143 ; CQL1
            (little-endian frame 4 4) +frame-size+
            (little-endian frame 8 8) generation
            (little-endian frame 16 8) identity
            (little-endian frame 24 8) size
            (little-endian frame 32 4) checksum
            (little-endian frame 36 4) (crc32 frame 36)
            (little-endian frame 40 8) #x213154494d4d4f43)) ; COMMIT1!
    frame))

(defun read-store-log (root)
  "Return the newest committed frame and whether checkpointing is needed."
  (with-open-file (in (merge-pathnames "commits.wal" root) :element-type '(unsigned-byte 8))
    (let ((size (file-length in)) (last nil))
      (unless (<= +frame-size+ size (* 2 +frame-size+)) (error "Invalid WAL length ~D" size))
      ;; A short append cannot contain its final commit marker. Never skip a
      ;; corrupt complete record, even when a later record appears intact.
      (dotimes (i (floor size +frame-size+))
        (let ((frame (read-octets in (* i +frame-size+) +frame-size+)))
          (unless (and (= #x314c5143 (little-endian frame 0 4))
                       (= +frame-size+ (little-endian frame 4 4))
                       (= (crc32 frame 36) (little-endian frame 36 4))
                       (= #x213154494d4d4f43 (little-endian frame 40 8))
                       (or (null last)
                           (and (= (frame-identity last) (frame-identity frame))
                                (= (1+ (frame-generation last)) (frame-generation frame)))))
            (error "Invalid WAL frame ~D" i))
          (setf last frame)))
      (values last (> size +frame-size+)))))

(defun write-checkpoint (root frame)
  (let ((temp (merge-pathnames "checkpoint.tmp" root)))
    (when (probe-file temp) (delete-file temp))
    (with-open-file (out temp :direction :output :if-exists :error :element-type '(unsigned-byte 8))
      (sb-posix:fchmod (sb-sys:fd-stream-fd out) #o600)
      (write-sequence frame out)
      (finish-output out)
      (sb-posix:fsync (sb-sys:fd-stream-fd out)))
    (store-boundary :checkpoint-synced)
    (sb-posix:rename temp (merge-pathnames "commits.wal" root))
    (store-boundary :checkpoint-renamed)
    (sync-path root)
    (store-boundary :checkpoint-published)))

(defun append-publication (root frame)
  (with-open-file (out (merge-pathnames "commits.wal" root) :direction :output
                       :if-exists :append :if-does-not-exist :error :element-type '(unsigned-byte 8))
    (unless (= +frame-size+ (file-length out)) (error "Expected a checkpoint before append"))
    (write-sequence frame out :end 40)
    (finish-output out)
    (store-boundary :body-written)
    (sb-posix:fsync (sb-sys:fd-stream-fd out))
    (store-boundary :body-synced)
    (write-sequence frame out :start 40)
    (finish-output out)
    (store-boundary :marker-written)
    (sb-posix:fsync (sb-sys:fd-stream-fd out))
    (store-boundary :commit-synced)))

(defun reclaim-previous (root generation)
  (let ((old (store-file root (1+ generation))))
    (when (probe-file old)
      (delete-file old)
      (store-boundary :previous-unlinked)
      (sync-path root)
      (store-boundary :reclaimed))))

(defun clear-store-work (root)
  (let ((path (merge-pathnames "staging" root)))
    (when (probe-file path)
      (unless (sb-posix:s-isdir (sb-posix:stat-mode (sb-posix:lstat path)))
        (error "Expected a private staging directory"))
      (uiop:delete-directory-tree (uiop:ensure-directory-pathname path) :validate t))))

(defun recover-store (root)
  "Hold the publication lock. Verify the successor before reclaiming a slot."
  (multiple-value-bind (frame dirty) (read-store-log root)
    (let* ((generation (frame-generation frame))
           (path (store-file root generation)))
      (unless (equalp frame (store-frame path generation (frame-identity frame)))
        (error "Snapshot checksum mismatch at generation ~D" generation))
      (when dirty (write-checkpoint root frame))
      ;; A previous process may have died between checkpoint rename and fsync.
      (when (probe-file (store-file root (1+ generation)))
        (sync-path root)
        (reclaim-previous root generation))
      (clear-store-work root)
      frame)))

(defun create-store (path inputs)
  "Initialize a new durable directory from NDJSON. The destination must be absent."
  (unless (and (listp inputs) inputs) (error "Supply at least one NDJSON input"))
  (let* ((root (uiop:ensure-directory-pathname (absolute-path path)))
         (parent (uiop:pathname-parent-directory-pathname root))
         (target (store-file root 0))
         (identity (with-open-file (in "/dev/urandom" :element-type '(unsigned-byte 8))
                     (let ((bytes (make-array 8 :element-type '(unsigned-byte 8))))
                       (assert (= 8 (read-sequence bytes in)))
                       (little-endian bytes 0 8)))))
    (call-with-workspace
     parent
     (lambda (work)
       (let* ((files (mapcar (lambda (p) (sb-ext:native-namestring (native-path p))) inputs))
              (temp (build-snapshot work files t nil)))
         (sb-posix:mkdir root #o700)
         (call-with-publication-lock
          root (lambda ()
                 (sync-path temp)
                 (sb-posix:rename temp target)
                 (sync-path root)
                 (write-checkpoint root (store-frame target 0 identity))
                 (sync-path parent))))))
    root))

(defun open-store (path)
  "Recover if necessary and pin the latest committed full snapshot."
  (let ((root (uiop:ensure-directory-pathname (absolute-path path))))
    (call-with-publication-lock
     root (lambda ()
            (let* ((generation (frame-generation (recover-store root)))
                   (reader (open-database (store-file root generation))))
              (setf (database-generation reader) generation)
              reader)))))

(defmacro with-store ((name path) &body body)
  (let ((handle (gensym "STORE")))
    `(let ((,handle (open-store ,path)))
       (unwind-protect (let ((,name ,handle)) ,@body)
         (close-database ,handle)))))

(defun require-store-generation (reader frame)
  (unless (= (database-generation reader) (frame-generation frame)) (error 'stale-snapshot))
  (check-generation (database-path reader) reader))

(defun check-current-snapshot (reader)
  (if (database-generation reader)
      (let ((root (store-root reader)))
        (call-with-publication-lock
         root (lambda () (require-store-generation reader (read-store-log root)))))
      (check-generation (database-path reader) reader)))

(defun call-with-batch-workspace (reader function)
  (let ((root (store-root reader)))
    (if (database-generation reader)
        (call-with-publication-lock
         root (lambda ()
                (require-store-generation reader (recover-store root))
                (let ((work (merge-pathnames "staging/" root)))
                  (sb-posix:mkdir work #o700)
                  (unwind-protect (funcall function work)
                    (clear-store-work root)))))
        (progn
          (check-generation (database-path reader) reader)
          (call-with-workspace root function)))))

;; One extra slot keeps an uncommitted candidate outside the retention window.
(defconstant +change-retention+ 32)
(defun change-file (root generation)
  (merge-pathnames (format nil "changes-~2,'0D.bin" (mod generation (1+ +change-retention+))) root))

(defun commit-store (reader work inputs prepare record-changes)
  "The caller holds the store lock from recovery through publication."
  (let* ((root (store-root reader))
         (generation (1+ (database-generation reader)))
         (target (store-file root generation))
         (temp (build-snapshot work inputs t prepare))
         (frame (store-frame temp generation (frame-identity (read-store-log root)))))
    (store-boundary :candidate-built)
    (sync-path temp)
    (store-boundary :candidate-synced)
    (sb-posix:rename temp target)
    (store-boundary :candidate-renamed)
    (sync-path root)
    (store-boundary :candidate-published)
    ;; A crashed attempt may have staged another feed for this generation.
    ;; Even plain store writers must invalidate it before a retry commits.
    (let ((slot (change-file root generation)))
      (when (probe-file slot) (delete-file slot) (sync-path root))
      (when record-changes (funcall record-changes root frame slot)))
    (append-publication root frame)
    (write-checkpoint root frame)
    (reclaim-previous root generation)))
