;; Linux, SBCL. Run from the repository root against a synthetic full v3 file.
;;   sbcl --script bench/resident/compaction.lisp archive.db
;; Time 160 consecutive durable commits across the 64-layer limit. TMPDIR needs
;; room for the original base, its replacement and compaction scratch files.
(load "src/load.lisp")
(in-package #:cqlbase)

(defconstant +batches+ 160)
;; Stay within the 32-generation feed retention. Polling every 20 generations
;; also keeps feed reads away from the transitions around 64 and 128.
(defconstant +poll-interval+ 20)

(defun milliseconds (fn)
  "Return elapsed monotonic time followed by the values of FN."
  (flet ((now ()
           (multiple-value-bind (s ns) (sb-unix::clock-gettime 1) ; Linux CLOCK_MONOTONIC
             (+ (* s 1000000000) ns))))
    (let* ((start (now)) (results (multiple-value-list (funcall fn))) (end (now)))
      (values-list (cons (/ (- end start) 1000000) results)))))

(defun init-probe-store (root path)
  (sb-posix:mkdir root #o700)
  (let ((base (store-file root 0)))
    (uiop:copy-file path base)
    (sync-path base)
    (write-checkpoint root (store-frame base 0 42 :slot 0))))

(defun probe-json (id generation)
  ;; Odd generations match both views. Even generations match neither.
  (format nil "{\"resourceType\":\"Observation\",\"id\":\"probe\",\"status\":\"final\",\"subject\":{\"reference\":\"Patient/~A\"},\"code\":{\"coding\":[{\"system\":\"http://loinc.org\",\"code\":\"~A\"}]}}"
          id (if (oddp generation) "17861-6" "718-7")))

(defun check-change (change name id generation)
  (let ((match (oddp generation)) (hit (equal name "hit")))
    (assert (equal id (getf change :patient)))
    (assert (eql (getf change :before) (if hit (not match) (if match 0 1))))
    (assert (eql (getf change :after) (if hit match (if match 1 0))))))

(defun check-feed (root name cursor id from to matches)
  "Check generations FROM through TO in one page. Return the next cursor."
  (multiple-value-bind (page next) (view-changes root name cursor :limit 32)
    (assert (= (length page) (1+ (- to from))))
    (loop for entry in page for generation from from do
      (assert (= generation (getf entry :generation)))
      (assert (= 1 (length (getf entry :changes))))
      (check-change (first (getf entry :changes)) name id generation)
      (when (equal name "hit")
        (assert (= (getf entry :before-count) (+ matches (if (oddp generation) 0 1))))
        (assert (= (getf entry :after-count) (+ matches (if (oddp generation) 1 0))))))
    next))

(defun remaining-layers (root frame)
  (if (and (fboundp 'segmented-frame-p) (funcall 'segmented-frame-p frame))
      (funcall 'pending-count frame (funcall 'read-segment-index root frame))
      (frame-depth frame)))

(defun report-files (root label)
  (let* ((frame (read-store-log root))
         (base (sb-posix:stat (store-file root (frame-slot frame))))
         (count 0) (bytes 0))
    (uiop:collect-sub*directories
     root (constantly t) (constantly t)
     (lambda (directory)
       (dolist (path (uiop:directory-files directory))
         (let ((stat (sb-posix:lstat path)))
           (unless (= (sb-posix:stat-ino stat) (sb-posix:stat-ino base))
             (incf count)
             (incf bytes (sb-posix:stat-size stat)))))))
    (format t "~A: base inode ~D, ~D B, ~D layers; ~D other files, ~D B~%" label
            (sb-posix:stat-ino base) (sb-posix:stat-size base) (remaining-layers root frame) count bytes)))

(defun report-latency (latencies depths)
  (let* ((n (length latencies)) (sorted (sort (copy-seq latencies) #'<))
         (maximum (aref sorted (1- n))))
    (format t "generation,ms,layers~%")
    (dotimes (i n)
      (format t "~D,~,3F,~D~%" (1+ i) (aref latencies i) (aref depths i)))
    (format t "Commit latency: median ~,3F ms, p95 ~,3F ms, maximum ~,3F ms at generation ~D~%"
            (/ (+ (aref sorted (floor (1- n) 2)) (aref sorted (floor n 2))) 2)
            (aref sorted (1- (ceiling (* 95 n) 100)))
            maximum (1+ (position maximum latencies)))
    (dolist (generation '(1 2 63 64 65 127 128 129 130 160))
      (format t "Generation ~D: ~,3F ms, ~D layers~%" generation
              (aref latencies (1- generation)) (aref depths (1- generation))))))

(defun run-probe (root original)
  (let ((source (read-source "examples/Cohort.cql"))
        (counts (read-source "tests/clinical/Counts.cql"))
        (names '("hit" "count"))
        (latencies (make-array +batches+)) (depths (make-array +batches+))
        (before (sb-posix:fstat original))
        (replaced nil) (cursors nil) (final nil) (checked 0) id matches resources)
    (with-live-database (live root :durable t)
      (let ((patients (materialize-cql live "hit" source "InInitialPopulation")))
        (materialize-cql live "count" counts "CalciumCount")
        (setf id (first (sort (loop for key being the hash-keys of (view-result live "hit")
                                    using (hash-value value) unless value collect key) #'string<))
              matches (view-result live "hit" :count t)
              resources (resource-count (database-counts (live-database-reader live)))
              cursors (loop for name in names collect (nth-value 1 (subscribe-view live name))))
        (assert id () "Expected at least one patient without a calcium result")
        (format t "~D patients, ~D resources, ~D initial matches~%" patients resources matches)
        (finish-output))
      (flet ((poll (to)
               (setf cursors (loop for name in names for cursor in cursors
                                   collect (check-feed root name cursor id (1+ checked) to matches))
                     checked to)))
        (loop for generation from 1 to +batches+ do
          (let* ((json (probe-json id generation))
                 (batch (list (if (= generation 1) (insert-resource json)
                                  (replace-resource "Observation/probe" json)))))
            (multiple-value-bind (ms size changes touched)
                (milliseconds (lambda () (apply-batch live batch)))
              (assert (= 1 size))
              (assert (equal (list id) touched))
              (assert (= 2 (length changes)))
              (dolist (name names)
                (check-change (find name changes :key (lambda (change) (getf change :view))
                                    :test #'equal)
                              name id generation))
              (assert (= (view-result live "hit" :count t) (+ matches (if (oddp generation) 1 0))))
              (let ((frame (database-frame (live-database-reader live))))
                (assert (= generation (frame-generation frame)))
                (setf (aref latencies (1- generation)) ms
                      (aref depths (1- generation)) (remaining-layers root frame))))
            (when (and (null replaced) (zerop (sb-posix:stat-nlink (sb-posix:fstat original))))
              (setf replaced generation))
            ;; Read the final page only after background compaction has settled.
            (when (and (< generation +batches+) (zerop (mod generation +poll-interval+)))
              (poll generation))))
        (report-latency latencies depths)
        (format t "Original base first seen unlinked after generation ~A~%" (or replaced "(none)"))
        (if (fboundp 'wait-for-compaction)
            (format t "Wait for compaction: ~,3F ms~%"
                    (milliseconds (lambda () (funcall 'wait-for-compaction root))))
            (format t "No wait-for-compaction in this engine. Assuming synchronous rebuilds.~%"))
        (finish-output)
        (poll +batches+)
        (setf final (loop for name in names collect (view-result live name)))))
    (report-files root "Before reopen")
    (multiple-value-bind (ms live) (milliseconds (lambda () (open-live-database root :durable t)))
      (unwind-protect
           (let ((reader (live-database-reader live)))
             (format t "Reopen with views: ~,3F ms~%" ms)
             (assert (= +batches+ (database-generation reader)))
             (assert (= (1+ resources) (resource-count (database-counts reader))))
             (assert (equal (probe-json id +batches+) (get-resource reader "Observation/probe")))
             ;; Reopening may recompute the views. Check the maps maintained by
             ;; the original handle against the same direct queries as well.
             (loop for name in names for maintained in final
                   for (text definition) in `((,source "InInitialPopulation") (,counts "CalciumCount"))
                   for direct = (execute-query reader (prepare-cql text definition) :values t)
                   do (assert (equalp direct maintained))
                      (assert (equalp direct (view-result live name))))
             (loop for name in names for cursor in cursors do
               (multiple-value-bind (page next) (view-changes root name cursor :limit 32)
                 (assert (null page))
                 (assert (equal cursor next)))))
        (close-live-database live)))
    (report-files root "After reopen")
    (let ((after (sb-posix:fstat original)))
      (assert (= (sb-posix:stat-size before) (sb-posix:stat-size after)))
      (assert (= (sb-posix:stat-mtime before) (sb-posix:stat-mtime after)))
      (if (fboundp 'wait-for-compaction)
          (progn
            (assert (null replaced))
            (assert (= (sb-posix:stat-ino before) (sb-posix:stat-ino (sb-posix:stat (store-file root 0)))))
            (assert (< (remaining-layers root (read-store-log root)) 64)))
          (assert replaced))
      (format t "Original base inode ~D, ~D B, ~A~%"
              (sb-posix:stat-ino after) (sb-posix:stat-size after)
              (if replaced "reclaimed" "unchanged")))
    (format t "Verified ~D changes per view, both feeds and the reopened results.~%" +batches+)))

(call-with-workspace
 (uiop:temporary-directory)
 (lambda (work)
   (let ((root (merge-pathnames "store/" work))
         (path (second sb-ext:*posix-argv*)))
     (assert path () "Supply a synthetic v3 snapshot")
     (init-probe-store root path)
     ;; Pin the original base so that its inode number cannot be reused.
     (let ((original (sb-posix:open (store-file root 0) sb-posix:o-rdonly)))
       (unwind-protect (run-probe root original)
         (sb-posix:close original))))))
