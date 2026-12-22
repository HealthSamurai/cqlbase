(in-package #:cqlbase)

;; The maintenance lock excludes other compactors, never writers. Recovery
;; holds the publication lock and may only try this lock without waiting.
(defun with-maintenance-lock (root function &key try)
  (let ((fd (sb-posix:open (merge-pathnames "segments.lock" root)
                           (logior sb-posix:o-rdwr sb-posix:o-creat) #o600)))
    (unwind-protect
         (progn
           ;; Linux LOCK_EX, optionally combined with LOCK_NB.
           (loop until (zerop (file-lock fd (if try 6 2)))
                 for code = (sb-alien:get-errno)
                 do (cond ((= code sb-unix:eintr))
                          ((and try (= code sb-posix:eagain)) (return-from with-maintenance-lock nil))
                          (t (error "Maintenance lock failed: ~A" (sb-int:strerror code)))))
           (funcall function))
      (sb-posix:close fd))))

(defun active-index-files (root index)
  (loop for item across (segment-index-files index) for i from 0
        when item collect (segment-file root i item)))

(defun pending-count (head index)
  (- (frame-generation head) (frame-generation (segment-index-through index))))

(defun sweep-segments (root head index)
  ;; Called with both locks. A crash may have left orphan candidates, an
  ;; obsolete prefix, or a full checkpoint that supersedes the whole index.
  (let* ((through (and index (segment-index-through index)))
         (in-use (when index (mapcar #'file-namestring (active-index-files root index))))
         (unused nil))
    (when index
      (loop for gen from (1+ (frame-generation through)) to (frame-generation head)
            do (push (file-namestring (run-file root gen)) in-use)))
    (dolist (path (uiop:directory-files root "*.bin"))
      (let ((name (file-namestring path)))
        (when (and (or (uiop:string-prefix-p "delta-" name)
                       (uiop:string-prefix-p "segment-" name)
                       (and through (segmented-frame-p through) (uiop:string-prefix-p "layer-" name)))
                   (not (member name in-use :test #'equal)))
          (push path unused))))
    (when (or unused (null index))
      ;; Confirm the surviving checkpoint's rename before deleting old files.
      (sync-path root)
      (mapc #'delete-file unused)
      (unless index
        (when (probe-file (segment-index-file root))
          (delete-file (segment-index-file root))
          (store-boundary :layers-unlinked)))
      (sync-path root))
    (clear-store-work root "compacting")))

(defmethod clean-segments (root head checkpoint)
  (when (or checkpoint (probe-file (segment-index-file root))
            (probe-file (merge-pathnames "compacting/" root)))
    (with-maintenance-lock root (lambda () (sweep-segments root head checkpoint)) :try t)))

(defun build-segments (root work head index tail bytes)
  ;; The first change to a bucket loads only its previous segment. Keep every
  ;; untouched descriptor. All input files are immutable until publication.
  (let* ((generation (frame-generation head))
         (files (copy-seq (segment-index-files index)))
         (updates (make-array +segment-count+ :initial-element nil))
         (result (make-segment-index :base (segment-index-base index) :through head
                                     :files files :bytes (+ (segment-index-bytes index) bytes))))
    (dolist (data tail)
      (map-layer-changes
       data +frame-size+
       (lambda (key change)
         (let ((i (segment-number key)))
           (unless (aref updates i)
             (setf (aref updates i) (make-hash-table :test 'equal))
             (load-segment root i (aref files i) (aref updates i)))
           (fold-change (aref updates i) key change)))))
    (loop for table across updates for i from 0 when table do
      (setf (aref files i)
            (when (plusp (hash-table-count table))
              (let* ((data (segment-payload table))
                     (item (make-segment :generation generation :size (length data)
                                         :checksum (crc32 data (length data)))))
                (write-synced-bytes (segment-file work i item) data)
                item))))
    (write-segment-index work result)
    result))

(defun install-segments (root work head old new)
  ;; Only the maintenance lock permits changing the index or replacing the
  ;; base. Writers may have appended any number of successors to HEAD.
  (loop for item across (segment-index-files new) for i from 0
        when (and item (= (segment-generation item) (frame-generation head))) do
          (sb-posix:rename (segment-file work i item) (segment-file root i item)))
  (sync-path root)
  (store-boundary :segments-synced)
  (call-with-publication-lock
   root (lambda ()
          (let ((current (read-store-log root)))
            (unless (and (segmented-frame-p current)
                         (= (frame-identity current) (frame-identity head))
                         (<= (frame-generation head) (frame-generation current))
                         (equalp old (read-segment-index root current)))
              (error 'stale-snapshot))
            (sb-posix:rename (segment-index-file work) (segment-index-file root))
            (store-boundary :segments-renamed)
            (sync-path root))))
  (store-boundary :segments-published)
  ;; All pinned readers have decoded their changes. A new open will only
  ;; replay the suffix after HEAD, even if a writer has just committed.
  (loop for item across (segment-index-files old) for i from 0
        when (and item (not (eq item (aref (segment-index-files new) i))))
          do (delete-file (segment-file root i item)))
  (loop for gen from (1+ (frame-generation (segment-index-through old))) to (frame-generation head)
        for path = (run-file root gen)
        do (if (probe-file path)
               (delete-file path)
               (delete-file (layer-file root (- gen (frame-generation (segment-index-base old)))))))
  (store-boundary :segments-reclaimed)
  (sync-path root))

(defun compaction-head (root)
  (multiple-value-bind (frame dirty) (read-store-log root)
    (if dirty (recover-store root) frame)))

(defun merge-prefix (root force)
  (let ((head (call-with-publication-lock root (lambda () (compaction-head root)))))
    (when (segmented-frame-p head)
      (let ((index (read-segment-index root head)))
        (multiple-value-bind (tail anchor bytes) (read-tail root head (segment-index-through index))
          (declare (ignore anchor))
          (when (and tail (or force (>= (length tail) +max-layers+) (>= bytes +max-layer-bytes+)))
            (let ((work (merge-pathnames "compacting/" root)))
              (clear-store-work root "compacting")
              (sb-posix:mkdir work #o700)
              (unwind-protect
                   (progn
                     (store-boundary :segments-captured)
                     (let ((next (build-segments root work head index tail bytes)))
                       (store-boundary :segments-built)
                       (install-segments root work head index next)))
                (clear-store-work root "compacting")))))))
    (frame-generation head)))

(defun compact-segments (path)
  "Fold the current journal into affected segments. Later commits stay in the tail."
  (let ((root (existing-store-root path)))
    (with-maintenance-lock root (lambda () (merge-prefix root t)))))

(defun compact-store (path)
  "Explicit full rebuild or legacy upgrade. A concurrent commit cancels publication."
  (let ((root (existing-store-root path)))
    (with-maintenance-lock
     root
     (lambda ()
       (with-store (reader root)
         (let ((work (merge-pathnames "compacting/" root))
               (old (database-frame reader)))
           (clear-store-work root "compacting")
           (sb-posix:mkdir work #o700)
           (unwind-protect
                (let ((input (merge-pathnames "export.ndjson" work)))
                  (with-open-file (out input :direction :output :external-format :utf-8)
                    (write-originals reader out))
                  (let* ((temp (build-snapshot work (list (sb-ext:native-namestring input)) t nil))
                         (frame (store-frame temp (frame-generation old) (frame-identity old)
                                             :slot (- 1 (frame-slot old)))))
                    (sync-candidate temp)
                    (store-boundary :full-built)
                    (call-with-publication-lock
                     root (lambda ()
                            (require-store-generation reader (compaction-head root))
                            (publish-commit root temp frame nil :compact t)
                            (sweep-segments root frame nil)))))
             (clear-store-work root "compacting"))
           (database-generation reader)))))))

;; At most one active thread per store in this process. Multiple processes
;; also serialize merges via flock. Do not retain entries for successful jobs.
(defstruct job thread again failure)
(defvar *jobs* (make-hash-table :test 'equal))
(defvar *jobs-lock* (sb-thread:make-mutex :name "CQLbase compaction queue"))

(defun run-job (root job hook)
  (let ((*store-boundary-hook* hook))
    (handler-case
        (loop
          (with-maintenance-lock root (lambda () (merge-prefix root nil)))
          (sb-thread:with-mutex (*jobs-lock*)
            (unless (job-again job)
              (remhash root *jobs*)
              (return))
            (setf (job-again job) nil)))
      (error (cause)
        (sb-thread:with-mutex (*jobs-lock*) (setf (job-failure job) cause))))))

(defun wait-for-compaction (path)
  "Wait for local background work and signal its failure. The durable journal survives a failure."
  (let ((root (existing-store-root path)))
    (loop for job = (sb-thread:with-mutex (*jobs-lock*) (gethash root *jobs*))
          while job do
            (when (job-thread job) (sb-thread:join-thread (job-thread job)))
            (when (job-failure job)
              (sb-thread:with-mutex (*jobs-lock*)
                (when (eq job (gethash root *jobs*)) (remhash root *jobs*)))
              (error (job-failure job)))))
  t)

(defmethod schedule-compaction (root head bytes checkpoint)
  ;; Never turn a committed write into an apparent failure on thread creation.
  (when (or (>= (pending-count head checkpoint) +max-layers+)
            (>= (- bytes (segment-index-bytes checkpoint)) +max-layer-bytes+))
    (sb-thread:with-mutex (*jobs-lock*)
      (let ((running (gethash root *jobs*)))
        (if running
            (setf (job-again running) t)
            (let ((job (make-job)) (hook *store-boundary-hook*))
              (setf (gethash root *jobs*) job)
              (handler-case
                  (setf (job-thread job)
                        (sb-thread:make-thread (lambda () (run-job root job hook))
                                               :name "CQLbase segment compaction"))
                (error (cause) (setf (job-failure job) cause)))))))))

(define-condition compaction-backlog (error) ()
  (:report (lambda (c out)
             (declare (ignore c))
             (write-string "Pending compaction limit reached. Wait for compaction before retrying." out))))

(defmethod commit-layer ((reader database) work pending prepare record-changes)
  (let* ((parent (database-frame reader))
         (root (store-root reader)))
    (when (incremental-frame-p parent)
      (let* ((first (not (segmented-frame-p parent)))
             (index (if first (initial-segment-index root parent) (read-segment-index root parent)))
             (bytes (if (database-overlay reader) (overlay-bytes (database-overlay reader)) 0)))
        ;; Back pressure is an explicit pre-commit error. Never quietly spend
        ;; an unbounded interval rewriting the base while holding the writer lock.
        (when (or (>= (pending-count parent index) +max-pending-layers+)
                  (>= (- bytes (segment-index-bytes index)) +max-pending-bytes+))
          (schedule-compaction root parent bytes index)
          (error 'compaction-backlog))
        (multiple-value-bind (candidate data) (project-batch reader pending)
          (let ((temp (merge-pathnames "layer" work)))
            (with-open-file (out temp :direction :output :element-type '(unsigned-byte 8))
              (sb-posix:fchmod (sb-sys:fd-stream-fd out) #o600)
              (write-sequence parent out)
              (write-sequence data out))
            (let ((frame (store-frame temp (1+ (frame-generation parent)) (frame-identity parent)
                                      :slot (frame-slot parent) :segmented t)))
              (when prepare (funcall prepare candidate frame))
              (when first
                (sb-posix:rename (write-segment-index work index) (segment-index-file root))
                (sync-path root))
              (publish-commit root temp frame record-changes)
              (schedule-compaction root frame (overlay-bytes (database-overlay candidate)) index)
              t)))))))
