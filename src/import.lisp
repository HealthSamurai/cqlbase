(in-package #:cqlbase)

;; Yason 0.7.6 accepts trailing commas, duplicate keys and trailing input.
;; Check the whole document with Jansson before decoding fields in Lisp.
(sb-alien:load-shared-object "libjansson.so.4")
(sb-alien:define-alien-routine ("json_loads" json-loads) sb-sys:system-area-pointer
  (text sb-alien:c-string) (flags sb-alien:unsigned-long) (error sb-sys:system-area-pointer))
(sb-alien:define-alien-routine ("json_delete" json-delete) sb-alien:void
  (object sb-sys:system-area-pointer))

(defun parse-document (text)
  (when (find #\Nul text) (error "NUL in JSON input"))
  (let ((object (json-loads text 1 (sb-sys:int-sap 0)))) ; JSON_REJECT_DUPLICATES
    (when (zerop (sb-sys:sap-int object))
      (error "Invalid JSON document or duplicate key"))
    (json-delete object))
  (yason:parse text :json-arrays-as-vectors t :json-nulls-as-keyword t
                    :json-booleans-as-symbols t))

(defstruct totals (patients 0) (observations 0) (codings 0) (skipped 0))

(defun field (object name)
  (unless (hash-table-p object) (error "Expected an object containing ~A" name))
  (or (gethash name object) (error "Missing ~A" name)))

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

(defun import-resource (resource rows counts)
  "Emit sortable keys for validation and one posting per original Coding."
  (let ((type (token (field resource "resourceType") "resourceType")))
    (cond
      ((equal type "Patient")
       (format rows "P~A~%" (check-id (field resource "id")))
       (incf (totals-patients counts)))
      ((equal type "Observation")
       (let ((id (check-id (field resource "id")))
             (patient (patient-id (field (field resource "subject") "reference")))
             (codings (field (field resource "code") "coding")))
         (unless (and (vectorp codings) (not (stringp codings)) (plusp (length codings)))
           (error "Expected a non-empty Observation.code.coding array"))
         (format rows "O~A~%P~A~C~A~%" id patient #\Tab id)
         (loop for coding across codings
               for system = (token (field coding "system") "Coding.system")
               for code = (token (field coding "code") "Coding.code")
               do (format rows "X~A~C~A~C~A~C~A~%" system #\Tab code #\Tab patient #\Tab id)
                  (incf (totals-codings counts)))
         (incf (totals-observations counts))))
      (t (incf (totals-skipped counts))))))

(defun read-ndjson (path rows counts)
  (let ((line-number 0))
    (flet ((consume (input)
             (loop for line = (progn (incf line-number) (read-line input nil))
                   while line
                   do (import-resource (parse-document line) rows counts))))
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
