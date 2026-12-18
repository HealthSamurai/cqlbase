(in-package #:cqlbase)

;;; Load after tests/import.lisp and tests/planner.lisp, then run
;;; (TEST-INCREMENTAL-ORACLE WORK) from the repository root.
;;;
;;; The model is a table of raw JSON text by Type/id. Expected answers come from
;;; Yason and the Lisp predicates in PLANNER-QUERIES, then from a clean import of
;;; the same text. Only the public API is used, so the storage layout is free.

(defparameter +oracle-seed+ 103)
(defparameter +oracle-batches+ 64)
;; Prefixes, punctuation that sorts next to "/", case and the length limit.
(defparameter +oracle-patients+
  (list "A" "AA" "A-1" "A.1" "A1" "B" "C" "D" "P1" "P10" "a" (make-string 64 :initial-element #\Z)))
(defparameter +oracle-common+ (list +planner-loinc+ +planner-common+))
(defparameter +oracle-other+ (list +planner-other+ +planner-common+))
(defparameter +oracle-rare+ (list +planner-loinc+ "rare"))
(defparameter +oracle-icd+ (list +planner-icd+ "E11.9"))

;;; Raw records. A batch is a list of (operation key json) rows.

(defun oracle-plain (type id &optional (note "one"))
  (format nil "{\"resourceType\":\"~A\", \"id\":\"~A\",\"text\":{\"div\":\"~A\"}}" type id note))

(defun oracle-event (type id patient codings &optional date quantity)
  (format nil "{\"resourceType\":\"~A\",\"id\":\"~A\",\"subject\":{\"reference\":\"Patient/~A\"},~
               \"code\":{\"coding\":[~:{{\"system\":\"~A\",\"code\":\"~A\"}~:^,~}]}~
               ~@[,\"effectiveDateTime\":\"~A\"~]~@[,\"valueQuantity\":~A~]}"
          type id patient codings date quantity))

(defun oracle-amount (value &optional (code "mg/dL"))
  (format nil "{~@[\"value\":~A,~]\"system\":\"~A\"~@[,\"code\":\"~A\"~]}" value +planner-ucum+ code))

(defun oracle-subject (json &optional new)
  "Return the patient ID, or the same text with NEW in its place. NIL without a subject."
  (let* ((at (search "\"Patient/" json)) (start (and at (+ at 9)))
         (end (and at (position #\" json :start start))))
    (cond ((null at) nil)
          (new (concatenate 'string (subseq json 0 start) new (subseq json end)))
          (t (subseq json start end)))))

(defun oracle-keys (table &optional (prefix ""))
  (sort (loop for key being the hash-keys of table when (uiop:string-prefix-p prefix key) collect key)
        #'string<))

(defun oracle-apply (model rows)
  (let ((next (make-hash-table :test 'equal)))
    (maphash (lambda (key json) (setf (gethash key next) json)) model)
    (loop for (op key json) in rows
          do (if (eq op :delete) (remhash key next) (setf (gethash key next) json)))
    next))

(defun oracle-changes (rows)
  (loop for (op key json) in rows
        collect (ecase op (:insert (insert-resource json)) (:replace (replace-resource key json))
                  (:delete (delete-resource key)))))

;;; Every source yields the same ordered list of (label . value).

(defun oracle-expected (model keys queries)
  "Derive exports, lookups and answers from raw text, without the engine."
  (let ((events (make-hash-table :test 'equal)) (sorted (oracle-keys model))
        (ids (loop for key in (oracle-keys model "Patient/") collect (subseq key 8)))
        (uncovered '(:error "No Condition coverage in this snapshot. Import Condition data first.")))
    (dolist (key sorted)
      (let ((patient (oracle-subject (gethash key model))))
        (when patient
          (push (yason:parse (gethash key model) :json-arrays-as-vectors nil) (gethash patient events)))))
    (append
     (list (cons "export" (cons (length sorted) (loop for key in sorted collect (gethash key model)))))
     (loop for key in keys collect (cons key (gethash key model)))
     (loop for (name shape cql oracle) in queries
           for rows = (loop for id in ids collect (cons id (funcall oracle (gethash id events))))
           for hits = (loop for (id . value) in rows when value collect id)
           ;; After the last Condition is gone, a negative answer would be a guess.
           for error = (and (search "Diagnosis" (concatenate 'string name cql))
                            (null (oracle-keys model "Condition/")) uncovered)
           collect (cons (list name :population) (or error (if (eq shape :integer) rows hits)))
           collect (cons (list name :values) (or error rows))
           unless (eq shape :integer) collect (cons (list name :count) (or error (length hits)))
           append (loop for id in +oracle-patients+ for row = (assoc id rows :test #'equal)
                        collect (cons (list name id) (if row (or error (cdr row)) :unknown)))))))

(defun oracle-observe (db keys prepared)
  "Read the same list from DB. Keep an engine error as a value."
  (flet ((ask (query &rest options)
           (handler-case (let ((value (apply #'execute-query db query options)))
                           (if (or (hash-table-p value) (vectorp value)) (planner-rows value) value))
             (unknown-patient () :unknown)
             (error (cause) (list :error (princ-to-string cause))))))
    (append
     (let* ((count nil) (text (with-output-to-string (out) (setf count (export-resources db out)))))
       (list (cons "export" (cons count (butlast (uiop:split-string text :separator '(#\Newline)))))))
     (loop for key in keys collect (cons key (get-resource db key)))
     (loop for (name shape query) in prepared
           collect (cons (list name :population) (ask query))
           collect (cons (list name :values) (ask query :values t))
           unless (eq shape :integer) collect (cons (list name :count) (ask query :count t))
           append (loop for id in +oracle-patients+
                        collect (cons (list name id) (ask query :patient id)))))))

(defun oracle-same (where expected actual)
  (assert (equal (mapcar #'car expected) (mapcar #'car actual)))
  (loop for (label . want) in expected for (nil . got) in actual
        unless (equal want got)
          do (error "Incremental oracle, seed ~D, ~A, ~S:~%expected ~S~%got      ~S"
                    +oracle-seed+ where label want got)))

;;; Random batches that are valid as a whole

(defun oracle-pick (state items) (elt items (random (length items) state)))
(defun oracle-shuffle (state items)
  (mapcar #'cdr (sort (loop for item in items collect (cons (random 1d0 state) item)) #'< :key #'car)))

(defun oracle-random (state type id patient)
  (flet ((pick (&rest items) (oracle-pick state items)))
    (let ((common +oracle-common+) (icd +oracle-icd+))
      (cond ((member type '("Patient" "Encounter") :test #'equal)
             (oracle-plain type id (pick "one" "two" "λ 東京")))
            ((equal type "Condition")
             (oracle-event type id patient
                           (pick (list icd) (list icd icd) `((,+planner-other+ "E11.9") (,+planner-icd+ "X")))))
            (t (oracle-event type id patient
                             (pick (list common) (list common common) (list common +oracle-rare+) (list +oracle-rare+)
                                   (list common +oracle-rare+ +oracle-other+ common)
                                   `(,+oracle-other+ (,+planner-loinc+ "718-7")) `((,+planner-loinc+ "17861")))
                             (pick "2026-01-01T00:00:00.000Z" "2025-12-31T22:00:00-02:00" "2026-06-01T12:00:00Z"
                                   "2025-12-31T23:59:59.999Z" nil)
                             (pick (oracle-amount "10") (oracle-amount "10.0") (oracle-amount "12.5") (oracle-amount "300")
                                   (oracle-amount "9.99")
                                   (oracle-amount "12" "mmol/L") (oracle-amount "12" nil) (oracle-amount nil) nil)))))))

(defun oracle-batch (model state note)
  "Return shuffled rows and call NOTE with the kind of each change."
  (let ((rows nil))
    (labels ((touched (key) (find key rows :key #'second :test #'equal))
             (change (kind op key &optional json) (funcall note kind key) (push (list op key json) rows))
             (patient (&optional except)
               (oracle-pick state (remove except (mapcar (lambda (key) (subseq key 8))
                                                         (oracle-keys (oracle-apply model rows) "Patient/"))
                                          :test #'equal)))
             (remove-patient (id key)
               ;; The patient's events move or disappear in the same batch.
               (let ((events (loop for k in (oracle-keys (oracle-apply model rows))
                                   when (equal id (oracle-subject (gethash k (oracle-apply model rows)))) collect k)))
                 (unless (some #'touched events)
                   (dolist (event events)
                     (if (zerop (random 2 state))
                         (change :orphan :delete event)
                         (change :rehome :replace event (oracle-subject (gethash event model) (patient id)))))
                   (change '(:delete "Patient") :delete key))))
             (mutate (type id &aux (key (format nil "~A/~A" type id)) (old (gethash key model)) (dice (random 8 state)))
               (cond ((touched key))
                     ((null old)
                      (change (list :insert type) :insert key (oracle-random state type id (patient))))
                     ((= dice 0) (change :unchanged :replace key old))
                     ((and (<= dice 4) (equal type "Patient"))
                      (when (> (length (oracle-keys (oracle-apply model rows) "Patient/")) 4) (remove-patient id key)))
                     ((<= dice 2) (change (list :delete type) :delete key))
                     ((and (<= dice 4) (oracle-subject old))
                      (change :move :replace key (oracle-subject old (patient (oracle-subject old)))))
                     (t (change (list :replace type) :replace key (oracle-random state type id (patient)))))))
      (loop repeat (1+ (random 9 state))
            for type = (oracle-pick state '("Patient" "Observation" "Observation" "Observation" "Condition" "Encounter"))
            ;; Events of different types share IDs with each other and with patients.
            do (mutate type (oracle-pick state (if (equal type "Patient") +oracle-patients+
                                                 '("A" "e1" "e10" "e2" "e3" "e4" "e5" "z"))))))
    (if rows (oracle-shuffle state rows) (oracle-batch model state note))))

;;; Hand-written history: rows of changes, then answers that do not use the oracle

(defun oracle-history ()
  (flet ((obs (op id patient codings &rest fields)
           (list op (format nil "Observation/~A" id) (apply #'oracle-event "Observation" id patient codings fields)))
         (plain (op type id) (list op (format nil "~A/~A" type id) (oracle-plain type id)))
         (diagnosis (op patient) (list op "Condition/c1" (oracle-event "Condition" "c1" patient (list +oracle-icd+)))))
    (let ((common +oracle-common+) (june "2026-06-01T12:00:00Z") (ten (oracle-amount "10")))
      `(((,(plain :insert "Patient" "A") ,(plain :insert "Patient" "AA") ,(plain :insert "Patient" "B")
          ,(plain :insert "Patient" "C") ,(obs :insert "o1" "A" (list common) june ten)
          ,(obs :insert "o2" "A" (list common common) june (oracle-amount "9.99"))
          ,(obs :insert "o3" "B" (list +oracle-other+)) ,(diagnosis :insert "B"))
         ("CommonCount" ("A" . 2) ("AA" . 0) ("B" . 0) ("C" . 0)) ("High" "A") ("RepeatCommon" "A")
         ("OtherSystem" "B") ("Gap" "B") ("Total" ("A" . 2) ("AA" . 0) ("B" . 1) ("C" . 0)))
        ;; Two events change patients. Their old owners must lose the answers.
        ((,(plain :insert "Patient" "D") (:delete "Observation/o3") ,(plain :insert "Encounter" "o1")
          ,(obs :replace "o1" "C" (list common) june ten) ,(diagnosis :replace "A"))
         ("CommonCount" ("A" . 1) ("AA" . 0) ("B" . 0) ("C" . 1) ("D" . 0)) ("High" "C") ("RepeatCommon")
         ("OtherSystem") ("Diagnosis" "A") ("Gap") ("Total" ("A" . 1) ("AA" . 0) ("B" . 0) ("C" . 1) ("D" . 0)))
        ;; An event loses its date and quantity but keeps its code.
        ((,(obs :replace "o2" "A" (list common common)) (:delete "Patient/B") ,(plain :replace "Patient" "AA"))
         ("Common" "A" "C") ("Year" "C") ("YearCount" ("A" . 0) ("AA" . 0) ("C" . 1) ("D" . 0)) ("Gap" "A"))
        ;; Old IDs return with new content. The last Condition takes its coverage away.
        (((:delete "Patient/A") (:delete "Condition/c1") (:delete "Observation/o2") ,(plain :insert "Patient" "B")
          ,(obs :insert "o3" "B" (list common +oracle-other+ common)) ,(obs :replace "o1" "C" (list +oracle-rare+)))
         ("CommonCount" ("AA" . 0) ("B" . 1) ("C" . 0) ("D" . 0)) ("Rare" "C") ("High")
         ("NotCommon" "AA" "C" "D") ("Total" ("AA" . 0) ("B" . 1) ("C" . 1) ("D" . 0)))))))

(defun oracle-rejections (db root model good)
  "Place each invalid change before and after GOOD. Nothing may be published."
  (let* ((event (first (oracle-keys model "Observation/"))) (json (gethash event model))
         (owner (oracle-subject json)))
    (loop for (message . bad) in
          `(("Unknown resource" :delete "Observation/absent")
            ("Unknown resource" :replace "Patient/ghost" ,(oracle-plain "Patient" "ghost"))
            ("already exists" :insert ,event ,json)
            ("Unresolved Patient/ghost" :insert nil ,(oracle-event "Observation" "new" "ghost" (list +oracle-common+)))
            ("Unresolved Patient/ghost" :replace ,event ,(oracle-subject json "ghost"))
            (,(format nil "Unresolved Patient/~A" owner) :delete ,(format nil "Patient/~A" owner))
            ("coding" :insert nil ,(oracle-event "Observation" "new" owner nil))
            ("subject" :insert nil ,(oracle-plain "Condition" "new"))
            ("Multiple changes" ,@good)) do
      (dolist (rows (list (list good bad) (list bad good)))
        (check-error message (apply-batch db (oracle-changes rows))))
      (with-store (fresh root) (assert (= (database-generation db) (database-generation fresh)))))))

(defun test-incremental-oracle (work)
  (let* ((state (sb-ext:seed-random-state +oracle-seed+))
         (queries (planner-queries)) (library (planner-library queries))
         (prepared (loop for (name shape) in queries collect (list name shape (prepare-cql library name))))
         (history (oracle-history)) (good (list :insert "Encounter/new" (oracle-plain "Encounter" "new")))
         (model (oracle-apply (make-hash-table) (first (first history))))
         (input (merge-pathnames "oracle.ndjson" work)) (clean (merge-pathnames "oracle-clean.db" work))
         (root nil) (generation 0) (pins nil)
         (seen (make-hash-table :test 'equal)) (met (make-hash-table :test 'equal)))
    (labels ((write-model ()
               (list (planner-write input (oracle-shuffle state (loop for key in (oracle-keys model)
                                                                      collect (gethash key model))))))
             (note (kind key)
               (setf (gethash kind met) t)
               (when (and (gethash key seen) (not (gethash key model))) (setf (gethash :recreated met) t)))
             (check (where &optional compare)
               (dolist (key (oracle-keys model)) (setf (gethash key seen) t))
               (with-store (db root)
                 (assert (= generation (database-generation db)))
                 (let* ((keys (oracle-keys seen)) (actual (oracle-observe db keys prepared)))
                   (oracle-same where (oracle-expected model keys queries) actual)
                   (loop for (name shape) in queries
                         for n = (cdr (assoc (list name :count) actual :test #'equal))
                         when (and (eq shape :some) (integerp n) (plusp n)) do (setf (gethash name met) t))
                   (when compare
                     (import-database clean (write-model) :retain t)
                     (with-database (db clean)
                       (oracle-same (format nil "~A, clean import" where) (oracle-observe db keys prepared) actual))
                     (assert (= (hash-table-count model) (verify-database db :scratch work)))))))
             (pin ()
               (let ((keys (oracle-keys seen)))
                 (push (list (open-store root) generation keys (oracle-expected model keys queries)) pins)))
             (check-pins ()
               (loop for (db at keys expected) in pins do
                 (assert (= at (database-generation db)))
                 (oracle-same (format nil "reader of ~D at ~D" at generation) expected
                              (oracle-observe db keys prepared))))
             (commit (rows &optional before)
               (with-store (db root)
                 (when before (funcall before db))
                 (assert (= (length rows) (apply-batch db (oracle-changes rows))))
                 ;; The writer's handle still reads the old state and cannot write again.
                 (loop for (nil key) in rows do (assert (equal (gethash key model) (get-resource db key))))
                 (assert (handler-case (progn (apply-batch db (oracle-changes rows)) nil) (stale-snapshot () t))))
               (setf model (oracle-apply model rows))
               (incf generation)))
      (setf root (create-store (merge-pathnames "oracle-store/" work) (write-model)))
      (unwind-protect
           (progn
             (loop for (rows . answers) in history for step from 0 do
               (when (plusp step) (commit rows))
               (check (format nil "history ~D" step) t)
               (pin)
               (loop for (name . want) in answers do
                 (planner-compare (format nil "history ~D ~A" step name) want
                                  (lambda () (planner-rows (execute-query (first (first pins))
                                                                          (third (assoc name prepared :test #'equal))))))))
             (loop for step from 1 to +oracle-batches+ for where = (format nil "batch ~D" step) do
               (commit (oracle-batch model state #'note))
               (when (zerop (mod step 9)) (compact-segments root))
               (check where (zerop (mod step 6)))
               (when (zerop (mod step 12)) (check-pins) (pin))
               (when (zerop (mod step 16))
                 ;; The handle that saw every failure must still commit.
                 (commit (list good) (lambda (db)
                                       (oracle-rejections db root model good)
                                       (check (format nil "~A, after rejections" where))))
                 (commit '((:delete "Encounter/new")))
                 (check (format nil "~A, after retry" where))))
             ;; An unsupported date fails a count until its event is deleted. Its patient
             ;; has no other event, so neither scan order nor an early match can hide it.
             (commit `((:insert "Patient/new" ,(oracle-plain "Patient" "new"))
                       (:insert "Observation/new"
                        ,(oracle-event "Observation" "new" "new" (list +oracle-common+) "2026"))))
             (import-database clean (write-model) :retain t)
             (with-database (other clean)
               (with-store (db root)
                 (dolist (reader (list db other))
                   (check-error "Expected full effectiveDateTime"
                     (execute-query reader (third (assoc "YearCount" prepared :test #'equal)))))))
             (commit '((:delete "Observation/new") (:delete "Patient/new")))
             (check "unsupported date removed" t)
             (check-pins)
             ;; A missing kind of change or an always empty query would prove nothing.
             ;; This guard depends on the seed and the number of batches.
             (dolist (kind `(:move :rehome :orphan :unchanged :recreated
                             ,@(loop for type in '("Patient" "Observation" "Condition" "Encounter")
                                     append (loop for op in '(:insert :replace :delete) collect (list op type)))
                             ,@(loop for (name shape) in queries when (eq shape :some) collect name)))
               (assert (gethash kind met) () "Incremental oracle never met ~S" kind)))
        (dolist (pin pins) (close-database (first pin))))))
  t)
