(in-package #:cqlbase)

(declaim (inline instant-ms))
(defun instant-ms (year month day hour minute second ms &optional (offset 0))
  (declare (optimize (speed 3)))
  (unless (and (<= 1900 year 9999) (<= 1 month 12) (<= 1 day 31)
               (<= 0 hour 23) (<= 0 minute 59) (<= 0 second 59) (<= 0 ms 999))
    (error "Out-of-range dateTime component"))
  (let ((seconds (encode-universal-time second minute hour day month year 0)))
    ;; Only days after the 28th can roll over into another month.
    (when (and (> day 28) (/= day (nth-value 3 (decode-universal-time seconds 0))))
      (error "Invalid calendar date"))
    (+ ms (* 1000 (- seconds (* offset 60))))))

(defun parse-instant-at (row start end)
  "Read one ASCII timestamp directly from a posting, without allocating a string."
  (declare (type octets row) (type fixnum start end) (optimize (speed 3)))
  (let ((len (- end start)))
    (labels ((invalid ()
               (error "Expected full effectiveDateTime with seconds, zone and up to 3 fractional digits, got ~S"
                      (sb-ext:octets-to-string row :external-format :utf-8 :start start :end end)))
             (at (i) (code-char (aref row (+ start i))))
             (num (first last)
               (declare (type fixnum first last))
               (let ((value 0))
                 (declare (type fixnum value))
                 (loop for i from first below last
                       for digit = (- (aref row (+ start i)) (char-code #\0))
                       do (unless (<= 0 digit 9) (invalid))
                          (setf value (+ (* 10 value) digit)))
                 value)))
      (declare (inline at num))
      (unless (and (<= 20 len 29) (char= (at 4) #\-) (char= (at 7) #\-)
                   (char= (at 10) #\T) (char= (at 13) #\:) (char= (at 16) #\:))
        (invalid))
      (let* ((utc (char= #\Z (at (1- len))))
             (pos (- len (if utc 1 6)))
             (ms (cond ((= pos 19) 0)
                       ((and (<= 21 pos 23) (char= (at 19) #\.))
                        (* (num 20 pos) (aref #(100 10 1) (- pos 21))))
                       (t (invalid))))
             (offset
               (if utc 0
                   (let ((h (num (+ pos 1) (+ pos 3))) (m (num (+ pos 4) len)))
                     (unless (and (find (at pos) "+-") (char= (at (+ pos 3)) #\:)
                                  (< m 60) (<= (+ (* h 60) m) 840)) (invalid))
                     (* (if (char= (at pos) #\-) -1 1) (+ (* h 60) m))))))
        (instant-ms (num 0 4) (num 5 7) (num 8 10) (num 11 13) (num 14 16)
                    (num 17 19) ms offset)))))

(defun parse-instant (text)
  (let ((bytes (sb-ext:string-to-octets text :external-format :utf-8)))
    (parse-instant-at bytes 0 (length bytes))))

(defun decimal-value (text)
  (let* ((dot (position #\. text)) (scale (if dot (- (length text) dot 1) 0))
         (digits (remove #\. text)))
    (unless (and (<= 0 scale 8) (<= 1 (length digits) 14)
                 (every #'digit-char-p digits) (<= (count #\. text) 1))
      (error "Unsupported nonnegative decimal ~S" text))
    (/ (parse-integer digits) (expt 10 scale))))

(declaim (inline copy-ascii))
(defun copy-ascii (row start text)
  "Fill TEXT from ROW, returning NIL if a multibyte decoder is needed."
  (declare (type octets row) (type fixnum start) (type simple-string text) (optimize (speed 3)))
  (dotimes (i (length text) text)
    (let ((byte (aref row (+ start i))))
      (unless (< byte 128) (return nil))
      (setf (schar text i) (code-char byte)))))

(defun ascii-field (row start end)
  (or (copy-ascii row start (make-string (- end start) :element-type 'base-char))
      (error "Expected an ASCII field in snapshot")))

(defun read-quantity (row start end)
  ;; Plain ASCII fills the JSON parser's final character array in one pass.
  (handler-case
      (let ((text (or (copy-ascii row start (make-string (- end start) :element-type 'character))
                      (sb-ext:octets-to-string row :external-format :utf-8 :start start :end end))))
        (values (parse-json text)))
    (error () (error "Invalid quantity JSON in snapshot"))))

(defconstant +quantity-cache-size+ 1024)

(defun scan-quantity (row start end cache)
  "Reuse decoded, byte-identical short quantities within one posting scan."
  (declare (type octets row) (type fixnum start end)
           (type (or null simple-vector) cache) (optimize (speed 3)))
  (when (or (null cache) (> (- end start) 256))
    (return-from scan-quantity (read-quantity row start end)))
  ;; A collision only evicts a value. Compare all bytes before reusing it.
  (let* ((slot (loop with h of-type fixnum = 0 for i from start below end
                     do (setf h (logand (1- +quantity-cache-size+) (+ (* 31 h) (aref row i))))
                     finally (return h)))
         (entry (svref cache slot)))
    (if (and entry (= (length (the octets (car entry))) (- end start))
             (octets-at-p (car entry) row start (- end start)))
        (cdr entry)
        (let ((value (read-quantity row start end)))
          ;; The scan refills ROW in place.
          (setf (svref cache slot) (cons (subseq row start end) value))
          value))))

(defun quantity-at-least-p (amount threshold)
  ;; Every integer in this range is exact in binary64. For decimal thresholds
  ;; retain the original rational comparison, including equality at the boundary.
  (declare (type real amount) (type rational threshold) (optimize (speed 3)))
  (if (and (typep amount 'double-float) (typep threshold '(unsigned-byte 53)))
      (>= amount (float threshold 1d0))
      (>= (rationalize amount) threshold)))

(defun event-test-at (filter row patient-end end &optional cache)
  "Keep null until the enclosing where clause. Test all conditions on one event."
  (declare (type (simple-array (unsigned-byte 8) (*)) row)
           (type fixnum patient-end end) (optimize (speed 3)))
  (let* ((event (1+ patient-end))
         (date (position 9 row :start event :end end))
         (payload (and date (position 9 row :start (1+ date) :end end)))
         (quantity :unread))
    (labels ((field-member (key)
               ;; The v2 payload is JSON. Decode it once, only when needed.
               (when payload
                 (when (eq quantity :unread) (setf quantity (scan-quantity row (1+ payload) end cache)))
                 (let ((member (json-member quantity key)))
                   (unless (eq :null (cdr member)) member))))
             (test (expr)
               (case (first expr)
                 (:and (let ((a (test (second expr))))
                         (when a
                           (let ((b (test (third expr))))
                             (if (and b (eq a :null)) :null b)))))
                 (:during
                  (if (and date (< (1+ date) (or payload end)))
                      (<= (second expr) (parse-instant-at row (1+ date) (or payload end)) (third expr))
                      :null))
                 (:equal (let ((actual (field-member (second expr))))
                           (if actual (equal (cdr actual) (third expr)) :null)))
                 (:at-least
                  (let ((value (field-member "value")))
                    (cond ((null value) :null)
                          ((or (not (realp (cdr value))) (json-member quantity "comparator"))
                           (error "Expected an unqualified numeric Quantity.value"))
                          (t (quantity-at-least-p (cdr value) (second expr))))))
                 (otherwise (error "Unsupported event predicate ~S" expr)))))
      (test filter))))

(defun event-test (filter row)
  (let ((bytes (sb-ext:string-to-octets row :external-format :utf-8)))
    (event-test-at filter bytes (position 9 bytes) (length bytes))))
