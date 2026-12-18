(in-package #:playground)

(defun param (name &optional (default ""))
  (or (ht:post-parameter name) default))

(defparameter *data-dir*
  (uiop:ensure-directory-pathname (or (uiop:getenv "CQLBASE_DATA") "build/web")))
(defparameter *examples*
  '(("calcium" "Calcium test" "test-tube-diagonal" "CalciumTest")
    ("hemoglobin" "Hemoglobin test" "droplet" "HemoglobinTest")
    ("missing" "Missing calcium test" "circle-minus" "MissingCalcium")
    ("counts" "Observation count" "hash" "ObservationCount")
    ("diagnosis" "Diabetes diagnosis" "stethoscope" "DiabetesDiagnosis" :clinical)
    ("high" "High calcium" "chart-no-axes-column-increasing" "HighCalcium" :clinical)
    ("gap" "Diabetes care gap" "clipboard-list" "CareGap" :clinical)))
(defparameter *population-examples*
  '(("weight" "Weight ≥ 90 kg" "user-round" "Weight")
    ("distribution" "Weight distribution" "chart-no-axes-column-increasing" "Distribution")
    ("repeat-weight" "Repeated high weight" "layers-3" "RepeatedWeight")
    ("repeat-calcium" "Repeated high calcium" "test-tube-diagonal" "RepeatedCalcium")
    ("rare-code" "Rare code" "search" "RareCode")))
(defstruct dataset id title database people counts ids)
(defun population-p (ds) (equal (dataset-id ds) "million"))
(defstruct program source plan elm)
(defstruct answer dataset source rows show-all-p millis elm plan matches bins events)
(defvar *datasets*)
(defvar *measure* nil)
(defvar *templates*)
(defvar *recent* nil)
(defvar *cache-lock* (sb-thread:make-mutex))
(defvar *query-slots* (sb-thread:make-semaphore :count 4))

(define-condition query-error (simple-error) ())
(defun fail (message &rest args)
  (error 'query-error :format-control message :format-arguments args))

(defun data-file (key suffix)
  ;; Called only with names from the two fixed lists below.
  (merge-pathnames (make-pathname :name key :type suffix) *data-dir*))

(defun find-example (id &optional (examples *examples*))
  (or (assoc id examples :test #'equal) (first examples)))

(defun find-dataset (id)
  (or (find id *datasets* :key #'dataset-id :test #'equal)
      (fail "Choose a dataset from the list.")))

(defun make-query (source)
  (handler-case
      (multiple-value-bind (plan elm) (engine:prepare-cql source "Result")
        (make-program :source source :plan plan
                      :elm (with-output-to-string (out)
                             (yason:encode elm (yason:make-json-output-stream out :indent 2)))))
    (engine:cql-error (e) (fail "Could not translate this CQL. ~A" e))))

(defun normalize-source (source)
  (string-trim '(#\Space #\Tab #\Newline #\Return) (remove #\Return source)))

(defun load-data ()
  (setf *datasets*
        (loop for (key name) in '(("synthea" "Synthea") ("clinical" "Clinical cases")
                                   ("fixture" "Five patients"))
              for file = (data-file key "db")
              when (probe-file file)
                collect
                (let ((db (engine:open-database file)))
                  (let* ((counts (engine::database-counts db))
                         (people (engine::read-elm (data-file key "json")))
                         (ids (loop for id being the hash-keys of people collect id)))
                    (assert (= (length ids) (engine::totals-patients counts)))
                    (make-dataset :id key :title name :database db :counts counts
                                  :people people :ids (sort ids #'string<))))))
  (find-dataset "fixture")
  (find-dataset "clinical")
  (let ((file (data-file "million" "db")))
    (when (probe-file file)
      (let ((db (engine:open-database file)))
        (assert (= 1000000 (engine::totals-patients (engine::database-counts db))))
        (setf *datasets*
              (append *datasets*
                      (list (make-dataset :id "million" :title "Population" :database db
                                          :counts (engine::database-counts db))))))))
  (setf *templates*
        (loop for (key) in (append *examples* *population-examples*)
              for file = (format nil "web/examples/~A.cql" key)
              collect (cons key (make-query (normalize-source (uiop:read-file-string file)))))))

(defun check-source (source)
  (unless (<= 1 (length source) 4096)
    (fail "Enter a CQL library of up to 4,096 characters."))
  ;; Keep the example header stable. The compiler never loads arbitrary includes.
  (let ((rest source))
    (dolist (line '("library Playground version '1.0.0'" "using FHIR version '4.0.1'"
                    "include FHIRHelpers version '4.0.1' called FHIRHelpers"))
      (unless (and (uiop:string-prefix-p line rest)
                   (> (length rest) (length line))
                   (eql (char rest (length line)) #\Newline))
        (fail "Keep the first three lines of the example unchanged. Edit the expression below them."))
      (setf rest (subseq rest (1+ (length line)))))
    (when (or (cl-ppcre:scan "(?i)include|\\busing\\b|\\blibrary\\b" rest)
              (find-if (lambda (c) (and (< (char-code c) 32)
                                        (not (member c '(#\Newline #\Tab))))) rest))
      (fail "Use the supplied FHIR model and FHIRHelpers include only."))
    (unless (cl-ppcre:scan "\\bdefine\\s+Result\\s*:" rest)
      (fail "Name the expression to run “Result”, for example define Result: Count([Observation])."))
    (when (or (> (length (cl-ppcre:all-matches-as-strings "(?i)\\bdefine\\b" rest)) 4)
              (> (length (cl-ppcre:all-matches-as-strings "(?i)\\b(and|or|not|exists)\\b" rest)) 14)
              (> (count #\( rest) 50))
      (fail "Use a shorter query with at most four definitions."))))

(defun cached (source)
  (or (loop for (nil . entry) in *templates* when (equal source (program-source entry)) return entry)
      (sb-thread:with-mutex (*cache-lock*)
        (find source *recent* :test #'equal :key #'program-source))))

(defun compile-source (source)
  (or (cached source)
      (progn
        (check-source source)
        (let ((entry (make-query source)))
          (sb-thread:with-mutex (*cache-lock*)
            (push entry *recent*)
            (when (> (length *recent*) 24) (setf *recent* (butlast *recent*))))
          entry))))

(declaim (ftype function person-view))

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

(defun population-answer (ds program)
  (let* ((db (dataset-database ds))
         (plan (program-plan program))
         (expr (engine::prepared-query-expression plan))
         (read (engine::selection-plan expr))
         (histogram (eq (engine:query-result-type plan) :integer)))
    (unless (and read (member (getf read :operation)
                              '(:exists-observation :observation-count :count-at-least)))
      (fail "Use exists, Count or Count(…) >= 2 with one Observation code on this dataset."))
    (let* ((info (engine:explain-query db plan :count (not histogram)))
           (start (get-internal-real-time)))
      (multiple-value-bind (matches bins events)
          (if histogram
              (engine::call-with-reader db (lambda (reader) (population-distribution reader read)))
              (engine:execute-query db plan :count t))
        (make-answer :dataset ds :source (program-source program) :plan info
                     :matches matches :bins bins :events events :elm (program-elm program)
                     :millis (* 1000.0 (/ (- (get-internal-real-time) start)
                                         internal-time-units-per-second)))))))

(defun execute-query (ds source &optional patient)
  (unless (sb-thread:try-semaphore *query-slots*)
    (fail "The console is busy. Try again in a few seconds."))
  (unwind-protect
       (let* ((source (normalize-source source))
              (program (compile-source source))
              (plan (program-plan program)))
         (when (population-p ds)
           (return-from execute-query (population-answer ds program)))
         (when patient
           (return-from execute-query (person-view ds plan patient)))
         (let* ((start (get-internal-real-time))
                (values (engine:execute-query (dataset-database ds) plan :values t))
                (elapsed (- (get-internal-real-time) start))
                (rows (loop for id in (dataset-ids ds) collect (cons id (gethash id values)))))
           (make-answer :dataset ds :source source :rows rows
                        :show-all-p (not (eq (engine:query-result-type plan) :boolean))
                        :millis (* 1000.0 (/ elapsed internal-time-units-per-second))
                        :elm (program-elm program)
                        :plan (engine:explain-query (dataset-database ds) plan :values t))))
    (sb-thread:signal-semaphore *query-slots*)))

(defun display-value (value)
  (case value ((t) "true") ((nil) "false") (:null "null") (otherwise (princ-to-string value))))

(defun visible-rows (result all filter)
  (let ((people (dataset-people (answer-dataset result))))
    (loop for (id . value) in (answer-rows result)
          when (and (or all (answer-show-all-p result) (eq t value))
                    (or (zerop (length filter))
                        (search filter id :test #'char-equal)
                        (search filter (gethash "name" (gethash id people)) :test #'char-equal)))
            collect (cons id value))))

(defun export-csv (rows)
  ;; Snapshot IDs are FHIR IDs. Only IDs with the literal Patient/ prefix
  ;; and typed values are exported. There are no user-supplied CSV fields.
  (with-output-to-string (out)
    (format out "patient,result~C~%" #\Return)
    (loop for (id . value) in rows do
      (format out "Patient/~A,~A~C~%" id (display-value value) #\Return))))
