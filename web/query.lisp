(in-package #:playground)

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
(defstruct dataset id title file people counts ids)
(defstruct program source plan elm)
(defstruct answer dataset source rows integer-p millis elm)
(defvar *datasets*)
(defvar *templates*)
(defvar *recent* nil)
(defvar *cache-lock* (sb-thread:make-mutex))
(defvar *compiler-lock* (sb-thread:make-mutex))
(defvar *query-slots* (sb-thread:make-semaphore :count 4))

(define-condition query-error (simple-error) ())
(defun fail (message &rest args)
  (error 'query-error :format-control message :format-arguments args))

(defun data-file (key suffix)
  ;; Called only with names from the two fixed lists below.
  (merge-pathnames (make-pathname :name key :type suffix) *data-dir*))

(defun find-example (id)
  (or (assoc id *examples* :test #'equal) (first *examples*)))

(defun find-dataset (id)
  (or (find id *datasets* :key #'dataset-id :test #'equal)
      (fail "Choose a dataset from the list.")))

(defun make-query (source text)
  (let* ((tree (engine::parse-document text))
         (plan (engine::resolve-plan tree "Result")))
    (make-program :source source :elm text :plan plan)))

(defun normalize-source (source)
  (string-trim '(#\Space #\Tab #\Newline #\Return) (remove #\Return source)))

(defun load-data ()
  (setf *datasets*
        (loop for (key name) in '(("synthea" "Synthea") ("clinical" "Clinical cases")
                                   ("fixture" "Five patients"))
              for file = (data-file key "db")
              when (probe-file file)
                collect
                (with-open-file (db file :external-format :utf-8)
                  (let* ((counts (nth-value 1 (engine::read-header db)))
                         (people (engine::read-elm (data-file key "json")))
                         (ids (loop for id being the hash-keys of people collect id)))
                    (assert (= (length ids) (engine::totals-patients counts)))
                    (make-dataset :id key :title name :file file :counts counts
                                  :people people :ids (sort ids #'string<))))))
  (find-dataset "fixture")
  (find-dataset "clinical")
  (setf *templates*
        (loop for (key) in *examples*
              for file = (format nil "web/examples/~A.cql" key)
              collect (cons key (make-query (normalize-source (uiop:read-file-string file))
                                            (uiop:read-file-string (data-file key "json")))))))

(defun check-source (source)
  (unless (<= 1 (length source) 4096)
    (fail "Enter a CQL library of up to 4,096 characters."))
  ;; A fixed header prevents arbitrary model and library resolution. No server
  ;; paths or extra includes are accepted, including those hidden in comments.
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
        (or (sb-thread:with-mutex (*compiler-lock* :wait-p nil)
              (multiple-value-bind (json diagnostics status)
                  (uiop:run-program '("./web/translate") :input (make-string-input-stream source)
                                    :output :string :error-output :string :ignore-error-status t)
                (unless (zerop status)
                  (fail "Could not translate this CQL. ~A"
                        (if (and (plusp (length diagnostics)) (not (search "/tmp/" diagnostics)))
                            diagnostics "Check the syntax or reset the example.")))
                (let ((entry (make-query source json)))
                  (sb-thread:with-mutex (*cache-lock*)
                    (push entry *recent*)
                    (when (> (length *recent*) 24) (setf *recent* (butlast *recent*))))
                  entry)))
            (fail "The translator is busy. Run the query again in a few seconds.")))))

(defun execute-query (ds source)
  (unless (sb-thread:try-semaphore *query-slots*)
    (fail "The console is busy. Try again in a few seconds."))
  (unwind-protect
       (let* ((source (normalize-source source))
              (program (compile-source source))
              (plan (program-plan program))
              (numbers (eq (getf plan :operation) :observation-count))
              (start (get-internal-real-time))
              (values (with-open-file (db (dataset-file ds) :external-format :utf-8)
                        (if numbers (engine::observation-counts db nil plan) (engine::cohort db plan))))
              (elapsed (- (get-internal-real-time) start))
              (rows (if numbers
                        (loop for id in (dataset-ids ds) collect (cons id (gethash id values)))
                        (let ((matches (make-hash-table :test 'equal)))
                          (map nil (lambda (id) (setf (gethash id matches) t)) values)
                          (loop for id in (dataset-ids ds) collect (cons id (gethash id matches)))))))
         (make-answer :dataset ds :source source :rows rows :integer-p numbers
                      :millis (* 1000.0 (/ elapsed internal-time-units-per-second))
                      :elm (program-elm program)))
    (sb-thread:signal-semaphore *query-slots*)))

(defun display-value (value)
  (case value ((t) "true") ((nil) "false") (otherwise (princ-to-string value))))

(defun visible-rows (result all filter)
  (let ((people (dataset-people (answer-dataset result))))
    (loop for (id . value) in (answer-rows result)
          when (and (or all value)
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
