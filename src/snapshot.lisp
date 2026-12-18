(in-package #:cqlbase)

;; The first line holds the file size, directory offset and resource counts.
;; Then come sorted patient IDs, runs of patient/observation pairs, and the
;; directory mapping each (system, code) to a byte offset and a row count.
(defconstant +header-width+ 128)

(defun write-header (stream size index counts)
  (let ((text (format nil "CQLbase/1 ~D ~D ~D ~D ~D ~D" size index
                      (totals-patients counts) (totals-observations counts)
                      (totals-codings counts) (totals-skipped counts))))
    (when (> (length text) +header-width+) (error "Snapshot header overflow"))
    (file-position stream 0)
    (format stream "~vA~%" +header-width+ text)))

(defun read-header (stream)
  (file-position stream 0)
  (destructuring-bind (version size index patients observations codings skipped)
      (uiop:split-string (string-right-trim " " (read-line stream)) :separator " ")
    (unless (and (equal version "CQLbase/1") (= (parse-integer size) (file-length stream))
                 (<= (file-position stream) (parse-integer index) (file-length stream)))
      (error "Invalid or incomplete CQLbase snapshot"))
    (values (parse-integer index)
            (make-totals :patients (parse-integer patients)
                         :observations (parse-integer observations)
                         :codings (parse-integer codings)
                         :skipped (parse-integer skipped)))))

(defun write-rows (input db directory)
  ;; Bytewise sorting places a Patient key before its tab-delimited references.
  ;; It also groups identical IDs, and patients within each coding pair.
  (let (observation patient current-key start (n 0))
    (flet ((finish-group ()
             (when current-key
               (format directory "~A~C~D~C~D~%" current-key #\Tab start #\Tab n))))
      (loop for row = (read-line input nil) while row do
        (ecase (char row 0)
          (#\O
           (when (equal row observation) (error "Duplicate Observation/~A" (subseq row 1)))
           (setf observation row))
          (#\P
           (let* ((tab (position #\Tab row)) (id (subseq row 1 tab)))
             (cond (tab
                    (unless (equal id patient)
                      (error "Unresolved Patient/~A in Observation/~A" id (subseq row (1+ tab)))))
                   ((equal id patient) (error "Duplicate Patient/~A" id))
                   (t (setf patient id) (write-line id db)))))
          (#\X
           (let* ((end (position #\Tab row :start (1+ (position #\Tab row))))
                  (key (subseq row 1 end)))
             (unless (equal key current-key)
               (finish-group)
               (setf current-key key start (file-position db) n 0))
             (incf n)
             (write-line row db :start (1+ end))))))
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

(defun locate-group (db offset plan)
  (file-position db offset)
  (loop for row = (read-line db nil) while row do
    (destructuring-bind (system code start n)
        (uiop:split-string row :separator '(#\Tab))
      (when (and (equal system (getf plan :system)) (equal code (getf plan :code)))
        (return (values (parse-integer start) (parse-integer n)))))))

(defun map-matches (db plan function &optional patient)
  "Visit each matching patient once. Check any requested patient against the full population."
  (unless (eq (getf plan :operation) :exists-observation)
    (error "Unsupported plan ~S" plan))
  (multiple-value-bind (offset counts) (read-header db)
    (when (and patient
               (not (loop repeat (totals-patients counts) thereis (equal patient (read-line db)))))
      (error "Unknown Patient/~A" patient))
    (multiple-value-bind (start n) (locate-group db offset plan)
      (when start
        (file-position db start)
        (loop with previous = nil repeat n
              for row = (read-line db)
              for id = (subseq row 0 (position #\Tab row))
              unless (equal previous id)
                do (setf previous id)
                   (when (or (null patient) (equal patient id))
                     (funcall function id)))))))

(defun evaluate-patient (db plan patient)
  (map-matches db plan (lambda (id)
                         (declare (ignore id))
                         (return-from evaluate-patient t))
               patient)
  nil)

(defun cohort (db plan)
  (let ((ids nil))
    (map-matches db plan (lambda (id) (push id ids)))
    (coerce (nreverse ids) 'vector)))

(defun cohort-count (db plan)
  (let ((count 0))
    (map-matches db plan (lambda (id) (declare (ignore id)) (incf count)))
    count))
