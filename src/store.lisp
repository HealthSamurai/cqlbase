(in-package #:cqlbase)

;; CQL1 always names a full snapshot. CQL2 names either a full base or the
;; newest immutable layer, whose first bytes are the previous frame. CQL3
;; uses generation names and an independently published segment checkpoint.
;; commits.wal holds one checkpoint and at most one following publication.
(defconstant +max-layers+ 64)
(defconstant +max-layer-bytes+ (* 16 1024 1024))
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

(defun segmented-frame-p (frame) (= #x334c5143 (little-endian frame 0 4)))
(defun incremental-frame-p (frame) (or (segmented-frame-p frame) (= #x324c5143 (little-endian frame 0 4))))
(defun frame-depth (frame) (if (incremental-frame-p frame) (ash (aref frame 31) -1) 0))
(defun frame-slot (frame)
  (if (incremental-frame-p frame) (logand 1 (aref frame 31)) (mod (frame-generation frame) 2)))

(defun layer-file (root depth)
  (merge-pathnames (format nil "layer-~2,'0D.bin" depth) root))

(defun run-file (root generation)
  (merge-pathnames (format nil "delta-~D.bin" generation) root))

(defun frame-file (root frame)
  (cond ((segmented-frame-p frame) (run-file root (frame-generation frame)))
        ((zerop (frame-depth frame)) (store-file root (frame-slot frame)))
        (t (layer-file root (frame-depth frame)))))

(defun store-frame (path generation identity &key slot (depth 0) segmented)
  (check-type generation (unsigned-byte 64))
  (let ((frame (make-array +frame-size+ :element-type '(unsigned-byte 8))))
    (multiple-value-bind (size checksum) (file-fingerprint path)
      (when slot
        (check-type size (unsigned-byte 56))
        (assert (and (<= 0 depth +max-layers+) (<= 0 slot 1))))
      (setf (little-endian frame 0 4) (cond (segmented #x334c5143) (slot #x324c5143) (t #x314c5143))
            (little-endian frame 4 4) +frame-size+
            (little-endian frame 8 8) generation
            (little-endian frame 16 8) identity
            (little-endian frame 24 8) (if slot (logior size (ash (+ slot (* 2 depth)) 56)) size)
            (little-endian frame 32 4) checksum
            (little-endian frame 36 4) (crc32 frame 36)
            (little-endian frame 40 8) #x213154494d4d4f43)) ; COMMIT1!
    frame))

(defun valid-frame-p (frame)
  (and (or (= #x314c5143 (little-endian frame 0 4))
                           (and (incremental-frame-p frame)
                                (if (segmented-frame-p frame) (zerop (frame-depth frame))
                                    (<= (frame-depth frame) +max-layers+))))
       (= +frame-size+ (little-endian frame 4 4))
       (= (crc32 frame 36) (little-endian frame 36 4))
       (= #x213154494d4d4f43 (little-endian frame 40 8))))

(defun read-store-log (root)
  "Return the newest committed frame and whether checkpointing is needed."
  (with-open-file (in (merge-pathnames "commits.wal" root) :element-type '(unsigned-byte 8))
    (let ((size (file-length in)) (last nil))
      (unless (<= +frame-size+ size (* 2 +frame-size+)) (error "Invalid WAL length ~D" size))
      ;; A short append cannot contain its final commit marker. Never skip a
      ;; corrupt complete record, even when a later record appears intact.
      (dotimes (i (floor size +frame-size+))
        (let ((frame (read-octets in (* i +frame-size+) +frame-size+)))
          (unless (and (valid-frame-p frame)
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

(defun clear-store-work (root &optional (name "staging"))
  (let ((path (merge-pathnames name root)))
    (when (probe-file path)
      (unless (sb-posix:s-isdir (sb-posix:stat-mode (sb-posix:lstat path)))
        (error "Expected a private staging directory"))
      (uiop:delete-directory-tree (uiop:ensure-directory-pathname path) :validate t))))

(defconstant +max-pending-layers+ (* 4 +max-layers+))
(defconstant +max-pending-bytes+ (* 4 +max-layer-bytes+))

(defun read-tail (root head &optional through)
  "Walk back to the exact covered frame. The base need not be read by a compactor."
  (let ((frame head) (layers nil) (total 0) (newest 0)
        (limit (if through +max-pending-layers+ +max-layers+)))
    (loop for n from 1
          until (if through (equalp frame through) (zerop (frame-depth frame))) do
      (unless (and (<= n limit) (or (segmented-frame-p frame) (plusp (frame-depth frame))))
        (error "Invalid layer chain at generation ~D" (frame-generation frame)))
      (with-open-file (in (frame-file root frame) :element-type '(unsigned-byte 8))
        (let ((size (file-length in)))
          ;; Back pressure checks the previous tail before admitting a whole
          ;; batch. The last batch can itself cross the byte threshold.
          (when (and through (= n 1)) (setf newest size))
          (unless (and (= size (little-endian frame 24 7))
                       (> size +frame-size+)
                       (<= (- (+ total size) newest) (if through +max-pending-bytes+ +max-layer-bytes+)))
            (error "Invalid layer length at generation ~D" (frame-generation frame)))
          (incf total size)
          (let* ((data (read-octets in 0 size)) (parent (subseq data 0 +frame-size+)))
            (unless (and (= (crc32 data size) (little-endian frame 32 4))
                         (valid-frame-p parent) (incremental-frame-p parent)
                         (= (frame-identity parent) (frame-identity frame))
                         (= (frame-slot parent) (frame-slot frame))
                         (or (segmented-frame-p frame)
                             (and (not (segmented-frame-p parent))
                                  (= (1+ (frame-depth parent)) (frame-depth frame))))
                         (= (1+ (frame-generation parent)) (frame-generation frame)))
              (error "Invalid layer checksum or parent at generation ~D" (frame-generation frame)))
            (push data layers)
            (setf frame parent)))))
    (values layers frame total)))

(defun check-base (root frame)
  (unless (equalp frame (store-frame (frame-file root frame) (frame-generation frame)
                                     (frame-identity frame)
                                     :slot (and (incremental-frame-p frame) (frame-slot frame))))
    (error "Snapshot checksum mismatch at generation ~D" (frame-generation frame))))

(defun reclaim-files (root frame)
  ;; A checkpoint rename must be durable before removing either the previous
  ;; base or any layers that it references. Open readers own a descriptor and
  ;; the decoded edits, so no pathname is required to finish their queries.
  (let ((obsolete (loop for i from (1+ (frame-depth frame)) to +max-layers+
                        for path = (layer-file root i) when (probe-file path) collect path)))
    (when (or obsolete (probe-file (store-file root (1+ (frame-slot frame)))))
      (sync-path root)
      (reclaim-previous root (frame-slot frame))
      (when obsolete
        (mapc #'delete-file obsolete)
        (store-boundary :layers-unlinked)
        (sync-path root)))))

(defgeneric recover-segments (root head))
(defgeneric restore-segments (reader checkpoint))
(defgeneric clean-segments (root head checkpoint))
(defgeneric schedule-compaction (root head bytes checkpoint))

(defun recover-store (root)
  "Hold the publication lock. Verify the successor before reclaiming a slot."
  (multiple-value-bind (frame dirty) (read-store-log root)
    (multiple-value-bind (layers base checkpoint)
        (if (segmented-frame-p frame) (recover-segments root frame)
            (multiple-value-bind (tail base) (read-tail root frame) (values tail base nil)))
      (check-base root base)
      (when dirty (write-checkpoint root frame))
      (if checkpoint (reclaim-previous root (frame-slot frame)) (reclaim-files root frame))
      (clean-segments root frame checkpoint)
      (clear-store-work root)
      (values frame layers checkpoint))))

(defun create-store (path inputs &key (incremental t))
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
                 (write-checkpoint root (store-frame target 0 identity :slot (when incremental 0)))
                 (sync-path parent))))))
    root))

(defgeneric restore-layer (reader data &optional start))

(defun existing-store-root (path)
  ;; Resolve alternate path spellings to the same entry in the local job table.
  (truename (uiop:ensure-directory-pathname (absolute-path path))))

(defun open-store (path)
  "Recover if necessary and pin the latest committed full snapshot."
  (let ((root (existing-store-root path)))
    (call-with-publication-lock
     root (lambda ()
            (multiple-value-bind (frame layers checkpoint) (recover-store root)
              (let ((reader (open-database (store-file root (frame-slot frame)))))
                (handler-case
                    (progn
                      (setf (database-generation reader) (frame-generation frame)
                            (database-frame reader) frame)
                      (when checkpoint (restore-segments reader checkpoint))
                      (dolist (data layers) (restore-layer reader data))
                      (when checkpoint
                        (schedule-compaction root frame (overlay-bytes (database-overlay reader)) checkpoint))
                      reader)
                  (error (cause) (close-database reader) (error cause)))))))))

(defmacro with-store ((name path) &body body)
  (let ((handle (gensym "STORE")))
    `(let ((,handle (open-store ,path)))
       (unwind-protect (let ((,name ,handle)) ,@body)
         (close-database ,handle)))))

(defun require-store-generation (reader frame)
  (unless (equalp (database-frame reader) frame) (error 'stale-snapshot))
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
                (multiple-value-bind (frame dirty) (read-store-log root)
                  (require-store-generation reader frame)
                  ;; The pinned reader verified this exact immutable chain on open.
                  (if (or dirty (not (incremental-frame-p frame)))
                      (recover-store root)
                      (clear-store-work root)))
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

(defun sync-candidate (temp)
  (store-boundary :candidate-built)
  (sync-path temp)
  (store-boundary :candidate-synced))

(defun publish-commit (root temp frame record-changes &key compact)
  "Publish a synced full snapshot or a single new layer. Hold the store lock."
  (let ((generation (frame-generation frame)))
    ;; Manual full replacement has synced the large file outside this lock.
    (unless compact (sync-candidate temp))
    (sb-posix:rename temp (frame-file root frame))
    (store-boundary :candidate-renamed)
    (sync-path root)
    (store-boundary :candidate-published)
    ;; Physical compaction preserves the logical generation and its feed.
    (unless compact
      (let ((slot (change-file root generation)))
        (when (probe-file slot) (delete-file slot) (sync-path root))
        (when record-changes (funcall record-changes root frame slot)))
      (append-publication root frame))
    (write-checkpoint root frame)
    (unless (or (segmented-frame-p frame) (plusp (frame-depth frame)))
      (reclaim-files root frame))))

(defun commit-store (reader work inputs prepare record-changes)
  "Legacy CQL1 writers still use the full replacement protocol."
  (let* ((root (store-root reader))
         (old (database-frame reader))
         (generation (1+ (database-generation reader)))
         (temp (build-snapshot work inputs t nil))
         (frame (store-frame temp generation (frame-identity old))))
    (when prepare (funcall prepare temp frame))
    (publish-commit root temp frame record-changes)))
