(in-package #:cqlbase)

;; The first 128 ASCII bytes contain size, code directory and counters.
;; Version 3 adds the byte range of retained records. Its fixed-width index
;; immediately precedes the code directory. All offsets are absolute.
(defconstant +header-width+ 128)

(defun resource-count (counts)
  (+ (totals-patients counts) (totals-observations counts)
     (totals-conditions counts) (totals-skipped counts)))

(defun write-header (stream size index counts &optional start end)
  (let ((text (format nil "CQLbase/~D ~D ~D ~D ~D ~D ~D ~D~@[ ~D~]~@[ ~D~]"
                      (totals-version counts) size index (totals-patients counts)
                      (totals-observations counts) (totals-codings counts)
                      (totals-skipped counts) (totals-conditions counts) start end)))
    (when (> (length text) +header-width+) (error "Snapshot header overflow"))
    (file-position stream 0)
    (format stream "~vA~%" +header-width+ text)))

(defun read-header (stream)
  (file-position stream 0)
  (let ((header (make-string +header-width+)))
    (unless (and (= +header-width+ (read-sequence header stream))
                 (eql #\Newline (read-char stream nil)))
      (error "Invalid or incomplete CQLbase snapshot header"))
    (let* ((fields (uiop:split-string (string-right-trim " " header) :separator " "))
           (version (position (first fields) '(nil "CQLbase/1" "CQLbase/2" "CQLbase/3") :test #'equal)))
      (unless (and version (= (length fields) (ecase version (1 7) (2 8) (3 10))))
        (error "Unsupported or incomplete CQLbase snapshot header"))
      (destructuring-bind (size index patients observations codings skipped &optional (conditions 0) start end)
          (mapcar #'natural-number (rest fields))
        (unless (and (= size (file-length stream)) (plusp patients)
                     (<= (file-position stream) index size))
          (error "Invalid or incomplete CQLbase snapshot"))
        (let ((counts (make-totals :version version :patients patients :observations observations
                                   :conditions conditions :codings codings :skipped skipped)))
          (values index counts
                  (when (= version 3)
                    (let* ((n (resource-count counts))
                           (entries (- index (* n +resource-entry-size+))))
                      (unless (<= (file-position stream) start end entries index)
                        (error "Invalid resource section bounds"))
                      (list entries n start end)))))))))

(defun write-rows (input db directory entries)
  ;; Bytewise sorting places a Patient key before its tab-delimited references.
  ;; It also groups identical IDs, and patients within each coding pair.
  (let (last-event last-key raw-start raw-end patient current-key start (n 0) (observations 0))
    (flet ((finish-patient ()
             (when patient
               (format db "~A~C~D~%" patient #\Tab observations)
               (setf patient nil observations 0)))
           (finish-group ()
             (when current-key
               (format directory "~A~C~D~C~D~%" current-key #\Tab start #\Tab n))))
      (loop for row = (read-line input nil) while row do
        (ecase (char row 0)
          ((#\O #\C)
           (when (equal row last-event)
             (error "Duplicate ~A/~A" (if (char= (char row 0) #\O) "Observation" "Condition")
                    (subseq row 1)))
           (setf last-event row))
          (#\P
           (let* ((tab (position #\Tab row)) (id (subseq row 1 tab)))
             (cond (tab
                    (unless (equal id patient)
                      (error "Unresolved Patient/~A in ~A" id (subseq row (1+ tab))))
                    (when (char= (char row (1+ tab)) #\O) (incf observations)))
                   ((equal id patient) (error "Duplicate Patient/~A" id))
                   (t (finish-patient) (setf patient id)))))
          (#\R
           (finish-patient)
           (let* ((tab (position #\Tab row))
                  (key (subseq row 1 tab))
                  (offset (file-position db)))
             (when (equal key last-key) (error "Duplicate ~A" key))
             (unless raw-start (setf raw-start offset))
             (write-resource-entry entries offset key (subseq row (1+ tab)))
             (write-line row db :start 1)
             (setf last-key key raw-end (file-position db))))
          ((#\X #\Y)
           (finish-patient)
           (let* ((end (position #\Tab row :start (1+ (position #\Tab row))))
                  (key (subseq row 0 end)))
             (unless (equal key current-key)
               (finish-group)
               (setf current-key key start (file-position db) n 0))
             (incf n)
             (write-line row db :start (1+ end))))))
      (finish-patient)
      (finish-group)
      (values raw-start raw-end))))

(defun append-file-bytes (path out)
  (with-open-file (in path :element-type '(unsigned-byte 8))
    (loop with buffer = (make-array 65536 :element-type '(unsigned-byte 8))
          for n = (read-sequence buffer in) while (plusp n)
          do (write-sequence buffer out :end n))))

(defun create-snapshot (workspace inputs &key retain)
  (let* ((dir (uiop:ensure-directory-pathname workspace))
         (staging (merge-pathnames "rows" dir))
         (directory (merge-pathnames "index" dir))
         (entries (merge-pathnames "records" dir))
         (counts (import-files inputs staging :retain retain)))
    (when retain (setf (totals-version counts) 3))
    (sort-rows staging)
    ;; SBCL bivalent streams keep byte offsets even when writing UTF-8 lines.
    (with-open-file (db (merge-pathnames "snapshot" dir)
                        :direction :output :element-type :default :external-format :utf-8)
      (write-header db 0 0 counts)
      (multiple-value-bind (start end)
          (with-open-file (input staging :external-format :utf-8)
            (with-open-file (out directory :direction :output :external-format :utf-8)
              (with-open-file (records entries :direction :output :element-type '(unsigned-byte 8))
                (write-rows input db out records))))
        (when retain
          (unless (and start end
                       (= (with-open-file (in entries :element-type '(unsigned-byte 8)) (file-length in))
                          (* (resource-count counts) +resource-entry-size+)))
            (error "Incomplete resource index"))
          (append-file-bytes entries db))
        (let ((offset (file-position db)))
          (append-file-bytes directory db)
          (write-header db (file-position db) offset counts start end))))
    counts))

(defun locate-group (db offset plan &optional (version 2))
  (file-position db offset)
  (let ((key (group-key version plan)))
    (when key
      (let ((prefix (concatenate 'string key (string #\Tab))))
        (loop for row = (read-line db nil) while row
              when (uiop:string-prefix-p prefix row) do
                (let ((split (position #\Tab row :start (length prefix))))
                  (return (values (parse-integer row :start (length prefix) :end split)
                                  (parse-integer row :start (1+ split))))))))))

(defun patient-rows (db counts callback)
  (loop repeat (totals-patients counts)
        for row = (read-line db)
        for tab = (position #\Tab row)
        do (funcall callback (subseq row 0 tab)
                    (when tab (parse-integer row :start (1+ tab))))))

;; Use the already open file descriptor. Reopening the pathname could switch
;; snapshots during an atomic import, and the UTF-8 stream decodes whole events.
(defun map-posting-ids (db offset n callback)
  "Read only the first field of each sorted posting, once per distinct ID."
  (declare (optimize (speed 3)))
  (let ((fd (sb-sys:fd-stream-fd db))
        (block (make-array 65536 :element-type '(unsigned-byte 8)))
        ;; check-id accepts up to 64 ASCII characters. Keep the tab too.
        (previous (make-array 65 :element-type '(unsigned-byte 8)))
        (width 0) (pos 0) (end 0))
    (declare (type fixnum pos end width) (type octets block previous))
    (flet ((refill ()
             (incf offset pos)
             (setf pos 0 end (sb-sys:with-pinned-objects (block)
                               (read-block-at fd (sb-sys:vector-sap block) (length block) offset)))
             (unless (plusp end) (error "Cannot read posting at byte ~D" offset))))
      (loop repeat n do
        ;; Include the tab so that A and AA compare differently.
        (when (< (- end pos) (length previous)) (refill))
        (unless (and (plusp width) (<= width (- end pos))
                     (not (mismatch previous block :end1 width :start2 pos :end2 (+ pos width))))
          (let ((tab (position 9 block :start pos :end (min end (+ pos (length previous))))))
            (unless (and tab (> tab pos)) (error "Invalid patient ID in posting"))
            (setf width (- (1+ tab) pos))
            (replace previous block :start2 pos :end2 (1+ tab))
            (funcall callback (ascii-field block pos tab))))
        ;; An event payload may span any number of blocks.
        (loop for newline = (position 10 block :start pos :end end)
              when newline do (setf pos (1+ newline)) (return)
              do (setf pos end) (refill))))))

(defun map-events (db offset n filter per-event callback
                   &key patient end-offset (block (make-array 65536 :element-type '(unsigned-byte 8))))
  "Scan complete event rows in a byte buffer. Decode only fields used by the query."
  (declare (optimize (speed 3)))
  (let ((fd (sb-sys:fd-stream-fd db))
        (pos 0) (end 0) (previous nil))
    (declare (type (simple-array (unsigned-byte 8) (*)) block)
             (type fixnum pos end)
             (type (or null (simple-array (unsigned-byte 8) (*))) previous))
    (loop repeat n do
      (when (and end-offset (>= (+ offset pos) end-offset)) (return))
      (let ((newline (position 10 block :start pos :end end)))
        ;; Reread a split row from its start. Grow only for a single oversized event.
        (loop
          ;; Stop on the next ID before growing the buffer for its payload.
          (when (and patient (< (+ pos (length patient)) end)
                     (or (/= 9 (aref block (+ pos (length patient))))
                         (loop for i below (length patient)
                               thereis (/= (char-code (char patient i)) (aref block (+ pos i))))))
            (return-from map-events))
          (when newline (return))
          (when (and (zerop pos) (= end (length block)))
            (setf block (make-array (* 2 end) :element-type '(unsigned-byte 8))))
          (incf offset pos)
          (setf pos 0 end (sb-sys:with-pinned-objects (block)
                            (read-block-at fd (sb-sys:vector-sap block)
                                           (if end-offset (min (length block) (- end-offset offset))
                                               (length block))
                                           offset)))
          (unless (plusp end) (error "Cannot read event at byte ~D" offset))
          (setf newline (position 10 block :end end))
          (when (and (null newline) (< end (length block))) (error "Incomplete event row")))
        ;; A repeated Coding has the same patient and Observation IDs.
        (let* ((tab (or (position 9 block :start pos :end newline) (error "Missing event ID")))
               (key-end (if per-event (or (position 9 block :start (1+ tab) :end newline) newline) tab)))
          (when (and patient (/= (length patient) (- tab pos))) (return))
          (unless (and previous (= (length previous) (- key-end pos))
                       (loop for i below (length previous)
                             always (= (aref previous i) (aref block (+ pos i)))))
            (when (or (null filter) (eq t (event-test-at filter block tab newline)))
              (setf previous (subseq block pos key-end))
              (funcall callback (or patient (ascii-field block pos tab))))))
        (setf pos (1+ newline))))))

(defun posting-range (source plan)
  ;; Legacy stream callers (including the one-shot CLI) have no open catalog.
  (if (database-p source)
      (let ((group (indexed-group source plan)))
        (when group (values (posting-group-start group) (posting-group-rows group))))
      (multiple-value-bind (offset counts) (read-header source)
        (check-coverage counts plan)
        (locate-group source offset plan (totals-version counts)))))

(defun population-stream (source)
  (if (database-p source) (database-stream source) source))

(defun map-postings (source plan callback &key per-event)
  (let ((db (population-stream source)))
    (multiple-value-bind (start n) (posting-range source plan)
      (when start
        (if (or per-event (getf plan :where))
            (map-events db start n (getf plan :where) per-event callback)
            (map-posting-ids db start n callback))))))

(defun observation-counts (db &optional patient plan)
  (let* ((in (population-stream db))
         (counts (nth-value 1 (read-header in)))
         (values (make-hash-table :test 'equal))
         (source (getf plan :source)))
    (when (= 1 (totals-version counts)) (error "Reimport for per-patient observation counts"))
    (when source
      (map-postings db source (lambda (id) (incf (gethash id values 0))) :per-event t)
      (read-header in))
    (patient-rows in counts
                  (lambda (id n)
                    (let ((value (if source (gethash id values 0) n)))
                      (when (equal id patient) (return-from observation-counts value))
                      (unless patient (setf (gethash id values) value)))))
    (if patient (error "Unknown Patient/~A" patient) values)))

(defun membership (db plan)
  "Prepare one predicate over the population. No patient/event cross product."
  (case (getf plan :operation)
    (:not (complement (membership db (getf plan :operand))))
    (:count-at-least
     (let ((counts (observation-counts db nil (getf plan :count)))
           (minimum (getf plan :minimum)))
       (lambda (id) (>= (gethash id counts) minimum))))
    (:and (let ((a (membership db (getf plan :left)))
                (b (membership db (getf plan :right))))
            (lambda (id) (and (funcall a id) (funcall b id)))))
    ((:exists-observation :exists-condition)
     (let ((matches (make-hash-table :test 'equal)))
       (map-postings db plan (lambda (id) (setf (gethash id matches) t)))
       (lambda (id) (gethash id matches))))
    (otherwise (error "Expected a Boolean expression"))))

(defun map-matches (db plan callback)
  (if (member (getf plan :operation) '(:exists-observation :exists-condition))
      (map-postings db plan callback)
      (let ((predicate (membership db plan)) (in (population-stream db)))
        (patient-rows in (nth-value 1 (read-header in))
                      (lambda (id n) (declare (ignore n))
                        (when (funcall predicate id) (funcall callback id)))))))

(defun evaluate-patient (db plan patient)
  (let ((predicate (membership db plan)))
    (patient-rows db (nth-value 1 (read-header db))
                  (lambda (id n) (declare (ignore n))
                    (when (equal id patient)
                      (return-from evaluate-patient (funcall predicate id)))))
    (error "Unknown Patient/~A" patient)))

(defun cohort (db plan)
  (let ((ids nil))
    (map-matches db plan (lambda (id) (push id ids)))
    (coerce (nreverse ids) 'vector)))

(defun cohort-count (db plan)
  (let ((count 0))
    (map-matches db plan (lambda (id) (declare (ignore id)) (incf count)))
    count))
