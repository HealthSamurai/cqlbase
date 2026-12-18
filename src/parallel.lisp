(in-package #:cqlbase)

;; Partition a population by patient. Workers evaluate one patient at a time
;; through EXECUTE-QUERY, so every result type and any replacement evaluator
;; behaves exactly as it does for a point query. Each worker owns an open file
;; description, scratch space and separator cache. The patient table, overlay
;; and prepared query are shared and must not change after they are published.
(defconstant +max-query-workers+ 64)
(defconstant +max-partition+ 256)

(define-condition memory-budget-exceeded (error)
  ((required :initarg :required :reader memory-budget-required)
   (budget :initarg :budget :reader memory-budget-limit))
  (:report (lambda (c out)
             (format out "Parallel query needs at least ~D bytes, but the memory budget is ~D"
                     (memory-budget-required c) (memory-budget-limit c)))))

(defstruct parallel-run
  query ids values partition budget resources
  (next 0 :type sb-ext:word)
  (spent 0 :type sb-ext:word)
  ;; The first condition wins. Every worker checks this before each patient.
  (failure nil))

(defun charge-memory (run bytes)
  (let ((total (+ bytes (sb-ext:atomic-incf (parallel-run-spent run) bytes))))
    (when (> total (parallel-run-budget run))
      (error 'memory-budget-exceeded :required total :budget (parallel-run-budget run)))))

(defun retained-bytes (value)
  "Estimate what VALUE keeps reachable. Shared parts count at every reference."
  (let ((total 0))
    (labels ((visit (item)
               (loop while (consp item) do
                 (incf total (* 2 sb-vm:n-word-bytes))
                 (visit (car item))
                 (setf item (cdr item)))
               (typecase item
                 ((or fixnum symbol character single-float) nil)
                 (hash-table
                  (incf total (+ 512 (* 64 (hash-table-size item))))
                  (maphash (lambda (key entry) (visit key) (visit entry)) item))
                 (simple-vector
                  (incf total (sb-ext:primitive-object-size item))
                  (map nil #'visit item))
                 ((simple-array * (*)) (incf total (sb-ext:primitive-object-size item)))
                 (array
                  ;; Charge a full word per element for other array layouts.
                  (incf total (+ 128 (* sb-vm:n-word-bytes (array-total-size item))))
                  (dotimes (i (array-total-size item)) (visit (row-major-aref item i))))
                 (t (incf total (sb-ext:primitive-object-size item))))))
      (visit value))
    total))

(defun patient-bound (db)
  "At least the number of current patients, without merging the overlay."
  (+ (hash-table-count (database-patients db))
     (if (database-overlay db) (hash-table-count (overlay-patients (database-overlay db))) 0)))

(defun reserved-bytes (db workers output)
  "The fixed cost of a run, checked before allocating vectors or starting threads."
  (let* ((patients (patient-bound db))
         (edits (- patients (hash-table-count (database-patients db)))))
    (+ (* 16 patients)                  ; ID and value vectors
       (* 320 edits)                    ; sorted copies of edited IDs
       (* patients (ecase output (:count 0) (:cohort 104) (:values 160)))
       (* workers
          ;; The control stack size is configurable. The rest covers binding
          ;; and alien stacks plus the stream and search buffers.
          (+ (sb-alien:extern-alien "thread_control_stack_size" sb-alien:unsigned)
             (* 5 512 1024)
             (* 128 (hash-table-count (database-groups db))))))))

(defun sorted-patient-ids (db)
  "All current patient IDs in snapshot order. Call this with the handle locked."
  (let* ((base (make-array (hash-table-count (database-patients db))))
         (overlay (database-overlay db)) (i 0))
    (loop for id being the hash-keys of (database-patients db)
          do (setf (svref base i) id) (incf i))
    ;; INDEX-PATIENTS inserts a validated sorted sequence, so this is normally a scan.
    (unless (loop for j from 1 below (length base)
                  always (string< (svref base (1- j)) (svref base j)))
      (setf base (sort base #'string<)))
    (if (null overlay) base
        (let ((ids (make-array (+ (length base) (hash-table-count (overlay-patients overlay)))))
              (n 0))
          (merge-edits (overlay-patients overlay)
                       ;; A total of zero is a value. Only NIL marks a deleted patient.
                       (lambda (emit) (loop for id across base do (funcall emit id 0)))
                       (lambda (id total)
                         (declare (ignore total))
                         (setf (svref ids n) id) (incf n)))
          (subseq ids 0 n)))))

(defun open-pinned-stream (db)
  "Open another file description for DB's inode. A dup would share its position."
  (let* ((fd (sb-sys:fd-stream-fd (database-stream db)))
         ;; The proc link reaches the pinned inode after a rename or unlink.
         (in (open #+linux (format nil "/proc/self/fd/~D" fd)
                   #-linux (database-path db)
                   :external-format :utf-8))
         (ready nil))
    (unwind-protect
         (let ((base (sb-posix:fstat fd))
               (copy (sb-posix:fstat (sb-sys:fd-stream-fd in))))
           (unless (and (= (sb-posix:stat-dev base) (sb-posix:stat-dev copy))
                        (= (sb-posix:stat-ino base) (sb-posix:stat-ino copy)))
             (error "Cannot reopen the pinned snapshot after its path changed"))
           (setf ready t)
           in)
      (unless ready (close in)))))

(defun fork-reader (db)
  "An independent handle on the same snapshot, valid after DB is closed."
  (let ((reader (copy-database db))
        (groups (make-hash-table :test 'equal :size (max 1 (hash-table-count (database-groups db))))))
    ;; Point reads fill each group's separator cache in place. Never share it.
    (maphash (lambda (key group)
               (let ((own (copy-posting-group group)))
                 (setf (posting-group-splits own) nil (gethash key groups) own)))
             (database-groups db))
    (setf (database-groups reader) groups
          (database-seek-buffer reader) nil
          (database-lock reader) (sb-thread:make-mutex :name "CQLbase parallel reader")
          (database-stream reader) (open-pinned-stream db))
    reader))

(defun evaluate-partitions (run reader)
  "Claim runs of consecutive patients. Return true only after a complete, clean exit."
  (let* ((ids (parallel-run-ids run)) (values (parallel-run-values run))
         (size (parallel-run-partition run)) (query (parallel-run-query run)))
    (handler-case
        (loop
          (let ((start (sb-ext:atomic-incf (parallel-run-next run) size)))
            (when (>= start (length ids)) (return t))
            (loop for i from start below (min (length ids) (+ start size)) do
              (when (parallel-run-failure run) (return-from evaluate-partitions nil))
              (let* ((value (if (parallel-run-resources run)
                                (run-definition (prepared-query-expression query)
                                                (parallel-run-resources run) (svref ids i))
                                (execute-query reader query :patient (svref ids i))))
                     (bytes (retained-bytes value)))
                (when (plusp bytes) (charge-memory run bytes))
                (setf (svref values i) value)))))
      ;; Include heap and stack exhaustion. The caller signals the same condition.
      (serious-condition (cause)
        (sb-ext:compare-and-swap (parallel-run-failure run) nil cause)
        nil))))

(defun run-partitions (run readers)
  "Run one thread per reader. No worker outlives this call, even on a nonlocal exit."
  (let ((threads nil) (finished nil))
    (unwind-protect
         (progn
           (dolist (reader readers)
             (let ((reader reader))
               ;; A timeout must not land between starting and recording a thread.
               (sb-sys:without-interrupts
                 (push (sb-thread:make-thread (lambda () (evaluate-partitions run reader))
                                              :name "CQLbase query worker")
                       threads))))
           (let ((clean t))
             (dolist (thread threads)
               (unless (eq t (sb-thread:join-thread thread :default :lost)) (setf clean nil)))
             (setf finished t)
             (cond ((parallel-run-failure run) (error (parallel-run-failure run)))
                   ((not clean) (error "A query worker stopped before finishing its patients")))))
      (unless finished
        (sb-ext:compare-and-swap (parallel-run-failure run) nil :cancelled)
        (dolist (thread threads) (sb-thread:join-thread thread :default :lost))))))

(defun assemble-results (ids values output)
  "Match EXECUTE-QUERY's population shapes. Returned IDs never alias the catalog."
  (ecase output
    (:count (count t values :test #'eq))
    (:cohort
     (let ((result (make-array (count t values :test #'eq))) (n 0))
       (loop for id across ids for value across values
             when (eq value t) do (setf (svref result n) (copy-seq id)) (incf n))
       result))
    (:values
     (let ((table (make-hash-table :test 'equal :size (max 1 (length ids)))))
       (loop for id across ids for value across values
             do (setf (gethash (copy-seq id) table) value))
       table))))

(defun execute-query-parallel (db query &key (workers (error "Supply :workers"))
                                          (memory-budget (error "Supply :memory-budget in bytes"))
                                          count ((:values all-values) nil))
  "Evaluate QUERY for every patient on up to WORKERS threads.
The result equals (EXECUTE-QUERY DB QUERY :COUNT COUNT :VALUES ALL-VALUES). DB is
locked only while its snapshot is pinned. MEMORY-BUDGET bounds the bytes this call
reserves for threads, vectors and retained values. It is an estimate, not a heap limit."
  (unless (typep workers `(integer 1 ,+max-query-workers+))
    (error "Workers must be an integer from 1 to ~D, got ~S" +max-query-workers+ workers))
  (unless (typep memory-budget '(and fixnum (integer 1)))
    (error "Memory budget must be a positive number of bytes, got ~S" memory-budget))
  (when (and count all-values) (error "Choose one result mode: patient, count or values"))
  (let* ((boolean (eq :boolean (query-result-type query)))
         (output (cond (count :count) ((and boolean (not all-values)) :cohort) (t :values)))
         (run (make-parallel-run :query query :budget memory-budget))
         (readers nil))
    (when (and count (not boolean)) (error "--count requires a Boolean expression."))
    (unwind-protect
         (progn
           (call-with-reader
            db (lambda (db)
                 (let ((threads (min workers (patient-bound db))))
                   ;; Check the whole reservation before allocating any of it.
                   (charge-memory run (reserved-bytes db threads output))
                   ;; Decode each retained row once. Workers only read their
                   ;; own patients and share the prepared library graph.
                   (when (eq :resources (expression-op (prepared-query-expression query)))
                     (setf (parallel-run-resources run)
                           (group-resources db (prepared-query-expression query) nil
                                            (lambda (item) (charge-memory run (+ 128 (retained-bytes item)))))))
                   (let* ((ids (sorted-patient-ids db)) (n (length ids)))
                     (setf (parallel-run-ids run) ids
                           (parallel-run-values run) (make-array n :initial-element nil)
                           ;; Small claims balance uneven histories without much contention.
                           (parallel-run-partition run)
                           (max 1 (min +max-partition+ (ceiling n (* 16 (max 1 threads)))))))
                   (loop repeat threads do (push (fork-reader db) readers)))))
           (run-partitions run readers)
           (assemble-results (parallel-run-ids run) (parallel-run-values run) output))
      (mapc #'close-database readers))))
