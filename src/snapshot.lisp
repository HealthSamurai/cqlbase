(in-package #:cqlbase)

;; The first line holds the file size, directory offset and resource counts.
;; Then come sorted patient IDs, runs of patient/observation pairs, and the
;; directory mapping each (system, code) to a byte offset and a row count.
(defconstant +header-width+ 128)

(defun write-header (stream size index counts)
  (let ((text (format nil "CQLbase/2 ~D ~D ~D ~D ~D ~D ~D" size index
                      (totals-patients counts) (totals-observations counts)
                      (totals-codings counts) (totals-skipped counts) (totals-conditions counts))))
    (when (> (length text) +header-width+) (error "Snapshot header overflow"))
    (file-position stream 0)
    (format stream "~vA~%" +header-width+ text)))

(defun read-header (stream)
  (file-position stream 0)
  (destructuring-bind (version size index patients observations codings skipped &optional conditions)
      (uiop:split-string (string-right-trim " " (read-line stream)) :separator " ")
    (unless (and (equal version (if conditions "CQLbase/2" "CQLbase/1")) (= (parse-integer size) (file-length stream))
                 (<= (file-position stream) (parse-integer index) (file-length stream)))
      (error "Invalid or incomplete CQLbase snapshot"))
    (values (parse-integer index)
            (make-totals :version (if conditions 2 1)
                         :conditions (if conditions (parse-integer conditions) 0)
                         :patients (parse-integer patients)
                         :observations (parse-integer observations)
                         :codings (parse-integer codings)
                         :skipped (parse-integer skipped)))))

(defun write-rows (input db directory)
  ;; Bytewise sorting places a Patient key before its tab-delimited references.
  ;; It also groups identical IDs, and patients within each coding pair.
  (let (last-event patient current-key start (n 0) (observations 0))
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
      (finish-group))))

(defun create-snapshot (workspace inputs)
  (let* ((directory (uiop:ensure-directory-pathname workspace))
         (staging (merge-pathnames "rows" directory))
         (index (merge-pathnames "index" directory))
         (counts (import-files inputs staging)))
    ;; External merge sort bounds memory independently of the export size.
    (uiop:run-program (list "env" "LC_ALL=C" "sort" "--parallel=1" "-S" "16M"
                            "-T" workspace "-o" (namestring staging) "--" (namestring staging))
                      :error-output :interactive)
    (with-open-file (db (merge-pathnames "snapshot" directory)
                        :direction :output :external-format :utf-8)
      (write-header db 0 0 counts)
      (with-open-file (input staging :external-format :utf-8)
        (with-open-file (out index :direction :output :external-format :utf-8)
          (write-rows input db out)))
      (let ((offset (file-position db)))
        (with-open-file (in index :external-format :utf-8)
          (uiop:copy-stream-to-stream in db))
        (write-header db (file-position db) offset counts)))
    counts))

(defun locate-group (db offset plan &optional (version 2))
  (file-position db offset)
  ;; Match both complete fields, including their delimiters. Imported tokens
  ;; never contain tabs, so no key can match part of an adjacent field.
  (let* ((kind (cond ((= version 1) "")
                     ((eq (getf plan :operation) :exists-condition) "Y")
                     (t "X")))
         (system (getf plan :system))
         (code (getf plan :code)))
    (when (or (find #\Tab system) (find #\Tab code))
      (return-from locate-group nil))
    (let ((key (format nil "~A~A~C~A~C" kind system #\Tab code #\Tab)))
      (loop for row = (read-line db nil) while row
            when (uiop:string-prefix-p key row) do
              (let ((split (position #\Tab row :start (length key))))
                (return (values (parse-integer row :start (length key) :end split)
                                (parse-integer row :start (1+ split)))))))))

(defun patient-rows (db counts callback)
  (loop repeat (totals-patients counts)
        for row = (read-line db)
        for tab = (position #\Tab row)
        do (funcall callback (subseq row 0 tab)
                    (when tab (parse-integer row :start (1+ tab))))))

;; Use the already open file descriptor. Reopening the pathname could switch
;; snapshots during an atomic import, and the UTF-8 stream decodes whole events.
(declaim (inline find-octet compare-octets))

(sb-alien:define-alien-routine ("pread" read-block-at) sb-alien:long
  (fd sb-alien:int) (buffer sb-sys:system-area-pointer)
  (size sb-alien:unsigned-long) (offset sb-alien:long))

(sb-alien:define-alien-routine ("memchr" find-octet) sb-sys:system-area-pointer
  (bytes sb-sys:system-area-pointer) (byte sb-alien:int) (size sb-alien:unsigned-long))

(sb-alien:define-alien-routine ("memcmp" compare-octets) sb-alien:int
  (a sb-sys:system-area-pointer) (b sb-sys:system-area-pointer) (size sb-alien:unsigned-long))

(defun map-posting-ids (db offset n callback)
  "Read only the first field of each sorted posting, once per distinct ID."
  (declare (optimize (speed 3)))
  (let ((fd (sb-sys:fd-stream-fd db))
        (block (make-array 65536 :element-type '(unsigned-byte 8)))
        ;; check-id accepts up to 64 ASCII characters. Keep the tab too.
        (previous (make-array 65 :element-type '(unsigned-byte 8)))
        (width 0) (pos 0) (end 0))
    (declare (type fixnum pos end width))
    (sb-sys:with-pinned-objects (block previous)
      (let ((base (sb-sys:vector-sap block)) (last-id (sb-sys:vector-sap previous)))
        (flet ((find-byte (byte limit)
                 (let ((found (find-octet (sb-sys:sap+ base pos) byte (- limit pos))))
                   (unless (zerop (sb-sys:sap-int found)) (sb-sys:sap- found base))))
               (refill ()
                 (incf offset pos)
                 (setf pos 0 end (read-block-at fd base (length block) offset))
                 (unless (plusp end) (error "Cannot read posting at byte ~D" offset))))
          (loop repeat n do
            ;; Include the tab so that A and AA compare differently.
            (when (< (- end pos) (length previous)) (refill))
            (unless (and (plusp width) (<= width (- end pos))
                         (zerop (compare-octets last-id (sb-sys:sap+ base pos) width)))
              (let ((tab (find-byte 9 (min end (+ pos (length previous))))))
                (unless (and tab (> tab pos)) (error "Invalid patient ID in posting"))
                (setf width (- (1+ tab) pos))
                (replace previous block :start2 pos :end2 (1+ tab))
                (let ((id (make-string (1- width) :element-type 'base-char)))
                  (dotimes (i (length id))
                    (setf (schar id i) (code-char (aref previous i))))
                  (funcall callback id))))
            ;; An event payload may span any number of blocks.
            (loop for newline = (find-byte 10 end)
                  when newline do (setf pos (1+ newline)) (return)
                  do (setf pos end) (refill))))))))

(defun map-events (db offset n filter per-event callback)
  "Scan complete event rows in a byte buffer. Decode only fields used by the query."
  (declare (optimize (speed 3)))
  (let ((fd (sb-sys:fd-stream-fd db))
        (block (make-array 65536 :element-type '(unsigned-byte 8)))
        (pos 0) (end 0) (previous nil))
    (declare (type (simple-array (unsigned-byte 8) (*)) block)
             (type fixnum pos end)
             (type (or null (simple-array (unsigned-byte 8) (*))) previous))
    (loop repeat n do
      (let ((newline (position 10 block :start pos :end end)))
        ;; Reread a split row from its start. Grow only for a single oversized event.
        (loop until newline do
          (when (and (zerop pos) (= end (length block)))
            (setf block (make-array (* 2 end) :element-type '(unsigned-byte 8))))
          (incf offset pos)
          (setf pos 0 end (sb-sys:with-pinned-objects (block)
                            (read-block-at fd (sb-sys:vector-sap block) (length block) offset)))
          (unless (plusp end) (error "Cannot read event at byte ~D" offset))
          (setf newline (position 10 block :end end))
          (when (and (null newline) (< end (length block))) (error "Incomplete event row")))
        ;; A repeated Coding has the same patient and Observation IDs.
        (let* ((tab (or (position 9 block :start pos :end newline) (error "Missing event ID")))
               (key-end (if per-event (or (position 9 block :start (1+ tab) :end newline) newline) tab)))
          (unless (and previous (= (length previous) (- key-end pos))
                       (loop for i below (length previous)
                             always (= (aref previous i) (aref block (+ pos i)))))
            (when (or (null filter) (eq t (event-test-at filter block tab newline)))
              (setf previous (subseq block pos key-end))
              (funcall callback (ascii-field block pos tab)))))
        (setf pos (1+ newline))))))

(defun map-postings (db plan callback &key per-event)
  (multiple-value-bind (offset counts) (read-header db)
    (when (and (eq (getf plan :operation) :exists-condition)
               (zerop (totals-conditions counts)))
      (error "No Condition coverage in this snapshot. Import Condition data first."))
    (when (and (getf plan :where) (= 1 (totals-version counts)))
      (error "Reimport for event filters. Version 1 lacks effective dates and quantities."))
    (multiple-value-bind (start n) (locate-group db offset plan (totals-version counts))
      (when start
        (if (or per-event (getf plan :where))
            (map-events db start n (getf plan :where) per-event callback)
            (map-posting-ids db start n callback))))))

(defun observation-counts (db &optional patient plan)
  (let ((counts (nth-value 1 (read-header db))) (values (make-hash-table :test 'equal))
        (source (getf plan :source)))
    (when (= 1 (totals-version counts)) (error "Reimport for per-patient observation counts"))
    (when source
      (map-postings db source (lambda (id) (incf (gethash id values 0))) :per-event t)
      (read-header db))
    (patient-rows db counts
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
      (let ((predicate (membership db plan)))
        (patient-rows db (nth-value 1 (read-header db))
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
