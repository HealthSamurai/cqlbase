(in-package #:cqlbase)

;; Links from each patient to the base resources of one type. Rows of a type
;; are contiguous in key order. HEADS holds a patient's last row and PREVIOUS
;; chains to earlier ones. Both count from 1, so 0 ends a chain. Entries are
;; complete before they are published and never change afterwards.
(defstruct type-links
  (first 0 :read-only t)
  (heads (make-hash-table :test 'equal) :read-only t)
  (previous (make-array 64 :element-type '(unsigned-byte 32) :adjustable t :fill-pointer 0)
   :read-only t)
  orphans)

;; Handles copied from one another read the same immutable base but have
;; separate locks, so the shared index needs its own.
(defstruct patient-index
  (lock (sb-thread:make-mutex :name "CQLbase patient index") :read-only t)
  (types (make-hash-table :test 'equal) :read-only t))

;; The handle pins one file descriptor. Nothing in a prepared query belongs
;; to a particular snapshot, so the same plan can run against another handle.
(defstruct (database (:constructor %make-database (stream counts path)))
  stream counts path originals
  ;; Durable stores use a monotonic commit number. Standalone files have none.
  generation frame overlay
  ;; Only the serialized point reader uses this scratch space.
  seek-buffer
  (lock (sb-thread:make-mutex :name "CQLbase snapshot"))
  (patient-index (make-patient-index))
  (patients (make-hash-table :test 'equal))
  (groups (make-hash-table :test 'equal)))

;; These maps contain only differences from the pinned base. A NIL record
;; masks a deleted key. Patient totals use NIL for deletion and 0 for no events.
(defstruct overlay
  (records (make-hash-table :test 'equal))
  (patients (make-hash-table :test 'equal))
  deleted-patients
  (groups (make-hash-table :test 'equal))
  (bytes 0))

(defstruct group-edit (adjustment 0) rows)

(defun patient-total (db id)
  (when (database-overlay db)
    (multiple-value-bind (n changed) (gethash id (overlay-patients (database-overlay db)))
      (when changed (return-from patient-total (values n (not (null n)))))))
  (gethash id (database-patients db)))

(defstruct posting-group start end rows splits)

(defun natural-number (text)
  (unless (and (plusp (length text)) (every #'digit-char-p text))
    (error "Invalid snapshot number ~S" text))
  (parse-integer text))

(defun index-patients (db)
  (let ((in (database-stream db)) (counts (database-counts db))
        (previous nil) (total 0) (patients (database-patients db)))
    (loop repeat (totals-patients counts)
          for row = (read-line in)
          for tab = (position #\Tab row)
          ;; FHIR IDs are ASCII. Retain one byte per character on SBCL.
          for id = (coerce (check-id (subseq row 0 tab)) 'simple-base-string)
          for n = (when tab (natural-number (subseq row (1+ tab))))
          do (unless (and (if (= (totals-version counts) 1) (null n) n)
                          (or (null previous) (string< previous id)))
               (error "Invalid patient table at ~S" id))
             (incf total (or n 0))
             (setf previous id (gethash id patients) n))
    (unless (or (= 1 (totals-version counts)) (= total (totals-observations counts)))
      (error "Patient totals disagree with the snapshot header"))
    (file-position in)))

(defun group-key (version plan)
  (let ((kind (cond ((= version 1) "")
                    ((eq (getf plan :operation) :exists-condition) "Y")
                    (t "X")))
        (system (getf plan :system)) (code (getf plan :code)))
    (when (or (find #\Tab system) (find #\Tab code))
      (return-from group-key nil))
    (format nil "~A~A~C~A" kind system #\Tab code)))

(defun index-groups (db directory first-posting limit)
  "Read directory metadata only. The next group bounds the previous one."
  (let* ((in (database-stream db)) (counts (database-counts db))
         (previous nil) (last-key nil) (total 0))
    (flet ((finish (end)
             (if previous
                 (progn
                   ;; Even the shortest posting needs an ID, tab, event ID and LF.
                   (unless (<= (* 4 (posting-group-rows previous))
                               (- end (posting-group-start previous)))
                     (error "Invalid posting range for ~S" last-key))
                   (setf (posting-group-end previous) end))
                 (unless (= first-posting end)
                   (error "Invalid start of posting data")))))
      (unless (<= first-posting limit directory (file-length in))
        (error "Invalid snapshot section bounds"))
      (file-position in directory)
      (loop for row = (read-line in nil) while row do
        (destructuring-bind (system code start rows)
            (uiop:split-string row :separator '(#\Tab))
          (let ((key (format nil "~A~C~A" system #\Tab code))
                (offset (natural-number start)) (n (natural-number rows)))
            (unless (and (plusp n) (< offset limit) (plusp (length code))
                         (plusp (length system))
                         (or (= (totals-version counts) 1)
                             (and (> (length system) 1) (find (char system 0) "XY")))
                         (or (null last-key) (string< last-key key)))
              (error "Invalid snapshot directory at ~S" key))
            (finish offset)
            (incf total n)
            ;; Keep the three fields separate in memory. A prepared read can
            ;; probe them without formatting the on-disk key each time.
            (let* ((legacy (= (totals-version counts) 1))
                   (kind (if (and (not legacy) (char= (char system 0) #\Y))
                             :exists-condition :exists-observation))
                   (fields (list kind (if legacy system (subseq system 1)) code)))
              (setf previous (make-posting-group :start offset :rows n)
                    last-key key
                    (gethash fields (database-groups db)) previous)))))
      (finish limit))
    (unless (= total (totals-codings counts))
      (error "Directory totals disagree with the snapshot header"))))

(defun check-coverage (counts plan)
  (when (and (eq (getf plan :operation) :exists-condition)
             (zerop (totals-conditions counts)))
    (error "No Condition coverage in this snapshot. Import Condition data first."))
  (when (and (getf plan :where) (= 1 (totals-version counts)))
    (error "Reimport for event filters. Version 1 lacks effective dates and quantities.")))

(defun group-edit-for (db plan)
  (when (database-overlay db)
    (gethash (list (getf plan :operation) (getf plan :system) (getf plan :code))
             (overlay-groups (database-overlay db)))))

(defun indexed-group (db plan)
  (check-coverage (database-counts db) plan)
  (let ((key (list (getf plan :operation) (getf plan :system) (getf plan :code))))
    (declare (dynamic-extent key))
    (gethash key (database-groups db))))
