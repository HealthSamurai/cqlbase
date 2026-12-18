(in-package #:cqlbase)

(defstruct totals (version 2) (patients 0) (observations 0) (conditions 0) (codings 0) (skipped 0))

(defun field (object name)
  (let ((member (json-member object name)))
    (unless member (error "Missing ~A" name))
    (cdr member)))

(defun string-field (object name)
  (let ((value (field object name)))
    (if (stringp value) value (error "~A must be a string" name))))

(defun token (text name)
  (unless (and (stringp text) (plusp (length text))
               (every (lambda (c) (>= (char-code c) 32)) text))
    (error "Expected a non-empty ~A without control characters" name))
  text)

(defun check-id (id)
  (declare (optimize (speed 3)))
  (unless (and (stringp id) (<= 1 (length id) 64)
               (loop for c across id
                     always (or (char<= #\a c #\z) (char<= #\A c #\Z)
                                (char<= #\0 c #\9) (char= c #\.) (char= c #\-))))
    (error "Invalid FHIR id ~S" id))
  id)

(defun check-type-name (type)
  (unless (and (<= 1 (length type) 64) (char<= #\A (char type 0) #\Z)
               (every (lambda (c) (or (char<= #\a c #\z) (char<= #\A c #\Z) (char<= #\0 c #\9)))
                      type))
    (error "Invalid resourceType ~S" type))
  type)

(defun patient-id (reference)
  (unless (and (stringp reference) (uiop:string-prefix-p "Patient/" reference))
    (error "Expected a relative Patient/id reference, got ~S" reference))
  (check-id (subseq reference 8)))

(defun event-fields (resource line quantity)
  "QUANTITY holds the bounds of valueQuantity in LINE."
  ;; Keep missing values distinct from unsupported choice types. Quantity
  ;; JSON preserves the individual fields without a second FHIR decode.
  (let* ((date (json-member resource "effectiveDateTime"))
         (instant (cond ((some (lambda (k) (json-member resource k))
                               '("effectivePeriod" "effectiveTiming" "effectiveInstant")) "unsupported")
                        (date (token (cdr date) "effectiveDateTime"))
                        (t ""))))
    (cond (quantity
           (format nil "~C~A~C~A" #\Tab instant #\Tab
                   (compact-json line (car quantity) (cdr quantity))))
          ((plusp (length instant)) (format nil "~C~A" #\Tab instant))
          (t ""))))

(defun resource-codings (resource sparse)
  ;; A retained resource is still retrievable without a usable Coding.
  ;; Never create a posting from a code and a system in different entries.
  (let ((code (json-member resource "code")))
    (when (and code (not (listp (cdr code)))) (error "Expected a code object"))
    (if (and sparse (not (json-member (cdr code) "coding")))
        nil
        (field (field resource "code") "coding"))))

(defun import-resource (line rows counts &key retain (sparse retain))
  "Emit sortable keys for validation and one posting per original Coding.
With RETAIN, also emit the source line under its type and ID."
  (multiple-value-bind (resource quantity) (parse-json line "valueQuantity")
    (let ((type (token (string-field resource "resourceType") "resourceType")))
      (when retain
        (format rows "R~A/~A~C~A~%" (check-type-name type)
                (check-id (string-field resource "id")) #\Tab line))
      (cond
        ((equal type "Patient")
         (format rows "P~A~%" (check-id (string-field resource "id")))
         (incf (totals-patients counts)))
        ((member type '("Observation" "Condition") :test #'equal)
         (let* ((obs (equal type "Observation"))
                (extra (if obs (event-fields resource line quantity) ""))
                (id (check-id (string-field resource "id")))
                (patient (patient-id (string-field (field resource "subject") "reference")))
                (codings (resource-codings resource sparse)))
           (unless (or (and sparse (null codings))
                       (and (simple-vector-p codings) (plusp (length codings))))
             (error "Expected a non-empty ~A.code.coding array" type))
           (format rows "~C~A~%P~A~C~A/~A~%" (if obs #\O #\C) id patient #\Tab type id)
           (loop for coding across (or codings #())
                 do (unless (listp coding) (error "Expected a Coding object"))
                    (flet ((part (name label)
                             (when (or (not sparse) (json-member coding name))
                               (token (string-field coding name) label))))
                      (let ((system (part "system" "Coding.system"))
                            (code (part "code" "Coding.code")))
                        (when (and system code)
                          (format rows "~C~A~C~A~C~A~C~A~A~%" (if obs #\X #\Y)
                                  system #\Tab code #\Tab patient #\Tab id extra)
                          (incf (totals-codings counts))))))
           (if obs (incf (totals-observations counts)) (incf (totals-conditions counts)))))
        (t (incf (totals-skipped counts)))))))

;;; Input arrives in fixed blocks. Only the current line may grow beyond one.

(defconstant +input-block+ 65536)

(defun make-input-octets (size) (make-array size :element-type '(unsigned-byte 8)))

(defstruct (source (:constructor make-source (stream)))
  stream (block (make-input-octets +input-block+) :type octets)
  (pos 0 :type fixnum) (end 0 :type fixnum)
  ;; Bits read ahead of the decoder, lowest first.
  (bits 0 :type (unsigned-byte 32)) (width 0 :type (integer 0 24)))

(defun source-ready-p (source)
  "Read another block when the current one is used up. Return NIL at the end."
  (or (< (source-pos source) (source-end source))
      (plusp (setf (source-pos source) 0
                   (source-end source) (read-sequence (source-block source) (source-stream source))))))

(defun source-octet (source)
  (unless (source-ready-p source) (error "Truncated gzip stream"))
  (prog1 (aref (source-block source) (source-pos source)) (incf (source-pos source))))

;;; Gzip decoding (RFC 1951 and 1952). The decoder pulls octets as it needs
;;; them, so a block boundary in the input can fall anywhere. Chipz loses its
;;; place when one splits a stored block's header, and rejects valid files.

(defmacro code-vector (&rest values)
  `(coerce '(,@values) '(simple-array (unsigned-byte 16) (*))))

(deftype code-table () '(simple-array (unsigned-byte 16) (*)))

(defparameter *length-bases*
  (code-vector 3 4 5 6 7 8 9 10 11 13 15 17 19 23 27 31 35 43 51 59 67 83 99 115 131 163 195 227 258))
(defparameter *length-extra-bits*
  (code-vector 0 0 0 0 0 0 0 0 1 1 1 1 2 2 2 2 3 3 3 3 4 4 4 4 5 5 5 5 0))
(defparameter *distance-bases*
  (code-vector 1 2 3 4 5 7 9 13 17 25 33 49 65 97 129 193 257 385 513 769 1025 1537 2049 3073
                4097 6145 8193 12289 16385 24577))
(defparameter *distance-extra-bits*
  (code-vector 0 0 0 0 1 1 2 2 3 3 4 4 5 5 6 6 7 7 8 8 9 9 10 10 11 11 12 12 13 13))
(declaim (type code-table *length-bases* *length-extra-bits* *distance-bases* *distance-extra-bits*))

(defun corrupt-gzip () (error "Corrupt gzip data"))

(defun need-bits (source n)
  (declare (type source source) (type (integer 0 16) n) (optimize (speed 2)))
  (loop while (< (source-width source) n) do
    (setf (source-bits source)
          (logior (source-bits source)
                  (ash (the (unsigned-byte 8) (source-octet source)) (source-width source))))
    (incf (source-width source) 8)))

(defun drop-bits (source n)
  (declare (type source source) (type (integer 0 16) n) (optimize (speed 2)))
  (setf (source-bits source) (ash (source-bits source) (- n)))
  (decf (source-width source) n))

(defun take-bits (source n)
  (declare (type source source) (type (integer 0 16) n) (optimize (speed 2)))
  (need-bits source n)
  (prog1 (ldb (byte n 0) (source-bits source)) (drop-bits source n)))

(defun code-table (lengths)
  "Map the next bits of the input to 16 * symbol + code length, or 0 if unused."
  (let* ((counts (make-array 16 :initial-element 0)) (width (reduce #'max lengths))
         (table (make-array (ash 1 width) :element-type '(unsigned-byte 16) :initial-element 0))
         (free (ash 1 width)) (code 0))
    (loop for length across lengths do (incf (aref counts length)))
    (loop for length from 1 to width do (decf free (* (aref counts length) (ash 1 (- width length)))))
    ;; The codes must fill the table. Like zlib, allow no code or a single one.
    (unless (or (zerop free) (zerop width) (= 1 width free)) (corrupt-gzip))
    (loop for length from 1 to width do
      (loop for symbol from 0 for symbol-length across lengths
            when (= symbol-length length) do
              ;; Codes arrive with their first bit lowest.
              (let ((low (loop with low = 0 for i below length
                               do (setf low (+ (* 2 low) (ldb (byte 1 i) code)))
                               finally (return low))))
                (loop for i from low below (length table) by (ash 1 length)
                      do (setf (aref table i) (+ (* 16 symbol) length))))
              (incf code))
      (setf code (* 2 code)))
    table))

(defun read-symbol (source table)
  (declare (type source source) (type code-table table) (optimize (speed 2)))
  (need-bits source (the (integer 0 15) (1- (integer-length (length table)))))
  (let ((entry (aref table (logand (source-bits source) (1- (length table))))))
    (when (zerop entry) (corrupt-gzip))
    (drop-bits source (logand entry 15))
    (ash entry -4)))

(defparameter *fixed-tables*
  (cons (code-table (concatenate 'vector (make-list 144 :initial-element 8) (make-list 112 :initial-element 9)
                                 (make-list 24 :initial-element 7) (make-list 8 :initial-element 8)))
        ;; Symbols 30 and 31 complete the code but have no meaning.
        (code-table (make-array 32 :initial-element 5))))

(defun read-code-tables (source)
  "Read the literal and distance codes of a dynamic block."
  (let* ((literals (+ 257 (take-bits source 5))) (distances (1+ (take-bits source 5)))
         (n (+ 4 (take-bits source 4))) (order (make-array 19 :initial-element 0))
         (total (+ literals distances)) (lengths (make-array total :initial-element 0)) (at 0))
    (when (or (> literals 286) (> distances 30)) (corrupt-gzip))
    (loop repeat n for i in '(16 17 18 0 8 7 9 6 10 5 11 4 12 3 13 2 14 1 15)
          do (setf (aref order i) (take-bits source 3)))
    (let ((table (code-table order)))
      (flet ((fill-run (value count)
               (when (> (+ at count) total) (corrupt-gzip))
               (fill lengths value :start at :end (incf at count))))
        (loop while (< at total) do
          (let ((symbol (read-symbol source table)))
            (case symbol
              (16 (when (zerop at) (corrupt-gzip))
               (fill-run (aref lengths (1- at)) (+ 3 (take-bits source 2))))
              (17 (fill-run 0 (+ 3 (take-bits source 3))))
              (18 (fill-run 0 (+ 11 (take-bits source 7))))
              (t (fill-run symbol 1)))))))
    (when (zerop (aref lengths 256)) (corrupt-gzip))
    (values (code-table (subseq lengths 0 literals)) (code-table (subseq lengths literals)))))

(defun skip-gzip-header (source)
  "Check and skip one member header, including the optional fields of RFC 1952."
  (let ((crc #xFFFFFFFF))
    (labels ((octet ()
               (let ((octet (source-octet source)))
                 (setf crc (logxor (ash crc -8)
                                   (aref *crc-table* (logand #xFF (logxor crc octet)))))
                 octet))
             (short () (+ (octet) (ash (octet) 8)))
             (skip-text () (loop until (zerop (octet)))))
      (unless (and (= (octet) #x1F) (= (octet) #x8B)) (error "Not a gzip stream"))
      (unless (= (octet) 8) (error "Unsupported gzip compression method"))
      (let ((flags (octet)))
        (unless (zerop (logand flags #xE0)) (error "Unsupported gzip flags"))
        (loop repeat 6 do (octet))      ; Modification time, extra flags and OS.
        (when (logtest flags 4) (loop repeat (short) do (octet)))
        (when (logtest flags 8) (skip-text))
        (when (logtest flags 16) (skip-text))
        (when (logtest flags 2)
          (let ((expected (logand #xFFFF (logxor crc #xFFFFFFFF))))
            (unless (= expected (short)) (error "Invalid gzip header checksum"))))))))

(defun inflate-member (source window function)
  "Pass decoded blocks to FUNCTION, then check the CRC-32 and length trailer.
WINDOW also keeps the last 32 KiB for back references."
  (declare (type source source) (type octets window) (type function function)
           (optimize (speed 2)))
  (skip-gzip-header source)
  (let ((at 0) (size 0) (crc #xFFFFFFFF))
    (declare (type (integer 0 #.(expt 2 16)) at) (type (unsigned-byte 62) size)
             (type (unsigned-byte 32) crc))
    (labels ((flush ()
               (setf crc (extend-crc crc window at))
               (incf size at)
               (funcall function window at)
               (setf at 0))
             (put (octet)
               (setf (aref window at) octet)
               (when (= (incf at) +input-block+) (flush)))
             (align () (drop-bits source (logand (source-width source) 7)))
             (word () (logior (the (unsigned-byte 16) (take-bits source 16))
                              (ash (the (unsigned-byte 16) (take-bits source 16)) 16)))
             (copy-stored ()
               (align)
               (let ((word (word)))
                 ;; The second half is the complement of the length.
                 (unless (= #xFFFF (logxor (ldb (byte 16 0) word) (ldb (byte 16 16) word)))
                   (corrupt-gzip))
                 (loop repeat (ldb (byte 16 0) word) do (put (source-octet source)))))
             (extended (bases extra-bits code)
               (declare (type code-table bases extra-bits) (type (unsigned-byte 16) code))
               (unless (< code (length bases)) (corrupt-gzip))
               (+ (aref bases code)
                  (the (unsigned-byte 16) (take-bits source (the (integer 0 13) (aref extra-bits code))))))
             (decode (literals distances)
               (loop
                 (let ((symbol (read-symbol source literals)))
                   (declare (type (unsigned-byte 16) symbol))
                   (cond ((< symbol 256) (put symbol))
                         ((= symbol 256) (return))
                         (t (let* ((length (extended *length-bases* *length-extra-bits* (- symbol 257)))
                                   (distance (extended *distance-bases* *distance-extra-bits*
                                                       (read-symbol source distances))))
                              (when (> distance (+ size at)) (corrupt-gzip))
                              (loop repeat length
                                    do (put (aref window (logand (- at distance) (1- +input-block+))))))))))))
      (loop for last = (= 1 (the bit (take-bits source 1))) do
        (ecase (take-bits source 2)
          (0 (copy-stored))
          (1 (decode (car *fixed-tables*) (cdr *fixed-tables*)))
          (2 (multiple-value-call #'decode (read-code-tables source)))
          (3 (corrupt-gzip)))
        (when last (return)))
      (flush)
      (align)
      (unless (= (word) (logxor crc #xFFFFFFFF)) (error "Invalid gzip checksum"))
      (unless (= (word) (ldb (byte 32 0) size)) (error "Invalid gzip length")))))

(defun map-gzip-blocks (stream function)
  (let ((source (make-source stream)) (output (make-input-octets +input-block+)))
    (loop
      (inflate-member source output function)
      (unless (source-ready-p source) (return))
      ;; Like gzip, accept concatenated members and zero padding at the end.
      (when (zerop (aref (source-block source) (source-pos source)))
        (loop while (source-ready-p source)
              do (unless (zerop (source-octet source)) (error "Unexpected data after gzip stream")))
        (return)))))

(defun map-blocks (path function)
  "Call FUNCTION with a reused octet vector and its end for each decoded block."
  (with-open-file (stream (sb-ext:parse-native-namestring path) :element-type '(unsigned-byte 8))
    (if (uiop:string-suffix-p path ".gz")
        (map-gzip-blocks stream function)
        (loop with block = (make-input-octets +input-block+)
              for end = (read-sequence block stream)
              while (plusp end) do (funcall function block end)))))

(defun map-lines (path function)
  "Call FUNCTION with an octet vector and the bounds of each line in it."
  (let ((pending (make-input-octets +input-block+)) (used 0))
    (declare (type octets pending) (type fixnum used))
    (flet ((keep (block start end)
             (let ((size (+ used (- end start))))
               (when (> size (length pending))
                 (setf pending (replace (make-input-octets (* 2 size)) pending :end2 used)))
               (replace pending block :start1 used :start2 start :end2 end)
               (setf used size))))
      (map-blocks path
                  (lambda (block end)
                    (declare (type octets block) (type fixnum end))
                    (loop with start of-type fixnum = 0
                          for newline = (position 10 block :start start :end end)
                          while newline
                          do (if (zerop used)
                                 (funcall function block start newline)
                                 (progn (keep block start newline)
                                        (funcall function pending 0 (shiftf used 0))))
                             (setf start (1+ newline))
                          finally (keep block start end))))
      (when (plusp used) (funcall function pending 0 used)))))

(defun read-ndjson (path rows counts &key retain)
  (let ((line-number 0))
    (handler-case
        (map-lines path (lambda (octets start end)
                          ;; Count first, so that bad UTF-8 is reported on its own line.
                          (incf line-number)
                          (import-resource (sb-ext:octets-to-string octets :external-format :utf-8
                                                                           :start start :end end)
                                           rows counts :retain retain)))
      (error (cause) (error "~A:~D: ~A" path line-number cause)))))

(defun ndjson-p (name)
  (or (uiop:string-suffix-p name ".ndjson") (uiop:string-suffix-p name ".ndjson.gz")))

(defun import-files (paths staging &key retain)
  "Write unsorted snapshot rows to STAGING and return the totals. With RETAIN,
add one R row per resource of any type: RType/id, a tab, then the source line."
  (let ((counts (make-totals)))
    (with-open-file (rows staging :direction :output :external-format :utf-8)
      (dolist (path paths)
        (let ((directory (uiop:directory-exists-p path)))
          (if directory
              (let ((files (remove-if-not #'ndjson-p
                                          (mapcar #'namestring (uiop:directory-files directory)))))
                (unless files (error "No NDJSON files in ~A" path))
                (dolist (file files) (read-ndjson file rows counts :retain retain)))
              (progn
                (unless (ndjson-p path) (error "Unsupported input file ~A" path))
                (read-ndjson path rows counts :retain retain))))))
    (when (zerop (totals-patients counts)) (error "No patients imported"))
    counts))
