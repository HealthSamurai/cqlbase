(in-package #:cqlbase)

;; Yason 0.7.6 accepts trailing commas, duplicate keys and trailing input.
;; Parse FHIR once with Jansson. Only ELM needs a complete Lisp tree.
(sb-alien:load-shared-object "libjansson.so.4")
(sb-alien:define-alien-routine ("json_loads" json-loads) sb-sys:system-area-pointer
  (text sb-alien:c-string) (flags sb-alien:unsigned-long) (error sb-sys:system-area-pointer))
(sb-alien:define-alien-routine ("json_delete" json-delete) sb-alien:void
  (object sb-sys:system-area-pointer))

(sb-alien:define-alien-routine ("json_object_get" json-get) sb-sys:system-area-pointer
  (object sb-sys:system-area-pointer) (key sb-alien:c-string))
(sb-alien:define-alien-routine ("json_array_size" json-size) sb-alien:unsigned-long
  (array sb-sys:system-area-pointer))
(sb-alien:define-alien-routine ("json_array_get" json-at) sb-sys:system-area-pointer
  (array sb-sys:system-area-pointer) (index sb-alien:unsigned-long))
(sb-alien:define-alien-routine ("json_string_value" json-string) sb-alien:c-string
  (value sb-sys:system-area-pointer))

(defun parse-resource (text)
  (when (find #\Nul text) (error "NUL in JSON input"))
  (let ((object (json-loads text 1 (sb-sys:int-sap 0)))) ; JSON_REJECT_DUPLICATES
    (when (zerop (sb-sys:sap-int object))
      (error "Invalid JSON document or duplicate key"))
    object))

(defun parse-document (text)
  (json-delete (parse-resource text))
  (yason:parse text :json-arrays-as-vectors t :json-nulls-as-keyword t
                    :json-booleans-as-symbols t))

(defstruct totals (version 2) (patients 0) (observations 0) (conditions 0) (codings 0) (skipped 0))

(defun field (object name)
  (let ((value (json-get object name)))
    (when (zerop (sb-sys:sap-int value)) (error "Missing ~A" name))
    value))

(defun string-field (object name)
  (or (json-string (field object name)) (error "~A must be a string" name)))

(defun token (text name)
  (unless (and (stringp text) (plusp (length text))
               (every (lambda (c) (>= (char-code c) 32)) text))
    (error "Expected a non-empty ~A without control characters" name))
  text)

(defun check-id (id)
  (unless (and (stringp id) (<= 1 (length id) 64)
               (every (lambda (c) (or (char<= #\a c #\z) (char<= #\A c #\Z)
                                      (char<= #\0 c #\9) (find c ".-"))) id))
    (error "Invalid FHIR id ~S" id))
  id)

(defun patient-id (reference)
  (unless (and (stringp reference) (uiop:string-prefix-p "Patient/" reference))
    (error "Expected a relative Patient/id reference, got ~S" reference))
  (check-id (subseq reference 8)))

(sb-alien:define-alien-routine ("json_dumps" json-dump) sb-sys:system-area-pointer
  (value sb-sys:system-area-pointer) (flags sb-alien:unsigned-long))
(sb-alien:define-alien-routine ("free" free-json-string) sb-alien:void
  (value sb-sys:system-area-pointer))

(sb-alien:define-alien-routine ("strlen" json-length) sb-alien:unsigned-long
  (value sb-sys:system-area-pointer))

(defun json-text (data)
  (let ((bytes (make-array (json-length data) :element-type '(unsigned-byte 8))))
    (dotimes (i (length bytes)) (setf (aref bytes i) (sb-sys:sap-ref-8 data i)))
    (sb-ext:octets-to-string bytes :external-format :utf-8)))

(defun optional-field (object name)
  (let ((value (json-get object name)))
    (unless (zerop (sb-sys:sap-int value)) value)))

(defun event-fields (resource)
  ;; Keep missing values distinct from unsupported choice types. Quantity
  ;; JSON preserves the individual fields without a second FHIR decode.
  (let* ((date (optional-field resource "effectiveDateTime"))
         (quantity (optional-field resource "valueQuantity"))
         (instant (cond ((some (lambda (k) (optional-field resource k))
                               '("effectivePeriod" "effectiveTiming" "effectiveInstant")) "unsupported")
                        (date (token (json-string date) "effectiveDateTime"))
                        (t ""))))
    (if quantity
        (let ((data (json-dump quantity #x220))) ; JSON_COMPACT | JSON_ENCODE_ANY
          (when (zerop (sb-sys:sap-int data)) (error "Invalid valueQuantity"))
          (unwind-protect
               (format nil "~C~A~C~A" #\Tab instant #\Tab
                       (json-text data))
            (free-json-string data)))
        (if (plusp (length instant)) (format nil "~C~A" #\Tab instant) ""))))

(defun import-resource (resource rows counts)
  "Emit sortable keys for validation and one posting per original Coding."
  (let ((type (token (string-field resource "resourceType") "resourceType")))
    (cond
      ((equal type "Patient")
       (format rows "P~A~%" (check-id (string-field resource "id")))
       (incf (totals-patients counts)))
      ((member type '("Observation" "Condition") :test #'equal)
       (let* ((obs (equal type "Observation"))
              (extra (if obs (event-fields resource) ""))
              (id (check-id (string-field resource "id")))
             (patient (patient-id (string-field (field resource "subject") "reference")))
             (codings (field (field resource "code") "coding")))
         (unless (plusp (json-size codings))
           (error "Expected a non-empty ~A.code.coding array" type))
         (format rows "~C~A~%P~A~C~A/~A~%" (if obs #\O #\C) id patient #\Tab type id)
         (loop for i below (json-size codings)
               for coding = (json-at codings i)
               for system = (token (string-field coding "system") "Coding.system")
               for code = (token (string-field coding "code") "Coding.code")
               do (format rows "~C~A~C~A~C~A~C~A~A~%" (if obs #\X #\Y)
                          system #\Tab code #\Tab patient #\Tab id extra)
                  (incf (totals-codings counts)))
         (if obs (incf (totals-observations counts)) (incf (totals-conditions counts)))))
      (t (incf (totals-skipped counts))))))

(defun read-ndjson (path rows counts)
  (let ((line-number 0))
    (flet ((consume (input)
             (loop for line = (progn (incf line-number) (read-line input nil))
                   while line
                   do (let ((resource (parse-resource line)))
                        (unwind-protect (import-resource resource rows counts)
                          (json-delete resource))))))
      (handler-case
          (if (uiop:string-suffix-p path ".gz")
              (uiop:run-program (list "gzip" "-dc" "--" path)
                                :output #'consume :external-format :utf-8 :error-output :interactive)
              (with-open-file (input (sb-ext:parse-native-namestring path) :external-format :utf-8)
                (consume input)))
        (error (cause) (error "~A:~D: ~A" path line-number cause))))))

(defun ndjson-p (name)
  (or (uiop:string-suffix-p name ".ndjson") (uiop:string-suffix-p name ".ndjson.gz")))

(defun import-files (paths staging)
  (let ((counts (make-totals)))
    (with-open-file (rows staging :direction :output :external-format :utf-8)
      (dolist (path paths)
        (let ((directory (uiop:directory-exists-p path)))
          (if directory
              (let ((files (remove-if-not #'ndjson-p
                                          (mapcar #'namestring (uiop:directory-files directory)))))
                (unless files (error "No NDJSON files in ~A" path))
                (dolist (file files) (read-ndjson file rows counts)))
              (progn
                (unless (ndjson-p path) (error "Unsupported input file ~A" path))
                (read-ndjson path rows counts))))))
    (when (zerop (totals-patients counts)) (error "No patients imported"))
    counts))
