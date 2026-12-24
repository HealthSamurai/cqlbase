(in-package #:cqlbase-console)

(defun param (name &optional (default ""))
  (or (ht:post-parameter name) default))

(defvar *path*)
(defvar *store-p*)
(defvar *db*)
(defparameter *examples*
  (loop for (key title icon) in
        '(("counts" "Observation count" "hash")
          ("calcium" "Calcium test" "test-tube-diagonal")
          ("weight" "Weight ≥ 90 kg" "user-round")
          ("diagnosis" "Diabetes diagnosis" "stethoscope"))
        collect (list key title icon
                      (uiop:read-file-string (format nil "web/examples/~A.cql" key)))))

(defstruct answer source definition rows show-all-p millis elm plan matches bins events)

(defun source ()
  (string-trim '(#\Space #\Tab #\Newline #\Return) (remove #\Return (param "source"))))

(defun definition ()
  (string-trim '(#\Space #\Tab) (param "definition" "Result")))

(defun display-value (value)
  (if (eq value :absent) "—"
      (with-output-to-string (out) (yason:encode (engine::json-result value) out))))

(defun visible-rows (result all filter)
  (loop for (id . value) in (answer-rows result)
        when (and (or all (answer-show-all-p result) (eq t value))
                  (search filter id :test #'char-equal))
          collect (cons id value)))

(defun population-distribution (db read)
  ;; The compact snapshot orders distinct events by patient. Close each
  ;; patient's count as soon as the ID changes, including the final run.
  (let* ((counts (engine::database-counts db))
         (source (getf read :source))
         (bins (make-array 6 :initial-element 0))
         (matches 0) (events 0))
    (flet ((record (n)
             (when (plusp n)
               (incf matches)
               (incf events n)
               (incf (aref bins (min n 5))))))
      (if source
          (let ((previous nil) (hits 0))
            (engine::map-postings db source
              (lambda (id)
                (unless (equal id previous)
                  (record hits)
                  (setf previous id hits 0))
                (incf hits))
              :per-event t)
            (record hits))
          (engine::map-current-patients db counts
            (lambda (id n) (declare (ignore id)) (record n)))))
    (setf (aref bins 0) (- (engine::totals-patients counts) matches))
    (values matches bins events)))

(defun run-query ()
  (multiple-value-bind (plan elm) (engine:prepare-cql (source) (definition))
    (let* ((summary (equal (param "mode") "summary"))
           (boolean (eq (engine:query-result-type plan) :boolean))
           (read (and summary (not boolean)
                      (engine::selection-plan (engine::prepared-query-expression plan))))
           (result (make-answer
                    :source (source) :definition (definition) :show-all-p (not boolean)
                    :elm (with-output-to-string (out)
                           (yason:encode elm (yason:make-json-output-stream out :indent 2)))
                    :plan (engine:explain-query *db* plan :count (and summary boolean)
                                                          :values (not summary))))
           (start (get-internal-real-time))
           (values nil))
      (cond
        ((not summary)
         (setf values (engine:execute-query *db* plan :values t)))
        (boolean (setf (answer-matches result) (engine:execute-query *db* plan :count t)))
        ((and read (eq (getf read :operation) :observation-count))
         (setf (values (answer-matches result) (answer-bins result) (answer-events result))
               (engine::call-with-reader *db* (lambda (db) (population-distribution db read)))))
        (t (error "Summary supports Boolean expressions and Observation counts. Select Patients for other results.")))
      (setf (answer-millis result)
            (* 1000.0 (/ (- (get-internal-real-time) start) internal-time-units-per-second)))
      (when values
        (setf (answer-rows result)
              (sort (loop for id being the hash-keys of values using (hash-value value)
                          collect (cons id value))
                    #'string< :key #'car)))
      result)))
