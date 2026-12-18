(in-package #:cqlbase)

(defun instant-ms (year month day hour minute second ms &optional (offset 0))
  (unless (and (<= 1900 year 9999) (<= 1 month 12) (<= 1 day 31)
               (<= 0 hour 23) (<= 0 minute 59) (<= 0 second 59) (<= 0 ms 999))
    (error "Out-of-range dateTime component"))
  (let ((seconds (encode-universal-time second minute hour day month year 0)))
    (unless (= day (nth-value 3 (decode-universal-time seconds 0)))
      (error "Invalid calendar date"))
    (+ ms (* 1000 (- seconds (* offset 60))))))

(defun parse-instant (text)
  "Parse the supported FHIR dateTime subset without consulting local time."
  (declare (optimize (speed 3)))
  (let ((len (length text)))
    (labels ((invalid () (error "Expected full effectiveDateTime with seconds, zone and up to 3 fractional digits, got ~S" text))
             (num (start end)
               (unless (and (< start end) (<= end len)) (invalid))
               (let ((value 0))
                 (declare (type fixnum value))
                 (loop for i from start below end
                       for digit = (digit-char-p (char text i))
                       do (unless digit (invalid))
                          (setf value (+ (* 10 value) digit)))
                 value)))
      (unless (and (>= len 20) (char= (char text 4) #\-) (char= (char text 7) #\-)
                   (char= (char text 10) #\T) (char= (char text 13) #\:) (char= (char text 16) #\:))
        (invalid))
      (let* ((utc (char= #\Z (char text (1- len))))
             (pos (- len (if utc 1 6)))
             (ms (cond ((= pos 19) 0)
                       ((and (<= 21 pos 23) (char= (char text 19) #\.))
                        (* (num 20 pos) (expt 10 (- 23 pos))))
                       (t (invalid))))
             (offset
               (if utc 0
                   (let ((h (num (+ pos 1) (+ pos 3))) (m (num (+ pos 4) len)))
                     (unless (and (find (char text pos) "+-") (char= (char text (+ pos 3)) #\:)
                                  (< m 60) (<= (+ (* h 60) m) 840)) (invalid))
                     (* (if (char= (char text pos) #\-) -1 1) (+ (* h 60) m))))))
        (instant-ms (num 0 4) (num 5 7) (num 8 10) (num 11 13) (num 14 16)
                    (num 17 19) ms offset)))))

(defun decimal-value (text)
  (let* ((dot (position #\. text)) (scale (if dot (- (length text) dot 1) 0))
         (digits (remove #\. text)))
    (unless (and (<= 0 scale 8) (<= 1 (length digits) 14)
                 (every #'digit-char-p digits) (<= (count #\. text) 1))
      (error "Unsupported nonnegative decimal ~S" text))
    (/ (parse-integer digits) (expt 10 scale))))

;; Jansson's F format checks for an integer or real before extracting a double.
(sb-alien:define-alien-routine ("json_unpack" unpack-number) sb-alien:int
  (value sb-sys:system-area-pointer) (format sb-alien:c-string) (number sb-alien:double :out))
(sb-alien:define-alien-routine ("json_null" json-null) sb-sys:system-area-pointer)
(sb-alien:define-alien-routine ("json_loadb" json-load-buffer) sb-sys:system-area-pointer
  (bytes sb-sys:system-area-pointer) (size sb-alien:unsigned-long)
  (flags sb-alien:unsigned-long) (error sb-sys:system-area-pointer))

(defun read-quantity (row start end)
  ;; Jansson consumes the bounded UTF-8 field directly. As in parse-resource,
  ;; reject duplicate keys and keep the returned object only during evaluation.
  (let ((object (sb-sys:with-pinned-objects (row)
                  (json-load-buffer (sb-sys:sap+ (sb-sys:vector-sap row) start)
                                    (- end start) 1 (sb-sys:int-sap 0)))))
    (when (zerop (sb-sys:sap-int object)) (error "Invalid quantity JSON in snapshot"))
    object))

(defun ascii-field (row start end)
  "Patient IDs and full timestamps are ASCII. Allocate the exact field length."
  (declare (type (simple-array (unsigned-byte 8) (*)) row)
           (type fixnum start end) (optimize (speed 3)))
  (let ((text (make-string (- end start) :element-type 'base-char)))
    (dotimes (i (length text) text)
      (let ((byte (aref row (+ start i))))
        (unless (< byte 128) (error "Expected an ASCII field in snapshot"))
        (setf (schar text i) (code-char byte))))))

(defun event-test-at (filter row patient-end end)
  "Keep null until the enclosing where clause. Test all conditions on one event."
  (declare (type (simple-array (unsigned-byte 8) (*)) row)
           (type fixnum patient-end end) (optimize (speed 3)))
  (let* ((event (1+ patient-end))
         (date (position 9 row :start event :end end))
         (payload (and date (position 9 row :start (1+ date) :end end)))
         (quantity nil))
    (labels ((field-value (key)
               ;; The v2 payload is JSON. Decode it once, only when needed.
               (when payload
                 (unless quantity (setf quantity (read-quantity row (1+ payload) end)))
                 (let ((value (optional-field quantity key)))
                   (when (and value (not (sb-sys:sap= value (json-null)))) value))))
             (test (expr)
               (case (first expr)
                 (:and (let ((a (test (second expr))))
                         (when a
                           (let ((b (test (third expr))))
                             (if (and b (eq a :null)) :null b)))))
                 (:during
                  (if (and date (< (1+ date) (or payload end)))
                      (let ((text (ascii-field row (1+ date) (or payload end))))
                        (<= (second expr) (parse-instant text) (third expr)))
                      :null))
                 (:equal (let ((actual (field-value (second expr))))
                           (if actual (equal (json-string actual) (third expr)) :null)))
                 (:at-least
                  (let ((value (field-value "value")))
                    (if (null value) :null
                        (multiple-value-bind (status number) (unpack-number value "F")
                          (unless (and (zerop status) (null (optional-field quantity "comparator")))
                            (error "Expected an unqualified numeric Quantity.value"))
                          (>= (rationalize number) (second expr))))))
                 (otherwise (error "Unsupported event predicate ~S" expr)))))
      (unwind-protect (test filter)
        (when quantity (json-delete quantity))))))

(defun event-test (filter row)
  (let ((bytes (sb-ext:string-to-octets row :external-format :utf-8)))
    (event-test-at filter bytes (position 9 bytes) (length bytes))))
