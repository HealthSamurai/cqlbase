(in-package #:playground)

;; Only the registry owns these paths. Every request reopens the durable store.
;; Keep one cursor and the small, displayable history under the session lock.
(defconstant +live-writes+ 32)
(defconstant +live-resources+ 24)
(defconstant +live-bytes+ 4096)
(defstruct sandbox root cursor revision records history expression (prior-writes 0))
(defparameter *live-examples*
  '(("Calcium test" "exists [Observation: Code '17861-6' from LOINC]")
    ("Missing calcium test" "not exists [Observation: Code '17861-6' from LOINC]")
    ("Repeated observations" "Count([Observation]) >= 2")
    ("Diabetes diagnosis" "exists [Condition: Code 'E11.9' from ICD]")))

(defun live-source (expression)
  (concatenate 'string
    "library Playground version '1.0.0'
using FHIR version '4.0.1'
include FHIRHelpers version '4.0.1' called FHIRHelpers
codesystem LOINC: 'http://loinc.org'
codesystem ICD: 'http://hl7.org/fhir/sid/icd-10-cm'
context Patient
define Result:
  " expression))

(defun demo-observation (id patient)
  (format nil "{\"resourceType\":\"Observation\",\"id\":\"~A\",\"status\":\"final\",\"subject\":{\"reference\":\"Patient/~A\"},\"code\":{\"coding\":[{\"system\":\"http://loinc.org\",\"code\":\"17861-6\"}]}}" id patient))

(defun demo-condition (id ref)
  (format nil "{\"resourceType\":\"Condition\",\"id\":\"~A\",\"subject\":{\"reference\":\"~A\"},\"code\":{\"coding\":[{\"system\":\"http://hl7.org/fhir/sid/icd-10-cm\",\"code\":\"E11.9\"}]}}" id ref))

(defun demo-patient (id)
  (format nil "{\"resourceType\":\"Patient\",\"id\":\"~A\"}" id))

;; Each Playground write changes one resource. Keep its exact text before and after the commit.
(defstruct generation label description count rows changes resource)

(defun entered-p (change)
  (and (eq t (getf change :after)) (not (eq t (getf change :before)))))
(defun left-p (change)
  (and (eq t (getf change :before)) (not (eq t (getf change :after)))))

(defun apply-changes (rows changes)
  "Advance a copy of the subscribed snapshot and check it against the feed."
  (let ((next (make-hash-table :test 'equal)))
    (maphash (lambda (id value) (setf (gethash id next) value)) rows)
    (dolist (change changes next)
      (let ((id (getf change :patient)) (after (getf change :after)))
        (assert (eq (getf change :before) (gethash id next :absent)))
        (if (eq after :absent) (remhash id next) (setf (gethash id next) after))))))

(defun live-records (root)
  (engine:with-store (db root)
    (let ((records nil))
      (engine::map-originals db (lambda (key json) (push (cons key json) records)))
      (values (nreverse records) (engine:database-generation db)))))

(defun build-sandbox (directory &key (expression (second (first *live-examples*))) records (prior-writes 0))
  (let* ((root (merge-pathnames (format nil "~A/" (live-nonce)) directory))
         (input (merge-pathnames "seed.ndjson" directory))
         (ready nil))
    (unwind-protect
         (progn
           (with-open-file (out input :direction :output :if-exists :supersede)
             (dolist (json (if records (mapcar #'cdr records)
                               (list (demo-observation "original" "A") (demo-observation "test" "C")
                                     (demo-condition "diabetes" "Patient/B")
                                     (demo-patient "A") (demo-patient "B") (demo-patient "C"))))
               (write-line json out)))
           (engine:create-store root (list input))
           (engine:with-live-database (live root :durable t)
             (engine:materialize-cql live "cohort" (live-source expression) "Result")
             (multiple-value-bind (rows cursor count) (engine:subscribe-view live "cohort")
               (let ((records (live-records root)))
                 (setf ready
                       (make-sandbox :expression expression :prior-writes prior-writes
                         :root root :revision (live-nonce) :cursor cursor :records records
                         :history (list (make-generation :label "Initial snapshot"
                                         :description (format nil "~D patient~:P · ~D clinical record~:P"
                                                              (hash-table-count rows)
                                                              (- (length records) (hash-table-count rows)))
                                         :rows rows :count count))))))))
      (unless ready (uiop:delete-directory-tree root :validate t :if-does-not-exist :ignore)))))

(defun live-number (box) (1- (length (sandbox-history box))))

(defun session-writes (box) (+ (sandbox-prior-writes box) (live-number box)))

(defun reset-sandbox (session &optional expression)
  ;; A view's definition is immutable. Start a fresh cursor over the saved
  ;; resources and only switch once the new subscription has succeeded.
  (let* ((old (live-session-data session))
         (directory (live-session-directory session))
         (new (if expression
                  (build-sandbox directory :expression expression :records (sandbox-records old)
                                           :prior-writes (session-writes old))
                  (build-sandbox directory))))
    (setf (live-session-data session) new)
    (uiop:delete-directory-tree (sandbox-root old) :validate t)
    new))

(defun watch-expression (session text)
  (let* ((expression (normalize-source text))
         (source (live-source expression)))
    (when (or (zerop (length expression)) (cl-ppcre:scan "(?i)\\bdefine\\b" expression))
      (fail "Enter just the expression after define Result."))
    (check-source source)
    (unless (eq :boolean (engine:query-result-type (program-plan (make-query source))))
      (fail "A cohort needs true or false per patient. Try Count([Observation]) >= 2."))
    (unless (equal expression (sandbox-expression (live-session-data session)))
      (handler-case (reset-sandbox session expression)
        (error (cause)
          (if (search "No Condition coverage" (princ-to-string cause))
              (fail "Create a Condition before watching diagnoses.")
              (error cause)))))))

(defun record-text (key records)
  (cdr (assoc key records :test #'equal)))

(defun sync-sandbox (box)
  ;; Recover the display even if a request disconnected after its commit.
  ;; A session admits one writer and every write changes exactly one record.
  (let ((root (sandbox-root box)))
    (multiple-value-bind (page cursor)
        (engine:view-changes root "cohort" (sandbox-cursor box) :limit 1)
      (when page
        (multiple-value-bind (records number) (live-records root)
          (let* ((entry (first page))
                 (last (first (sandbox-history box)))
                 (changes (getf entry :changes))
                 (rows (apply-changes (generation-rows last) changes))
                 (old (sandbox-records box))
                 (key (or (car (find-if (lambda (item)
                                          (not (equal (cdr item) (record-text (car item) old))))
                                        records))
                          (car (find-if-not (lambda (item) (record-text (car item) records)) old))))
                 (before (record-text key old)) (after (record-text key records))
                 (step (make-generation :label (cond ((null before) "Created")
                                                     ((null after) "Deleted") (t "Updated"))
                                        :rows rows :changes changes :count (getf entry :after-count)
                                        :resource (list key before after))))
            (assert (and key (= number (getf entry :generation) (1+ (live-number box)))))
            (assert (= (generation-count step)
                       (loop for value being the hash-values of rows count (eq t value))))
            (setf (sandbox-history box) (cons step (sandbox-history box))
                  (sandbox-revision box) (live-nonce)
                  (sandbox-records box) records
                  (sandbox-cursor box) cursor))))))
  box)

(defun live-json-lines (text)
  ;; Format compact JSON without a numeric or string round trip. Bound nesting
  ;; before the engine's recursive parser sees user input.
  (let ((depth 0) (quoted nil) (escaped nil) (lines nil)
        (out (make-string-output-stream)))
    (labels ((finish ()
               (let ((line (get-output-stream-string out)))
                 (when (plusp (length line))
                   (push (format nil "~VA~A" (* 2 depth) "" line) lines)))))
      (loop for c across text do
        (cond (quoted
               (write-char c out)
               (cond (escaped (setf escaped nil)) ((char= c #\\) (setf escaped t))
                     ((char= c #\") (setf quoted nil))))
              ((char= c #\") (write-char c out) (setf quoted t))
              ((find c "{[")
               (write-char c out) (finish)
               (when (> (incf depth) 16) (fail "Use at most 16 nested objects or arrays.")))
              ((find c "}]")
               (finish)
               (when (minusp (decf depth)) (fail "Invalid JSON. Check the closing brackets."))
               (write-char c out))
              ((char= c #\,) (write-char c out) (finish))
              ((char= c #\:) (write-string ": " out))
              (t (write-char c out))))
      (finish)
      (nreverse lines))))

(defun live-json (text)
  (format nil "~{~A~^~%~}" (live-json-lines text)))

(defun live-input (json records)
  (when (> (length (sb-ext:string-to-octets json :external-format :utf-8)) +live-bytes+)
    (fail "The resource exceeds 4 KiB. Shorten the JSON and try again."))
  (let* ((text (engine::compact-json json 0 (length json)))
         (lines (live-json-lines text))
         (item (handler-case (engine::parse-document json)
                 (error () (fail "Invalid JSON. Check the quotes, commas and field names."))))
         (type (engine::j item "resourceType"))
         (id (engine::j item "id")))
    (unless (member type '("Patient" "Observation" "Condition") :test #'equal)
      (fail "Use a Patient, Observation or Condition resource."))
    (handler-case (engine::check-id id)
      (error () (fail "Use an id of 1–64 letters, digits, hyphens or periods.")))
    (when (and (equal type "Observation")
               (not (member (engine::j item "status")
                            '("registered" "preliminary" "final" "amended" "corrected"
                              "cancelled" "entered-in-error" "unknown") :test #'equal)))
      (fail "Set a valid Observation status, for example \"final\"."))
    (unless (equal type "Patient")
      (let ((ref (engine::j (engine::j item "subject") "reference")))
        (unless (and (stringp ref) (uiop:string-prefix-p "Patient/" ref) (record-text ref records))
          (fail "Set subject.reference to an existing Patient/id in this database.")))
      (when (and (equal type "Observation") (not (hash-table-p (engine::j item "code"))))
        (fail "An Observation needs a code object.")))
    ;; Keep a saved resource small enough to submit from the formatted editor.
    (when (> (length (sb-ext:string-to-octets (format nil "~{~A~^~%~}" lines)
                                              :external-format :utf-8))
             +live-bytes+)
      (fail "Formatted JSON is too long. Use fewer fields."))
    (values (format nil "~A/~A" type id) text)))

(defun write-sandbox (box action key json)
  (let* ((records (sandbox-records box))
         (old (record-text key records))
         (create (equal action "create"))
         (delete (equal action "delete")))
    (unless (member action '("create" "update" "delete") :test #'equal) (fail "Unknown operation."))
    (when (>= (session-writes box) +live-writes+) (fail "This session has 32 commits. Reset to start again."))
    (unless (or create old) (fail "Select an existing resource."))
    (when (and create (>= (length records) +live-resources+))
      (fail "This database holds up to 24 resources. Delete a resource or reset."))
    (multiple-value-bind (id text)
        (if delete (values key nil) (live-input json records))
      (cond ((and create (record-text id records)) (fail "This resource already exists. Choose a new id."))
            ((and (not create) (not (equal key id))) (fail "Keep resourceType and id unchanged when editing."))
            ((equal old text) (fail "No changes to save. Edit a field first.")))
      (let ((change (cond (create (engine:insert-resource text))
                          (delete (engine:delete-resource id))
                          (t (engine:replace-resource id text)))))
        (engine:with-live-database (live (sandbox-root box) :durable t)
          (handler-case (engine:apply-batch live (list change))
            (error (cause)
              (let ((message (princ-to-string cause)))
                (cond ((search "Unresolved Patient/" message)
                       (fail "Move or delete this patient’s linked resources first."))
                      ((search "No Condition coverage" message)
                       (fail "The live query requires at least one Condition. Change the query first."))
                      ((search "at least one Patient" message) (fail "Keep at least one patient."))
                      ((or (search "Coding" message) (search "coding" message))
                       (fail "Check code.coding. Use an array of objects with system and code."))
                      (t (error cause))))))
          (sync-sandbox box)
          (assert (equalp (engine:view-result live "cohort")
                          (generation-rows (first (sandbox-history box)))))))
      (unless delete id))))
