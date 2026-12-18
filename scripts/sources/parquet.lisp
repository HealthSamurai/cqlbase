;;;; Spool a Parquet column of FHIR JSON resources as NDJSON, one file per input.
;;;;
;;;;   sbcl --script scripts/sources/parquet.lisp OUTPUT FILE.parquet... [--batch-rows N]
;;;;
;;;; The decoder reads only the documented layout: one top-level string column
;;;; named resource. It holds one dictionary and one data page at a time.
;;;; Snappy and LZ4 are decoded here. Gzip, Zstandard and Brotli use the system's
;;;; libz.so.1, libzstd.so.1 and libbrotlidec.so.1, loaded only when a file needs them.
(eval-when (:compile-toplevel :load-toplevel :execute)
  (require :sb-posix))

(defpackage #:cqlbase-parquet
  (:use #:cl)
  (:export #:spool-files #:main))
(in-package #:cqlbase-parquet)

(declaim (sb-ext:muffle-conditions sb-ext:compiler-note)
         (optimize (speed 1) (safety 1) (debug 0)))

(deftype octets () '(simple-array (unsigned-byte 8) (*)))
(deftype lengths () '(simple-array (unsigned-byte 32) (*)))

(defconstant +page-limit+ (* 128 1024 1024)
  "Largest compressed or decompressed page. All buffers must fit in a 1 GiB heap.")
(defconstant +element-limit+ 100000 "Most schema elements or row groups in a footer.")
(defconstant +name-limit+ 1024 "Longest column name in octets.")
(defconstant +delta-limit+ (ash 1 24) "Most values in one delta-encoded page.")
(defconstant +json-depth+ 2048 "The nesting limit of the importer.")

;;; Diagnostics never quote source content.

(define-condition source-error (error)
  ((message :initarg :message :reader source-error-message))
  (:report (lambda (cause stream) (write-string (source-error-message cause) stream))))

(define-condition unreadable (source-error) ()
  (:documentation "The file is damaged or uses an unsupported Parquet feature."))

(defun fail (control &rest arguments)
  (error 'source-error :message (apply #'format nil control arguments)))

(defun unreadable (control &rest arguments)
  (error 'unreadable :message (apply #'format nil control arguments)))

;;; Buffers are reused, so a long file does not depend on the collector.

(defun make-octets (size) (make-array size :element-type '(unsigned-byte 8)))

(declaim (type octets *body* *page* *entries* *value* *line*))
(defvar *body* (make-octets 0) "The current page as stored.")
(defvar *page* (make-octets 0) "The current data page, decompressed.")
(defvar *entries* (make-octets 0) "The dictionary page of the current row group.")
(defvar *value* (make-octets 0) "The previous value of an incremental encoding.")
(defvar *line* (make-octets 0) "The current output line.")

(defmacro reserve (place size)
  "Make the buffer in PLACE hold SIZE octets. Its old content may be lost."
  (let ((needed (gensym)))
    `(let ((,needed ,size))
       (when (< (length ,place) ,needed)
         (setf ,place (make-octets 0)
               ,place (make-octets (+ ,needed (min ,needed 1048576)))))
       ,place)))

;;; Strict JSON. Validation works on octets, so numbers and text stay as written.

(defun check-utf-8 (octets start end)
  (declare (type octets octets) (type fixnum start end) (optimize (speed 2)))
  (let ((pos start))
    (declare (type fixnum pos))
    (flet ((more (count low high)
             (declare (type fixnum count low high))
             (unless (and (<= (+ pos count 1) end)
                          (<= low (aref octets (+ pos 1)) high)
                          (loop for i of-type fixnum from 2 to count
                                always (= #x80 (logand #xC0 (aref octets (+ pos i))))))
               (fail "the resource is not UTF-8"))
             (incf pos (1+ count))))
      (loop while (< pos end) do
        (let ((lead (aref octets pos)))
          (cond ((< lead #x80) (incf pos))
                ((<= #xC2 lead #xDF) (more 1 #x80 #xBF))
                ((= lead #xE0) (more 2 #xA0 #xBF))
                ((= lead #xED) (more 2 #x80 #x9F))
                ((<= #xE1 lead #xEF) (more 2 #x80 #xBF))
                ((= lead #xF0) (more 3 #x90 #xBF))
                ((<= #xF1 lead #xF3) (more 3 #x80 #xBF))
                ((= lead #xF4) (more 3 #x80 #x8F))
                (t (fail "the resource is not UTF-8"))))))))

(defun malformed (octets start at)
  (let* ((newline (position 10 octets :start start :end at :from-end t))
         (from (if newline (1+ newline) start)))
    (fail "malformed JSON at line ~D column ~D"
          (1+ (count 10 octets :start start :end at))
          (1+ (count-if-not (lambda (octet) (= #x80 (logand #xC0 octet)))
                            octets :start from :end at)))))

(defun unescape (text)
  "Decode the escapes of a validated JSON string. An unpaired surrogate is kept."
  (let ((pos 0))
    (flet ((unit (at)
             (and (< (1+ at) (length text))
                  (char= #\\ (char text at)) (char= #\u (char text (1+ at)))
                  (parse-integer text :start (+ at 2) :end (+ at 6) :radix 16))))
      (with-output-to-string (out)
        (loop while (< pos (length text)) do
          (let ((char (char text pos)) (high (unit pos)))
            (cond (high
                   (incf pos 6)
                   (let ((low (and (<= #xD800 high #xDBFF) (unit pos))))
                     (cond ((and low (<= #xDC00 low #xDFFF))
                            (incf pos 6)
                            (write-char (code-char (+ #x10000 (ash (- high #xD800) 10)
                                                      (- low #xDC00)))
                                        out))
                           (t (write-char (code-char high) out)))))
                  ((char= char #\\)
                   (let ((escape (char text (1+ pos))))
                     (write-char (case escape
                                   (#\b #\Backspace) (#\f #\Page) (#\n #\Newline)
                                   (#\r #\Return) (#\t #\Tab) (t escape))
                                 out))
                   (incf pos 2))
                  (t (write-char char out) (incf pos)))))))))

(defun check-resource (octets start end)
  "Require one JSON object with unique keys and a string resourceType."
  (declare (type octets octets) (type fixnum start end) (optimize (speed 2)))
  (let ((pos start) (depth 0) (typed nil))
    (declare (type fixnum pos depth))
    (labels
        ((bad () (malformed octets start pos))
         ;; Zero stands for the end. A NUL octet is invalid everywhere too.
         (peek () (if (< pos end) (aref octets pos) 0))
         (skip-space ()
           (loop while (member (peek) '(32 10 13 9)) do (incf pos)))
         (expect (char)
           (unless (= (peek) (char-code char)) (bad))
           (incf pos))
         (skip-string ()
           ;; Return true when the content is plain ASCII without escapes.
           (expect #\")
           (let ((plain t))
             (loop
               (let ((octet (peek)))
                 (cond ((< octet 32) (bad))
                       ((= octet 34) (incf pos) (return plain))
                       ((= octet 92)
                        (setf plain nil)
                        (incf pos)
                        (case (code-char (peek))
                          ((#\" #\\ #\/ #\b #\f #\n #\r #\t) (incf pos))
                          (#\u (incf pos)
                           (loop repeat 4 do
                             (let ((code (peek)))
                               (unless (and (< code 128) (digit-char-p (code-char code) 16))
                                 (bad)))
                             (incf pos)))
                          (t (bad))))
                       (t (when (> octet 127) (setf plain nil))
                          (incf pos)))))))
         (key ()
           (let* ((from (1+ pos)) (plain (skip-string)) (to (1- pos)))
             (declare (type fixnum from to))
             (if plain
                 (let ((text (make-string (- to from))))
                   (loop for i of-type fixnum from from below to
                         for j of-type fixnum from 0
                         do (setf (schar text j) (code-char (aref octets i))))
                   text)
                 (coerce (unescape (sb-ext:octets-to-string octets :start from :end to
                                                                  :external-format :utf-8))
                         '(simple-array character (*))))))
         (digits ()
           (unless (<= 48 (peek) 57) (bad))
           (loop while (<= 48 (peek) 57) do (incf pos)))
         (skip-number ()
           (when (= (peek) 45) (incf pos))
           (if (= (peek) 48) (incf pos) (digits))
           (when (= (peek) 46) (incf pos) (digits))
           (when (member (peek) '(69 101))
             (incf pos)
             (when (member (peek) '(43 45)) (incf pos))
             (digits)))
         (skip-word (word)
           (declare (type simple-string word))
           (loop for char across word do (expect char)))
         (skip-array ()
           (incf pos)
           (skip-space)
           (if (= (peek) 93)
               (incf pos)
               (loop (skip-value)
                     (skip-space)
                     (when (= (peek) 93) (incf pos) (return))
                     (expect #\,)
                     (skip-space))))
         (skip-object ()
           (incf pos)
           (skip-space)
           (if (= (peek) 125)
               (incf pos)
               (let ((keys nil) (seen nil) (count 0))
                 (declare (type fixnum count))
                 (loop
                   (let ((key (key)))
                     (declare (type (simple-array character (*)) key))
                     ;; Index the keys of a large object so that its cost stays linear.
                     (when (if seen
                               (gethash key seen)
                               (loop for other in keys
                                     thereis (string= key (the (simple-array character (*))
                                                               other))))
                       (fail "duplicate key in a JSON object"))
                     (when (= (incf count) 16)
                       (setf seen (make-hash-table :test 'equal))
                       (dolist (other keys) (setf (gethash other seen) t)))
                     (if seen (setf (gethash key seen) t) (push key keys))
                     (skip-space)
                     (expect #\:)
                     (skip-space)
                     (when (and (= depth 1) (= (peek) 34) (string= key "resourceType"))
                       (setf typed t))
                     (skip-value))
                   (skip-space)
                   (when (= (peek) 125) (incf pos) (return))
                   (expect #\,)
                   (skip-space)))))
         (skip-value ()
           (when (> (incf depth) +json-depth+) (bad))
           (case (code-char (peek))
             (#\" (skip-string))
             (#\{ (skip-object))
             (#\[ (skip-array))
             (#\t (skip-word "true"))
             (#\f (skip-word "false"))
             (#\n (skip-word "null"))
             (t (skip-number)))
           (decf depth)))
      (skip-space)
      (let ((object (= (peek) 123)))
        (skip-value)
        (skip-space)
        (when (< pos end) (bad))
        (unless (and object typed)
          (fail "expected a JSON object with a resourceType"))))))

;;; Output

(defvar *output*)
(declaim (type (unsigned-byte 62) *rows*))
(defvar *rows* 0 "The number of rows read from the current file.")

(defmacro with-row (&body body)
  "Count a row and name it in its diagnostics."
  `(progn
     (incf *rows*)
     (handler-case (progn ,@body)
       (source-error (cause) (fail "row ~D: ~A" *rows* cause)))))

(defun write-row (octets start end)
  (declare (type octets octets) (type fixnum start end) (optimize (speed 2)))
  (with-row
    (check-utf-8 octets start end)
    (check-resource octets start end))
  ;; Valid JSON has raw line breaks only between tokens.
  (let ((line (reserve *line* (1+ (- end start)))) (size (- end start)))
    (declare (type octets line) (type fixnum size))
    (loop for i of-type fixnum from start below end
          for j of-type fixnum from 0
          for octet = (aref octets i)
          do (setf (aref line j) (if (or (= octet 10) (= octet 13)) 32 octet)))
    (setf (aref line size) 10)
    (write-sequence line *output* :end (1+ size))))

;;; Input. A source is a section of the file that cannot be read past its end.

(defstruct source stream (pos 0 :type unsigned-byte) (end 0 :type unsigned-byte))

(defun section (stream pos size)
  (file-position stream pos)
  (make-source :stream stream :pos pos :end (+ pos size)))

(defun remaining (source) (- (source-end source) (source-pos source)))

(defun advance (source size)
  (when (> size (remaining source)) (unreadable "truncated data"))
  (incf (source-pos source) size))

(defmacro reading (&body body)
  `(handler-case (progn ,@body)
     (end-of-file () (unreadable "truncated file"))
     (stream-error () (unreadable "read error"))))

(defun source-octet (source)
  (advance source 1)
  (reading (read-byte (source-stream source))))

(defun source-octets (source octets size)
  (advance source size)
  (unless (= size (reading (read-sequence octets (source-stream source) :end size)))
    (unreadable "truncated file")))

(defun skip-octets (source size)
  (advance source size)
  (reading (file-position (source-stream source) (source-pos source))))

;;; Thrift compact protocol. A shape names the wanted fields and everything else
;;; is skipped without being stored, so statistics cannot use much memory.
;;;
;;;   :integer :boolean :name   a scalar
;;;   :variant                  the field number that is set in a union
;;;   (:list shape)             a list of one shape
;;;   (:struct (id name shape)...)  a plist of the wanted fields

(defun source-varint (source)
  (loop with value = 0
        for shift from 0 to 63 by 7
        for octet = (source-octet source)
        do (setf value (logior value (ash (logand octet 127) shift)))
           (when (< octet 128) (return value))
        finally (unreadable "invalid metadata")))

(defun unzigzag (value) (logxor (ash value -1) (- (logand value 1))))

(defun map-fields (source function)
  "Call FUNCTION with the number and wire type of each field of a struct."
  (loop with id = 0
        for octet = (source-octet source)
        until (zerop octet)
        do (let ((delta (ash octet -4)))
             (setf id (if (zerop delta) (unzigzag (source-varint source)) (+ id delta)))
             (funcall function id (logand octet 15)))))

(defun read-list-header (source)
  "Return the number of elements and their wire type."
  (let* ((octet (source-octet source))
         (size (if (= 15 (ash octet -4)) (source-varint source) (ash octet -4))))
    ;; Every element needs at least one octet.
    (when (> size (remaining source)) (unreadable "invalid metadata"))
    (values size (logand octet 15))))

(defun skip-field (source type &key (depth 0) element)
  (when (> depth 32) (unreadable "invalid metadata"))
  (flet ((skip (type) (skip-field source type :depth (1+ depth) :element t)))
    (case type
      ((1 2) (when element (source-octet source)))
      (3 (source-octet source))
      ((4 5 6) (source-varint source))
      (7 (skip-octets source 8))
      (8 (skip-octets source (source-varint source)))
      ((9 10) (multiple-value-bind (size type) (read-list-header source)
                (loop repeat size do (skip type))))
      (11 (let ((size (source-varint source)))
            (when (> size (remaining source)) (unreadable "invalid metadata"))
            (unless (zerop size)
              (let ((types (source-octet source)))
                (loop repeat size do (skip (ash types -4)) (skip (logand types 15)))))))
      (12 (map-fields source (lambda (id type)
                               (declare (ignore id))
                               (skip-field source type :depth (1+ depth)))))
      (t (unreadable "invalid metadata")))))

(defun read-field (source type shape)
  (flet ((require-type (&rest types)
           (unless (member type types) (unreadable "invalid metadata"))))
    (case shape
      (:integer (require-type 4 5 6) (unzigzag (source-varint source)))
      (:boolean (require-type 1 2) (if (= type 1) :true :false))
      (:name
       (require-type 8)
       (let ((size (source-varint source)))
         (when (> size +name-limit+) (unreadable "a name is too long"))
         (let ((octets (make-octets size)))
           (source-octets source octets size)
           (sb-ext:octets-to-string octets :external-format '(:utf-8 :replacement #\?)))))
      (:variant
       (require-type 12)
       (let ((variant 0))
         (map-fields source (lambda (id type)
                              (setf variant id)
                              (skip-field source type)))
         variant))
      (t
       (ecase (first shape)
         (:list
          (require-type 9)
          (multiple-value-bind (size type) (read-list-header source)
            (when (> size +element-limit+)
              (unreadable "more than ~D metadata elements" +element-limit+))
            (loop repeat size collect (read-field source type (second shape)))))
         (:struct
          (require-type 12)
          (let ((fields nil))
            (map-fields source
                        (lambda (id type)
                          (let ((field (assoc id (rest shape))))
                            (if field
                                (setf (getf fields (second field))
                                      (read-field source type (third field)))
                                (skip-field source type)))))
            fields)))))))

(defun read-struct (source shape) (read-field source 12 shape))

(defun size-field (fields name)
  "A required count, size or code."
  (let ((value (getf fields name)))
    (unless (typep value '(unsigned-byte 62)) (unreadable "invalid metadata"))
    value))

(defparameter *footer-shape*
  '(:struct
    (2 :schema (:list (:struct (1 :type :integer) (3 :repetition :integer) (4 :name :name)
                               (5 :children :integer) (6 :converted :integer)
                               (10 :logical :variant))))
    (3 :rows :integer)
    (4 :groups (:list (:struct
                       (1 :columns
                          (:list (:struct
                                  (1 :file :name)
                                  (3 :data (:struct (1 :type :integer) (3 :path (:list :name))
                                                    (4 :codec :integer) (5 :values :integer)
                                                    (7 :size :integer) (9 :start :integer)
                                                    (11 :dictionary :integer)))
                                  (8 :encryption :variant))))
                       (3 :rows :integer))))
    (8 :encryption :variant)))

(defparameter *page-shape*
  '(:struct
    (1 :type :integer) (2 :size :integer) (3 :stored :integer) (4 :crc :integer)
    (5 :v1 (:struct (1 :values :integer) (2 :encoding :integer) (3 :levels :integer)))
    (7 :dictionary (:struct (1 :values :integer) (2 :encoding :integer)))
    (8 :v2 (:struct (1 :values :integer) (3 :rows :integer) (4 :encoding :integer)
                    (5 :levels-size :integer) (6 :repetition-size :integer)
                    (7 :compressed :boolean)))))

;;; Schema

(defun physical-type (element)
  (let ((names #("BOOLEAN" "INT32" "INT64" "INT96" "FLOAT" "DOUBLE" "BYTE_ARRAY"
                 "FIXED_LEN_BYTE_ARRAY"))
        (type (getf element :type)))
    (if (typep type '(integer 0 7)) (aref names type) "UNKNOWN")))

(defun logical-type (element)
  (let ((variant (getf element :logical)) (converted (getf element :converted)))
    (cond (variant
           (if (<= 1 variant 18)
               (aref #("STRING" "MAP" "LIST" "ENUM" "DECIMAL" "DATE" "TIME" "TIMESTAMP"
                       "UNKNOWN" "INT" "UNKNOWN" "JSON" "BSON" "UUID" "FLOAT16" "VARIANT"
                       "GEOMETRY" "GEOGRAPHY")
                     (1- variant))
               "UNKNOWN"))
          ((typep converted '(integer 0 21))
           (aref #("STRING" "MAP" "MAP" "LIST" "ENUM" "DECIMAL" "DATE" "TIME" "TIME"
                   "TIMESTAMP" "TIMESTAMP" "INT" "INT" "INT" "INT" "INT" "INT" "INT" "INT"
                   "JSON" "BSON" "INTERVAL")
                 converted))
          (t "NONE"))))

(defun schema-columns (schema)
  "The (path . element) of each leaf. The first element is the root."
  (let ((rest (rest schema)) (columns nil))
    (labels ((walk (count prefix depth)
               (when (> depth 100) (unreadable "the schema is nested too deeply"))
               (loop repeat count do
                 (let* ((element (or (pop rest) (unreadable "invalid schema")))
                        (name (or (getf element :name) (unreadable "invalid schema")))
                        (path (if prefix (format nil "~A.~A" prefix name) name)))
                   (if (getf element :type)
                       (push (cons path element) columns)
                       (walk (size-field element :children) path (1+ depth)))))))
      (walk (if schema (size-field (first schema) :children) (unreadable "invalid schema"))
            nil 0)
      (when rest (unreadable "invalid schema")))
    (nreverse columns)))

(defun quoted-name (name)
  "Quote a column name in ASCII, so that it cannot control a terminal."
  (let ((quote (if (and (find #\' name) (not (find #\" name))) #\" #\')))
    (with-output-to-string (out)
      (write-char quote out)
      (loop for char across name
            for code = (char-code char)
            do (cond ((or (char= char quote) (char= char #\\)) (format out "\\~A" char))
                     ((= code 9) (write-string "\\t" out))
                     ((= code 10) (write-string "\\n" out))
                     ((= code 13) (write-string "\\r" out))
                     ((<= 32 code 126) (write-char char out))
                     ((< code 256) (format out "\\x~(~2,'0X~)" code))
                     ((< code 65536) (format out "\\u~(~4,'0X~)" code))
                     (t (format out "\\U~(~8,'0X~)" code))))
      (write-char quote out))))

(defun check-schema (schema)
  "Accept only the documented layout and return whether the column is optional.
Flat views have no defined mapping to FHIR."
  (let* ((columns (schema-columns schema))
         (element (cdr (first columns))))
    (unless (and (= 2 (length schema)) (= 1 (length columns))
                 (equal "resource" (getf element :name))
                 (equal "BYTE_ARRAY" (physical-type element))
                 (member (logical-type element) '("STRING" "JSON") :test #'equal)
                 (member (getf element :repetition) '(0 1)))
      (fail "unsupported Parquet layout (~:[no columns~;~:*~{~A~^, ~}~]~:[~;, ...~]). ~
             Expected exactly one top-level string column named resource ~
             with one FHIR JSON resource per row"
            (loop for (path . element) in columns repeat 8
                  collect (format nil "~A ~A/~A" (quoted-name path) (physical-type element)
                                  (logical-type element)))
            (nthcdr 8 columns)))
    (= 1 (getf element :repetition))))

;;; Compression

(defun copy-literal (in from in-end out at out-end size)
  (declare (type octets in out) (type fixnum from in-end at out-end size)
           (optimize (speed 2)))
  (when (or (> size (- in-end from)) (> size (- out-end at))) (unreadable "corrupt page"))
  (replace out in :start1 at :start2 from :end2 (+ from size)))

(defun copy-match (out at out-end distance size)
  (declare (type octets out) (type fixnum at out-end distance size) (optimize (speed 2)))
  (when (or (not (<= 1 distance at)) (> size (- out-end at))) (unreadable "corrupt page"))
  ;; The ranges may overlap to repeat a pattern, so copy in order.
  (loop for to of-type fixnum from at below (+ at size)
        do (setf (aref out to) (aref out (- to distance)))))

(defun little-endian (octets pos end size)
  (declare (type octets octets) (type fixnum pos end) (type (integer 0 8) size))
  (when (> size (- end pos)) (unreadable "truncated page"))
  (loop with value of-type (unsigned-byte 64) = 0
        for i of-type fixnum below size
        do (setf (ldb (byte 8 (* 8 i)) value) (aref octets (+ pos i)))
        finally (return value)))

(defun varint (octets pos end)
  "Return the unsigned integer at POS and the position after it."
  (declare (type octets octets) (type fixnum pos end))
  (loop with value of-type (unsigned-byte 70) = 0
        for shift of-type fixnum from 0 to 63 by 7
        do (when (>= pos end) (unreadable "truncated page"))
           (let ((octet (aref octets pos)))
             (incf pos)
             (setf value (logior value (ash (logand octet 127) shift)))
             (when (< octet 128) (return (values (ldb (byte 64 0) value) pos))))
        finally (unreadable "corrupt page")))

(defun decode-snappy (in pos end out size)
  (declare (type octets in out) (type fixnum pos end size) (optimize (speed 2)))
  (multiple-value-bind (total start) (varint in pos end)
    (declare (type (unsigned-byte 64) total) (type fixnum start))
    (unless (= total size) (unreadable "corrupt page"))
    (setf pos start))
  (let ((at 0))
    (declare (type fixnum at))
    (flet ((take (count)
             (declare (type (integer 1 4) count))
             (prog1 (the (unsigned-byte 32) (little-endian in pos end count))
               (incf pos count))))
      (loop while (< pos end) do
        (let* ((tag (take 1)) (size (1+ (ash tag -2))))
          (declare (type (unsigned-byte 8) tag) (type (unsigned-byte 33) size))
          (if (zerop (logand tag 3))
              (progn
                (when (> size 60) (setf size (1+ (the (unsigned-byte 32) (take (- size 60))))))
                (copy-literal in pos end out at (length out) size)
                (incf pos size))
              (let ((distance (case (logand tag 3)
                                (1 (setf size (+ 4 (logand 7 (ash tag -2))))
                                 (logior (ash (ash tag -5) 8) (the (unsigned-byte 8) (take 1))))
                                (2 (take 2))
                                (t (take 4)))))
                (copy-match out at (length out) distance size)))
          (incf at size))))
    at))

(defun decode-lz4 (in pos end out)
  (declare (type octets in out) (type fixnum pos end) (optimize (speed 2)))
  (let ((at 0))
    (declare (type fixnum at))
    (labels ((take (count)
               (declare (type (integer 1 2) count))
               (prog1 (the (unsigned-byte 16) (little-endian in pos end count))
                 (incf pos count)))
             (extend (size)
               (declare (type fixnum size))
               (when (= size 15)
                 (loop for more of-type (unsigned-byte 8) = (take 1)
                       do (incf size more)
                       while (= more 255)))
               size))
      (loop
        (let* ((token (take 1)) (size (extend (ash token -4))))
          (declare (type (unsigned-byte 8) token) (type fixnum size))
          (copy-literal in pos end out at (length out) size)
          (incf pos size)
          (incf at size)
          ;; The last sequence has no match.
          (when (= pos end) (return at))
          (let ((distance (take 2)) (size (+ 4 (the fixnum (extend (logand token 15))))))
            (declare (type fixnum size))
            (copy-match out at (length out) distance size)
            (incf at size)))))))

(defvar *libraries* nil "The shared libraries loaded so far.")

(defun foreign-function (library name)
  (unless (member library *libraries* :test #'equal)
    (handler-case (sb-alien:load-shared-object library :dont-save t)
      (error () (unreadable "this compression needs ~A" library)))
    (push library *libraries*))
  (sb-sys:int-sap (or (sb-sys:find-dynamic-foreign-symbol-address name)
                      (unreadable "~A has no ~A" library name))))

(defmacro call-foreign ((library name) result &rest arguments)
  "Call a function of a shared library. ARGUMENTS are (type value)."
  `(sb-alien:alien-funcall
    (sb-alien:sap-alien (foreign-function ,library ,name)
                        (function ,result ,@(mapcar #'first arguments)))
    ,@(mapcar #'second arguments)))

(defun decode-zstd (source stored target size)
  (call-foreign ("libzstd.so.1" "ZSTD_decompress") sb-alien:unsigned-long
                (sb-sys:system-area-pointer target) (sb-alien:unsigned-long size)
                (sb-sys:system-area-pointer source) (sb-alien:unsigned-long stored)))

(defun decode-brotli (source stored target size)
  (let ((decoded (make-array 1 :element-type '(unsigned-byte 64) :initial-element size)))
    (sb-sys:with-pinned-objects (decoded)
      (if (= 1 (call-foreign ("libbrotlidec.so.1" "BrotliDecoderDecompress") sb-alien:int
                             (sb-alien:unsigned-long stored) (sb-sys:system-area-pointer source)
                             (sb-sys:system-area-pointer (sb-sys:vector-sap decoded))
                             (sb-sys:system-area-pointer target)))
          (aref decoded 0)
          -1))))

(defun decode-gzip (source stored target size)
  ;; The 112 octets of z_stream on 64-bit Linux. Zero fields select the defaults.
  (let ((state (make-array 112 :element-type '(unsigned-byte 8) :initial-element 0)))
    (sb-sys:with-pinned-objects (state)
      (let ((sap (sb-sys:vector-sap state)))
        (setf (sb-sys:sap-ref-sap sap 0) source
              (sb-sys:sap-ref-32 sap 8) stored
              (sb-sys:sap-ref-sap sap 24) target
              (sb-sys:sap-ref-32 sap 32) size)
        ;; 47 accepts a gzip or zlib header. zlib compares only the major version.
        (unless (zerop (call-foreign ("libz.so.1" "inflateInit2_") sb-alien:int
                                     (sb-sys:system-area-pointer sap) (sb-alien:int 47)
                                     (sb-alien:c-string "1") (sb-alien:int 112)))
          (unreadable "cannot start zlib"))
        (let ((status (call-foreign ("libz.so.1" "inflate") sb-alien:int
                                    (sb-sys:system-area-pointer sap) (sb-alien:int 4))))
          (call-foreign ("libz.so.1" "inflateEnd") sb-alien:int
                        (sb-sys:system-area-pointer sap))
          (if (= status 1) (- size (sb-sys:sap-ref-32 sap 32)) -1))))))

(defun decompress (codec in start end out size)
  "Decode the octets from START to END into the first SIZE octets of OUT."
  (declare (type octets in out) (type fixnum start end size))
  (flet ((foreign (decoder)
           (sb-sys:with-pinned-objects (in out)
             (funcall decoder (sb-sys:sap+ (sb-sys:vector-sap in) start) (- end start)
                      (sb-sys:vector-sap out) size))))
    (unless (or (zerop size)
                (= size
                   (case codec
                     (0 (copy-literal in start end out 0 size (- end start)) (- end start))
                     (1 (decode-snappy in start end out size))
                     (2 (foreign #'decode-gzip))
                     (4 (foreign #'decode-brotli))
                     (6 (foreign #'decode-zstd))
                     (7 (decode-lz4 in start end out))
                     (t (unreadable "unsupported compression codec ~D" codec)))))
      (unreadable "corrupt page"))))

(declaim (type (simple-array (unsigned-byte 32) (256)) *crc-table*))
(defvar *crc-table*
  (let ((table (make-array 256 :element-type '(unsigned-byte 32))))
    (dotimes (i 256 table)
      (let ((crc i))
        (loop repeat 8 do (setf crc (logxor (ash crc -1) (if (oddp crc) #xEDB88320 0))))
        (setf (aref table i) crc)))))

(defun crc32 (octets end)
  (declare (type octets octets) (type fixnum end) (optimize (speed 2)))
  (let ((crc #xFFFFFFFF))
    (declare (type (unsigned-byte 32) crc))
    (dotimes (i end (logxor crc #xFFFFFFFF))
      (setf crc (logxor (ash crc -8)
                        (aref *crc-table* (logand #xFF (logxor crc (aref octets i)))))))))

;;; Encodings

(declaim (inline bits))
(defun bits (octets position width end)
  "The WIDTH bits at bit POSITION, least significant first."
  (declare (type octets octets) (type (unsigned-byte 60) position)
           (type (integer 0 32) width) (type fixnum end))
  (when (> (+ position width) (* 8 end)) (unreadable "truncated page"))
  (let ((value 0) (shift (- (logand position 7))))
    (declare (type (unsigned-byte 40) value) (type (integer -7 40) shift))
    (loop for i of-type fixnum from (ash position -3)
          while (< shift width)
          do (setf value (logior value (if (minusp shift)
                                           (ash (aref octets i) shift)
                                           (ldb (byte 40 0) (ash (aref octets i) shift)))))
             (incf shift 8))
    (ldb (byte width 0) value)))

(defun map-hybrid (octets pos end width count function)
  "Call FUNCTION with COUNT integers of the hybrid of runs and packed groups.
Stop when it returns false."
  (declare (type octets octets) (type fixnum pos end) (type (unsigned-byte 62) count)
           (type function function) (optimize (speed 2)))
  (unless (<= 0 width 32) (unreadable "corrupt page"))
  (let ((width width))
    (declare (type (integer 0 32) width))
    (loop while (plusp count) do
      (multiple-value-bind (header start) (varint octets pos end)
        (declare (type (unsigned-byte 64) header) (type fixnum start))
        (when (>= header (ash 1 32)) (unreadable "corrupt page"))
        (let* ((packed (oddp header))
               (size (if packed (* 8 (ash header -1)) (ash header -1)))
               (taken (min size count)))
          (declare (type (unsigned-byte 40) size taken))
          (decf count taken)
          (if packed
              (let ((position (* 8 start)))
                (declare (type (unsigned-byte 60) position))
                (loop repeat taken do
                  (unless (funcall function (bits octets position width end))
                    (return-from map-hybrid))
                  (incf position width))
                ;; The last group may omit its padding.
                (setf pos (min end (+ start (* width (ash header -1))))))
              (let* ((stored (ceiling width 8))
                     (value (little-endian octets start end stored)))
                (loop repeat taken do
                  (unless (funcall function value) (return-from map-hybrid)))
                (setf pos (+ start stored)))))))))

(defun leading-values (octets pos end count)
  "The number of rows before the first null, from definition levels of 0 and 1."
  (let ((present 0))
    (declare (type (unsigned-byte 62) present))
    (map-hybrid octets pos end 1 count
                (lambda (level) (when (= level 1) (incf present))))
    present))

(defun leading-packed-values (octets pos end count)
  "Like LEADING-VALUES for the deprecated encoding, most significant bit first."
  (when (> count (* 8 (- end pos))) (unreadable "truncated page"))
  (loop for i below count
        while (logbitp (- 7 (logand i 7)) (aref octets (+ pos (ash i -3))))
        count t))

(defun decode-deltas (octets pos end needed)
  "Return the vector of 32-bit lengths at POS and the position after it."
  (declare (type octets octets) (type fixnum pos end) (optimize (speed 2)))
  (flet ((take ()
           (multiple-value-bind (value after) (varint octets pos end)
             (setf pos after)
             (the (unsigned-byte 64) value)))
         (word (value) (ldb (byte 32 0) (the (signed-byte 65) (unzigzag value)))))
    (let* ((block (take)) (parts (take)) (count (take)) (value (word (take))))
      (declare (type (unsigned-byte 64) block parts count) (type (unsigned-byte 32) value))
      (unless (and (< 0 block (ash 1 31)) (< 0 parts (ash 1 31)) (zerop (mod block parts))
                   (zerop (mod (floor block parts) 32)) (<= (the unsigned-byte needed) count))
        (unreadable "corrupt page"))
      (when (> count +delta-limit+)
        (unreadable "more than ~D values in a page" +delta-limit+))
      (let ((lengths (make-array count :element-type '(unsigned-byte 32)))
            (size (floor block parts)) (index 0))
        (declare (type (unsigned-byte 32) size index))
        (when (plusp count)
          (setf (aref lengths 0) value index 1))
        (loop while (< index count) do
          (let ((least (word (take))) (widths pos))
            (declare (type (unsigned-byte 32) least) (type fixnum widths))
            (when (> parts (- end pos)) (unreadable "truncated page"))
            (incf pos parts)
            (loop for part of-type (unsigned-byte 32) below parts
                  while (< index count) do
                    (let ((width (aref octets (+ widths part))) (position (* 8 pos)))
                      (declare (type (unsigned-byte 60) position))
                      (when (> width 32) (unreadable "corrupt page"))
                      (loop repeat (min size (- count index)) do
                        (setf value (ldb (byte 32 0)
                                         (+ value least (bits octets position width end)))
                              (aref lengths index) value)
                        (incf index)
                        (incf position width))
                      (setf pos (min end (+ pos (floor (* size width) 8))))))))
        (values lengths pos)))))

(defstruct dictionary
  (octets (make-octets 0) :type octets)
  (starts nil :type lengths)
  (ends nil :type lengths))

(defun map-plain (octets pos end count function)
  "Call FUNCTION with the start and end of COUNT values that follow their lengths."
  (declare (type octets octets) (type fixnum pos end) (type (unsigned-byte 62) count)
           (type function function))
  (loop repeat count do
    (let ((size (little-endian octets pos end 4)))
      (declare (type (unsigned-byte 32) size))
      (incf pos 4)
      (when (> size (- end pos)) (unreadable "truncated page"))
      (funcall function pos (+ pos size))
      (incf pos size))))

(defun decode-dictionary (octets end count)
  (when (> count (floor end 4)) (unreadable "corrupt page"))
  (let ((starts (make-array count :element-type '(unsigned-byte 32)))
        (ends (make-array count :element-type '(unsigned-byte 32)))
        (index 0))
    (map-plain octets 0 end count
               (lambda (start end)
                 (setf (aref starts index) start (aref ends index) end)
                 (incf index)))
    (make-dictionary :octets octets :starts starts :ends ends)))

(defun write-dictionary-values (octets pos end count dictionary)
  (unless dictionary (unreadable "a dictionary page is missing"))
  (when (>= pos end) (unreadable "truncated page"))
  (let ((entries (dictionary-octets dictionary))
        (starts (dictionary-starts dictionary))
        (ends (dictionary-ends dictionary)))
    (map-hybrid octets (1+ pos) end (aref octets pos) count
                (lambda (index)
                  (unless (< index (length starts)) (unreadable "corrupt page"))
                  (write-row entries (aref starts index) (aref ends index))
                  t))))

(defun write-delta-length-values (octets pos end count)
  (multiple-value-bind (lengths pos) (decode-deltas octets pos end count)
    (declare (type lengths lengths) (type fixnum pos))
    (dotimes (i count)
      (let ((size (aref lengths i)))
        (when (> size (- end pos)) (unreadable "truncated page"))
        (write-row octets pos (+ pos size))
        (incf pos size)))))

(defun write-delta-values (octets pos end count)
  "Each value keeps a prefix of the previous one and adds a suffix."
  (multiple-value-bind (prefixes pos) (decode-deltas octets pos end count)
    (declare (type lengths prefixes))
    (multiple-value-bind (suffixes pos) (decode-deltas octets pos end count)
      (declare (type lengths suffixes) (type fixnum pos))
      (let ((previous 0))
        (declare (type fixnum previous))
        (dotimes (i count)
          (let* ((prefix (aref prefixes i)) (suffix (aref suffixes i))
                 (size (+ prefix suffix)))
            (when (or (> prefix previous) (> suffix (- end pos)) (> size +page-limit+))
              (unreadable "corrupt page"))
            (when (> size (length *value*))
              (let ((old *value*))
                (setf *value* (make-octets (+ size (min size 1048576))))
                (replace *value* old :end2 prefix)))
            (replace *value* octets :start1 prefix :start2 pos :end2 (+ pos suffix))
            (write-row *value* 0 size)
            (incf pos suffix)
            (setf previous size)))))))

(defun write-values (octets pos end encoding count dictionary)
  (case encoding
    (0 (map-plain octets pos end count (lambda (start end) (write-row octets start end))))
    ((2 8) (write-dictionary-values octets pos end count dictionary))
    (6 (write-delta-length-values octets pos end count))
    (7 (write-delta-values octets pos end count))
    (t (unreadable "unsupported encoding ~D" encoding))))

;;; Pages

(defun write-page (octets pos end encoding count present dictionary)
  "Write the PRESENT values before the first null of a page with COUNT rows."
  (when (plusp present)
    (write-values octets pos end encoding present dictionary))
  (when (< present count)
    (with-row (fail "the resource is null"))))

(defun write-page-v1 (page codec stored size optional dictionary)
  (let ((header (or (getf page :v1) (unreadable "invalid page header")))
        (octets (reserve *page* size)) (pos 0))
    (decompress codec *body* 0 stored octets size)
    (let* ((count (size-field header :values)) (present count))
      (when (and optional (plusp count))
        (case (size-field header :levels)
          (3 (let ((levels (little-endian octets 0 size 4)))
               (when (> levels (- size 4)) (unreadable "truncated page"))
               (setf pos (+ 4 levels)
                     present (leading-values octets 4 pos count))))
          (4 (setf present (leading-packed-values octets 0 size count)
                   pos (ceiling count 8)))
          (t (unreadable "unsupported level encoding"))))
      (write-page octets pos size (size-field header :encoding) count present dictionary)
      count)))

(defun write-page-v2 (page codec stored size optional dictionary)
  ;; The levels precede the values and are never compressed.
  (let* ((header (or (getf page :v2) (unreadable "invalid page header")))
         (count (size-field header :values))
         (levels (size-field header :levels-size)))
    (unless (and (zerop (size-field header :repetition-size))
                 (= count (size-field header :rows)) (<= levels (min stored size)))
      (unreadable "invalid page header"))
    (let ((present (if optional (leading-values *body* 0 levels count) count))
          (size (- size levels)) (octets (reserve *page* size)))
      (decompress (if (eq :false (getf header :compressed)) 0 codec)
                  *body* levels stored octets size)
      (write-page octets 0 size (size-field header :encoding) count present dictionary)
      count)))

(defun write-chunk (source codec rows optional)
  "Write the pages of one column chunk."
  (let ((dictionary nil))
    (loop while (plusp rows) do
      (let* ((page (read-struct source *page-shape*))
             (type (size-field page :type))
             (stored (size-field page :stored)) (size (size-field page :size))
             (crc (getf page :crc)))
        (when (> (max stored size) +page-limit+)
          (unreadable "a page is over ~D MiB" (ash +page-limit+ -20)))
        (when (> stored (remaining source)) (unreadable "truncated data"))
        (cond
          ((member type '(0 2 3))
           (source-octets source (reserve *body* stored) stored)
           (when (and crc (/= (ldb (byte 32 0) crc) (crc32 *body* stored)))
             (unreadable "invalid page checksum"))
           (if (= type 2)
               (let ((header (getf page :dictionary)))
                 (when (or dictionary (not (member (size-field header :encoding) '(0 2))))
                   (unreadable "invalid dictionary page"))
                 (decompress codec *body* 0 stored (reserve *entries* size) size)
                 (setf dictionary
                       (decode-dictionary *entries* size (size-field header :values))))
               (let ((count (if (= type 0)
                                (size-field (getf page :v1) :values)
                                (size-field (getf page :v2) :values))))
                 (when (> count rows) (unreadable "the row count differs from the metadata"))
                 (funcall (if (= type 0) #'write-page-v1 #'write-page-v2)
                          page codec stored size optional dictionary)
                 (decf rows count))))
          (t (skip-octets source stored)))))))

;;; Files

(defun read-footer (stream size)
  "Return the metadata and its position, which is the end of the data."
  (let ((tail (make-octets 8)) (magic (make-octets 4)))
    (flet ((magic (octets start)
             (map 'string #'code-char (subseq octets start (+ start 4)))))
      (when (< size 12) (unreadable "not a Parquet file"))
      (source-octets (section stream 0 4) magic 4)
      (source-octets (section stream (- size 8) 8) tail 8)
      (when (equal "PARE" (magic tail 4)) (unreadable "encrypted files are unsupported"))
      (unless (and (equal "PAR1" (magic magic 0)) (equal "PAR1" (magic tail 4)))
        (unreadable "not a Parquet file"))
      (let* ((length (little-endian tail 0 4 4)) (start (- size 8 length)))
        (when (< start 4) (unreadable "truncated file"))
        (values (read-struct (section stream start length) *footer-shape*) start)))))

(defun write-group (stream group limit optional)
  (let* ((rows (size-field group :rows))
         (column (if (= 1 (length (getf group :columns)))
                     (first (getf group :columns))
                     (unreadable "invalid row group")))
         (data (getf column :data)))
    (when (getf column :file) (unreadable "external column files are unsupported"))
    (when (getf column :encryption) (unreadable "encrypted files are unsupported"))
    (unless (and (eql 6 (getf data :type)) (equal '("resource") (getf data :path)))
      (unreadable "invalid row group"))
    (unless (= rows (size-field data :values))
      (unreadable "the row count differs from the metadata"))
    (when (plusp rows)
      (let* ((first-page (size-field data :start))
             (dictionary (getf data :dictionary))
             (start (if (and dictionary (< 0 dictionary first-page)) dictionary first-page))
             (size (size-field data :size)))
        (unless (and (<= 4 start) (<= (+ start size) limit)) (unreadable "truncated file"))
        (write-chunk (section stream start size) (size-field data :codec) rows optional)))))

(defun regular-file-p (stat)
  (= (logand (sb-posix:stat-mode stat) sb-posix:s-ifmt) sb-posix:s-ifreg))

(defun call-with-input (path function)
  "Call FUNCTION with an octet stream and the size of the regular file at PATH."
  (unless (handler-case (regular-file-p (sb-posix:stat path))
            (sb-posix:syscall-error () nil))
    (fail "not a regular file"))
  (let ((fd (handler-case (sb-posix:open path (logior sb-posix:o-rdonly sb-posix:o-nonblock))
              (sb-posix:syscall-error (cause)
                (unreadable "~A" (sb-int:strerror (sb-posix:syscall-errno cause)))))))
    (with-open-stream (stream (sb-sys:make-fd-stream fd :input t :buffering :full
                                                        :element-type '(unsigned-byte 8)))
      ;; The path may have been replaced since the first check.
      (let ((stat (sb-posix:fstat fd)))
        (unless (regular-file-p stat) (fail "not a regular file"))
        (funcall function stream (sb-posix:stat-size stat))))))

(defun spool (path output batch-rows)
  "Write each row of the file at PATH as one line."
  (let ((*rows* 0) (*output* output))
    (handler-bind ((unreadable
                     (lambda (cause)
                       (fail "cannot read Parquet after row ~D (~A)" *rows* cause))))
      (call-with-input
       path
       (lambda (stream size)
         (multiple-value-bind (footer limit) (read-footer stream size)
           (when (getf footer :encryption) (unreadable "encrypted files are unsupported"))
           (let ((optional (check-schema (getf footer :schema))))
             (dolist (group (getf footer :groups))
               (write-group stream group limit optional)))
           (unless (= *rows* (size-field footer :rows))
             (fail "the row count differs from the file metadata"))))))
    (format *error-output* "~A: ~D resources in ~D batches~%"
            path *rows* (ceiling *rows* batch-rows))))

(defun spool-name (number path)
  ;; The importer reports this name with a line number equal to the Parquet row.
  (let* ((name (subseq path (1+ (or (position #\/ path :from-end t) -1))))
         (safe (substitute-if-not #\_ (lambda (char)
                                        (or (char<= #\a char #\z) (char<= #\A char #\Z)
                                            (char<= #\0 char #\9) (find char "._-")))
                                  name)))
    (format nil "~4,'0D-~A.ndjson" number (subseq safe 0 (min 100 (length safe))))))

(defun spool-files (directory paths &key (batch-rows 256))
  "Create DIRECTORY and write one NDJSON file for each Parquet file in PATHS."
  (sb-posix:mkdir directory #o700)
  (loop for path in paths
        for number from 1
        do (with-open-file (output (sb-ext:parse-native-namestring
                                    (format nil "~A/~A" directory (spool-name number path)))
                                   :direction :output :if-exists :error
                                   :element-type '(unsigned-byte 8))
             (handler-case (spool path output batch-rows)
               (source-error (cause) (fail "~A: ~A" path cause))))))

;;; Command line

(defun usage (stream)
  (format stream "usage: cqlbase import-parquet DB [-h] [--batch-rows BATCH_ROWS] ~
                  FILE.parquet [FILE.parquet ...]~%"))

(defun parse-arguments (arguments)
  "Return the positional arguments and the batch size, NIL if invalid or :HELP."
  (let ((positional nil) (batch-rows 256))
    (flet ((batch-rows (text)
             (let ((number (and text (ignore-errors (parse-integer text)))))
               (unless (and number (plusp number)) (return-from parse-arguments nil))
               (setf batch-rows number))))
      (loop while arguments do
        (let ((argument (pop arguments)))
          (cond ((equal argument "--")
                 (setf positional (revappend arguments positional) arguments nil))
                ((member argument '("-h" "--help") :test #'equal)
                 (return-from parse-arguments :help))
                ((equal argument "--batch-rows") (batch-rows (pop arguments)))
                ((eql 13 (mismatch "--batch-rows=" argument))
                 (batch-rows (subseq argument 13)))
                ((equal argument "--batch-rows=") (return-from parse-arguments nil))
                ((and (> (length argument) 1) (char= #\- (char argument 0)))
                 (return-from parse-arguments nil))
                (t (push argument positional))))))
    (and (rest positional) (values (nreverse positional) batch-rows))))

(defun main (arguments)
  "Run the command and return its exit code."
  (flet ((report (control &rest arguments)
           (format *error-output* "cqlbase: ~?~%" control arguments)
           1))
    (handler-case
        (multiple-value-bind (positional batch-rows) (parse-arguments arguments)
          (case positional
            ((nil)
             ;; Do not echo the arguments, which may hold a misplaced secret.
             (usage *error-output*)
             (report "invalid arguments")
             2)
            (:help (usage *standard-output*) 0)
            (t (spool-files (first positional) (rest positional) :batch-rows batch-rows)
               0)))
      (source-error (cause) (report "~A" cause))
      (sb-posix:syscall-error (cause)
        (report "~A" (sb-int:strerror (sb-posix:syscall-errno cause))))
      ((or stream-error file-error) () (report "cannot write the spooled NDJSON"))
      (sb-sys:interactive-interrupt () (report "interrupted") 130)
      (storage-condition () (report "out of memory"))
      (error (cause) (report "unexpected ~(~A~)" (type-of cause))))))

;; Push :CQLBASE-PARQUET-LIBRARY to *FEATURES* first to load only the definitions.
#-cqlbase-parquet-library
(progn
  ;; The default nursery would dominate the resident size.
  (setf (sb-ext:bytes-consed-between-gcs) (* 16 1024 1024))
  ;; Debian's SBCL removes "--script FILE" from the arguments. Others may keep it.
  (sb-ext:exit :code (main (if (equal "--script" (second sb-ext:*posix-argv*))
                               (cdddr sb-ext:*posix-argv*)
                               (rest sb-ext:*posix-argv*)))))
