(in-package #:cqlbase)

;; (test-import WORK) writes synthetic inputs under the directory WORK and
;; checks the JSON reader and the importer. Load it after src/import.lisp.
;; The gzip program compresses some inputs, so the decoder meets streams that
;; this code did not write.

(defmacro check-error (text &body body)
  "Check that BODY fails with TEXT in the message."
  (let ((actual (gensym "ACTUAL")))
    `(let ((,actual (handler-case (progn ,@body nil) (error (cause) (princ-to-string cause)))))
       (assert (and ,actual (search ,text ,actual)) () "Expected ~S, got ~S" ,text ,actual))))

(defun test-json ()
  (let* ((text (format nil " {\"a\": [1, -0, 2.50, 1E2, true, false, null, {}, []],~C~C\"b\":\"x\\u00b5\\ud83d\\ude00\\/\\n\\\"\"} "
                       #\Return #\Tab))
         (tree (parse-document text))
         (a (gethash "a" tree)))
    (assert (= 2 (hash-table-count tree)))
    (assert (vectorp a))
    (assert (equalp (subseq a 0 7) (vector 1 0 2.5d0 100d0 'yason:true 'yason:false :null)))
    (assert (and (typep (aref a 2) 'double-float) (typep (aref a 3) 'double-float)))
    (assert (zerop (hash-table-count (aref a 7))))
    (assert (equalp #() (aref a 8)))
    (assert (equal (gethash "b" tree)
                   (format nil "x~C~C/~%\"" (code-char #xB5) (code-char #x1F600)))))
  ;; Doubles must be the nearest ones, whatever the reader's default format is.
  (loop for (text value) in '(("0.1" 0.1d0) ("10.10" 10.1d0) ("1.7976931348623157e308" 1.7976931348623157d308)
                              ("9007199254740993.0" 9007199254740992d0) ("5e-324" 4.9406564584124654d-324)
                              ("1e-999999999999" 0d0) ("0e999999999999" 0d0) ("-1.5e+1" -15d0)
                              ("9223372036854775807" 9223372036854775807)
                              ("-9223372036854775808" -9223372036854775808))
        do (assert (eql value (aref (parse-document (format nil "[~A]" text)) 0)) () text))
  (dolist (text (list "" " " "1" "\"a\"" "null" "{" "[" "[1" "[1,]" "[,1]" "[1 2]" "{}{}" "[]x" "{\"a\"}"
                      "{\"a\":}" "{\"a\":1,}" "{a:1}" "{'a':1}" "{\"a\":1 \"b\":2}" "[01]" "[-]" "[+1]" "[.5]"
                      "[1.]" "[1e]" "[1e+]" "[0x1]" "[NaN]" "[Infinity]" "[tru]" "[True]" "[nulll]"
                      "[\"a]" "[\"\\x\"]" "[\"\\u12g4\"]" "[\"\\u12\"]" "[\"\\u0000\"]" "[\"\\ud800\"]"
                      "[\"\\ud800\\u0041\"]" "[\"\\udc00\"]" "[1e400]" "[-1e400]" "[1e999999999999]"
                      "[9223372036854775808]" "[-9223372036854775809]" "[//
1]" (format nil "[\"~C\"]" #\Tab) (format nil "[\"~C\"]" #\Nul) (format nil "~C[]" #\Nul)
                      (format nil "~C[]" (code-char #xFEFF)) (format nil "[~C]" (code-char #xA0))
                      (format nil "[~C]" (code-char #x661))))
    (check-error "Invalid JSON" (parse-document text)))
  (dolist (text '("{\"a\":1,\"a\":1}" "{\"a\":1,\"\\u0061\":2}" "[{\"b\":{\"\":1,\"c\":2,\"\":3}}]"))
    (check-error "duplicate key" (parse-document text)))
  ;; Large objects check keys through an index. Try repeats on both sides of it.
  (flet ((object (keys) (format nil "{~{\"k~D\":0~^,~}}" keys)))
    (loop for n from 1 to 40 for keys = (loop for i below n collect i) do
      (assert (= n (hash-table-count (parse-document (object keys)))))
      (dolist (key (list 0 (floor n 2) (1- n)))
        (check-error "duplicate key" (parse-document (object (append keys (list key))))))))
  (flet ((nested (n) (concatenate 'string (make-string n :initial-element #\[)
                                  (make-string n :initial-element #\]))))
    (assert (parse-document (nested +json-depth+)))
    (check-error "nested too deeply" (parse-document (nested (1+ +json-depth+))))
    (check-error "nested too deeply" (parse-document (nested 1000000)))))

(defun substitute-text (new old text)
  (let ((at (search old text)))
    (concatenate 'string (subseq text 0 at) new (subseq text (+ at (length old))))))

(defun import-octets (&rest parts)
  (apply #'concatenate 'octets
         (mapcar (lambda (part)
                   (if (stringp part) (sb-ext:string-to-octets part :external-format :utf-8) part))
                 parts)))

(defun import-lines (&rest lines) (import-octets (format nil "~{~A~%~}" lines)))

(defun write-input (path octets)
  (with-open-file (out path :direction :output :if-exists :supersede :element-type '(unsigned-byte 8))
    (write-sequence octets out))
  (namestring path))

(defun gzip-octets (octets work)
  (let ((plain (merge-pathnames "to-compress" work)) (packed (merge-pathnames "compressed" work)))
    (write-input plain octets)
    (uiop:run-program (list "gzip" "-nc" (namestring plain)) :output packed)
    (with-open-file (in packed :element-type '(unsigned-byte 8))
      (let ((result (make-input-octets (file-length in)))) (read-sequence result in) result))))

(defun staged-rows (path)
  ;; UIOP's line reader would drop a carriage return.
  (with-open-file (in path :external-format :utf-8)
    (loop for row = (read-line in nil) while row collect row)))

(defun changed (octets index &optional (mask 1))
  "A copy with one octet changed. A negative INDEX counts from the end."
  (let ((copy (copy-seq octets)) (index (if (minusp index) (+ (length octets) index) index)))
    (setf (aref copy index) (logxor mask (aref copy index)))
    copy))

(defun test-import (work)
  "Check the importer under the directory WORK. Return T, or signal an error."
  (test-json)
  (let* ((work (uiop:ensure-directory-pathname work))
         (staging (merge-pathnames "staged" work))
         (tab (string #\Tab))
         (patient "{\"resourceType\":\"Patient\",\"id\":\"A\"}")
         (patients (import-lines patient))
         (observation "{\"resourceType\":\"Observation\",\"id\":\"o1\",\"subject\":{\"reference\":\"Patient/A\"},~
                       \"code\":{\"coding\":[{\"system\":\"s\",\"code\":\"c\"}]}~@[,~A~]}"))
    (labels ((observation (&optional extra) (format nil observation extra))
             (run (octets &key (name "input.ndjson") retain)
               (when (probe-file staging) (delete-file staging))
               (import-files (list (write-input (merge-pathnames name work) octets))
                             staging :retain retain))
             (rows (octets &rest options)
               (apply #'run octets options)
               (staged-rows staging))
             (extra (text)
               (let ((row (find #\X (rows (import-lines patient (observation text)))
                                :key (lambda (row) (char row 0))))
                     (key (format nil "Xs~Ac~AA~Ao1" tab tab tab)))
                 (assert (uiop:string-prefix-p key row))
                 (subseq row (length key))))
             (reject (problem octets &key (name "input.ndjson") retain)
               (check-error name (run octets :name name :retain retain))
               (check-error problem (run octets :name name :retain retain)))
             (reject-line (problem line &key retain)
               (reject (format nil "input.ndjson:2: ~A" problem) (import-lines patient line)
                       :retain retain)))
      ;; Projection. Quantities keep their source digits and lose only whitespace.
      (assert (equal "" (extra nil)))
      (assert (equal (format nil "~A2026-01-01" tab) (extra "\"effectiveDateTime\":\"2026-01-01\"")))
      (assert (equal (format nil "~Aunsupported" tab) (extra "\"effectivePeriod\":{}")))
      (assert (equal (format nil "~A~A{\"value\":10.10,\"unit\":\"a b\\\" \\\\\",\"x\":[1E5,{}]}" tab tab)
                     (extra (format nil "\"valueQuantity\" : { \"value\" : 10.10,~A\"unit\":\"a b\\\" \\\\\" , \"x\":[ 1E5, { } ] }" tab))))
      (assert (equal (format nil "~A~A{}" tab tab) (extra "\"valueQuantity\":{}")))
      ;; Only the resource's own quantity counts.
      (assert (equal "" (extra "\"component\":[{\"valueQuantity\":{\"value\":1}}]")))
      (let ((counts (run (import-lines patient (observation) "{\"resourceType\":\"x y\"}"
                                       (substitute-text "Condition" "Observation" (observation))))))
        (assert (equal '(1 1 1 2 1)
                       (list (totals-patients counts) (totals-observations counts) (totals-conditions counts)
                             (totals-codings counts) (totals-skipped counts)))))
      ;; Bad resources name their line.
      (reject-line "Invalid JSON" "")
      (reject-line "Invalid JSON" "{\"resourceType\":\"Patient\",\"id\":\"B\",}")
      (reject-line "Invalid JSON" "{\"resourceType\":\"Patient\",\"id\":\"B\",\"id\":\"B\"}")
      (reject-line "Missing resourceType" "{}")
      (reject-line "Missing resourceType" "[]")
      (reject-line "resourceType must be a string" "{\"resourceType\":1}")
      (reject-line "Missing id" "{\"resourceType\":\"Patient\"}")
      (reject-line "Invalid FHIR id" "{\"resourceType\":\"Patient\",\"id\":\"a_b\"}")
      (reject-line "Expected a relative Patient/id" (substitute-text "Group/A" "Patient/A" (observation)))
      (reject-line "Missing subject" (substitute-text "other" "subject" (observation)))
      (reject-line "Missing coding" (substitute-text "other" "coding" (observation)))
      (reject-line "Expected a non-empty Observation.code.coding"
                   (substitute-text "[]" "[{\"system\":\"s\",\"code\":\"c\"}]" (observation)))
      (reject-line "Expected a non-empty effectiveDateTime" (observation "\"effectiveDateTime\":null"))
      (check-error "No patients" (run (import-lines "{\"resourceType\":\"Basic\"}")))
      ;; Lines. Accept CRLF and a missing final newline, and reject bad UTF-8.
      (assert (equal '("PA") (rows (subseq patients 0 (1- (length patients))))))
      (dolist (bad '((#xFF) (#xC3) (#xC0 #x80) (#xED #xA0 #x80) (#xF4 #x90 #x80 #x80) (#xE2 #x82)))
        (reject ":2: " (import-octets patients "{\"resourceType\":\"" bad (import-lines "\"}"))))
      ;; Retained lines of every type. An ordinary import ignores their IDs.
      (let* ((spaced (format nil "{ \"id\" : \"b.1-\",~A\"resourceType\":\"Basic\", \"x\":\"µ😀\\u00b5\", \"n\":1.50 }~C"
                             tab #\Return))
             (lines (list patient spaced (observation)))
             (input (apply #'import-lines lines)))
        (assert (equal (loop for line in lines for key in '("Patient/A" "Basic/b.1-" "Observation/o1")
                             collect (format nil "R~A~A~A" key tab line))
                       (remove #\R (rows input :retain t) :test-not #'eql :key (lambda (row) (char row 0)))))
        (assert (equal (rows input)
                       (remove #\R (rows input :retain t) :key (lambda (row) (char row 0))))))
      (loop for (problem line) in '(("Missing id" "{\"resourceType\":\"Basic\"}")
                                    ("Invalid FHIR id" "{\"resourceType\":\"Basic\",\"id\":\"a/b\"}")
                                    ("Invalid resourceType" "{\"resourceType\":\"basic\",\"id\":\"a\"}")
                                    ("Invalid resourceType" "{\"resourceType\":\"Ba/sic\",\"id\":\"a\"}")
                                    ("Invalid resourceType" "{\"resourceType\":\"Élan\",\"id\":\"a\"}"))
            do (reject-line problem line :retain t)
               (run (import-lines patient line)))
      (flet ((typed (n) (import-lines patient (format nil "{\"resourceType\":\"~A\",\"id\":\"a\"}"
                                                      (make-string n :initial-element #\T)))))
        (run (typed 64) :retain t)
        (reject "Invalid resourceType" (typed 65) :retain t))
      ;; Lines that end around a block boundary, and one that spans blocks.
      (flet ((padded (size)
               (format nil "{\"resourceType\":\"Basic\",\"id\":\"p\",\"x\":\"~A\"}"
                       (make-string size :initial-element #\λ))))
        (loop with fixed = (length (import-lines (padded 0)))
              for size from (- (floor (- +input-block+ fixed) 2) 2)
              repeat 5
              do (loop for prefix in '("" " ") for line = (concatenate 'string prefix (padded size))
                       do (assert (equal (list (format nil "RBasic/p~A~A" tab line)
                                               (format nil "RPatient/A~A~A" tab patient) "PA")
                                         (rows (import-lines line patient) :retain t)))))
        (let* ((state (sb-ext:seed-random-state 79))
               (noise (map-into (make-string 300000) (lambda () (code-char (+ 35 (random 50 state))))))
               (input (apply #'import-lines patient (padded 200000)
                             (format nil "{\"resourceType\":\"Basic\",\"id\":\"n\",\"x\":\"~A\"}" noise)
                             (loop repeat 3000 collect (padded (random 40 state)))))
               (expected (rows input :retain t)))
          ;; Stored, fixed and dynamic blocks, longer than any buffer.
          (assert (equal expected (rows (gzip-octets input work) :name "input.ndjson.gz" :retain t)))))
      ;; Gzip members. The optional header fields come from RFC 1952.
      (let* ((name "input.ndjson.gz")
             (packed (gzip-octets patients work))
             (basic (gzip-octets (import-lines "{\"resourceType\":\"Basic\"}") work))
             (body (subseq packed 10))
             (fields (import-octets '(#x1F #x8B 8 #x1C 0 0 0 0 0 3) '(3 0 1 0 2) "name" '(0) "note" '(0) body)))
        (dolist (good (list packed (import-octets packed basic) (import-octets basic basic packed)
                            (import-octets (gzip-octets (import-octets) work) packed)
                            (import-octets packed '(0 0 0)) fields))
          (assert (equal '("PA") (rows good :name name))))
        ;; A line may continue in the next member.
        (assert (equal '("PA") (rows (import-octets (gzip-octets (subseq patients 0 9) work)
                                                    (gzip-octets (subseq patients 9) work))
                                     :name name)))
        ;; Empty stored blocks, as sync flushes write them. Input blocks must be
        ;; free to end anywhere inside their headers.
        (loop for shift below 5
              for flushed = (import-octets '(#x1F #x8B 8 8 0 0 0 0 0 3) (make-string shift :initial-element #\n) '(0)
                                           (loop repeat 30000 append '(0 0 0 #xFF #xFF)) body)
              do (assert (equal '("PA") (rows flushed :name name))))
        (reject "Corrupt gzip" (import-octets (subseq packed 0 10) '(0 0 0 #xFF #xFE) body) :name name)
        (reject "Corrupt gzip" (import-octets (subseq packed 0 10) '(7)) :name name)
        (loop for n from 0 below (length packed)
              do (reject "Truncated gzip" (subseq packed 0 n) :name name)
                 (when (plusp n)
                   (reject "Truncated gzip" (import-octets packed (subseq packed 0 n)) :name name)))
        (reject "checksum" (changed packed -8) :name name)
        (reject "checksum" (changed packed -5 #x80) :name name)
        (reject "Invalid gzip length" (changed packed -4) :name name)
        (reject "Invalid gzip length" (changed packed -1) :name name)
        (reject "checksum" (import-octets packed (changed basic -8)) :name name)
        (reject "Not a gzip stream" (import-octets packed "x") :name name)
        (reject "Not a gzip stream" patients :name name)
        (reject "Unexpected data" (import-octets packed '(0 0) packed) :name name)
        (reject "compression method" (changed packed 2) :name name)
        (reject "Unsupported gzip flags" (changed packed 3 #x20) :name name)
        (reject "header checksum" (import-octets (subseq packed 0 3) '(2) (subseq packed 4 10) '(0 0) body)
                :name name))
      (dolist (name '("input.ndjson" "input.ndjson.gz" "to-compress" "compressed" "staged"))
        (uiop:delete-file-if-exists (merge-pathnames name work)))
      t)))
