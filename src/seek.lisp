(in-package #:cqlbase)

;; Find one patient in a sorted posting group without reading the whole group.
;; Rows are <patient>TAB<event>...LF. The tab sorts below every FHIR ID
;; character, so comparing it as part of the key orders A before A-1, A.1 and AA
;; exactly as the import sort does. UTF-8 never uses the LF byte inside a
;; multibyte character, so row boundaries can be found without decoding.
(defconstant +seek-block+ 16384)

(deftype octets () '(simple-array (unsigned-byte 8) (*)))

(defun read-exactly (fd block offset size)
  "Fill the first SIZE octets of BLOCK. pread leaves the stream position alone."
  (declare (type octets block) (type fixnum offset size))
  (let ((done 0))
    (declare (type fixnum done))
    (sb-sys:with-pinned-objects (block)
      (loop while (< done size) do
        (let ((n (read-block-at fd (sb-sys:sap+ (sb-sys:vector-sap block) done)
                                (- size done) (+ offset done))))
          (unless (plusp n) (error "Cannot read posting at byte ~D" (+ offset done)))
          (incf done n))))))

(defun seek-key (patient)
  "The ID octets and the closing tab, or NIL if no imported row can hold this ID."
  (check-type patient string)
  (when (and (<= 1 (length patient) 64)
             (every (lambda (c) (char< #\Space c #\Rubout)) patient))
    (let ((key (make-array (1+ (length patient)) :element-type '(unsigned-byte 8)
                                                 :initial-element 9)))
      (map-into key #'char-code patient))))

(defun check-group (db fd start end)
  "Reject bounds that are outside the file or do not fall between rows."
  (unless (and (typep start '(and fixnum unsigned-byte)) (typep end '(and fixnum unsigned-byte))
               (<= start end (file-length db)))
    (error "Invalid posting bounds [~S, ~S)" start end))
  (let ((octet (make-array 1 :element-type '(unsigned-byte 8))))
    (dolist (edge (list start end))
      (when (plusp edge)
        (read-exactly fd octet (1- edge) 1)
        (unless (= 10 (aref octet 0))
          (error "Posting bound ~D is not at the start of a row" edge))))))

(defun seek-patient (db start end patient)
  "Byte offset of PATIENT's first row in the sorted group [START, END), or NIL.
DB keeps its position. Each step at least halves the remaining byte range and
drops the probed row, so a long payload is scanned in at most one step."
  (let ((fd (sb-sys:fd-stream-fd db)) (key (seek-key patient)))
    (check-group db fd start end)
    (unless (and key (< start end)) (return-from seek-patient nil))
    (let ((block (make-array +seek-block+ :element-type '(unsigned-byte 8)))
          ;; LOW and HIGH are always row boundaries. Rows before LOW have smaller
          ;; keys. FOUND is the earliest matching row seen so far.
          (low start) (high end) (found nil)
          ;; BLOCK currently holds file bytes [FROM, TO).
          (from 0) (to 0))
      (declare (type octets block key) (type fixnum low high from to)
               (optimize (speed 1)))
      (labels ((fill-block (first last)
                 (declare (type fixnum first last))
                 (setf from 0 to 0)
                 (read-exactly fd block first (- last first))
                 (setf from first to last))
               (row-start (middle)
                 ;; The newline ending the previous row, searched backwards.
                 (loop with at fixnum = middle
                       while (> at low) do
                         (unless (< from at (1+ to))
                           (fill-block (max low (- at +seek-block+)) at))
                         (let ((newline (position 10 block :end (- at from) :from-end t)))
                           (when (and newline (>= (+ from newline) low))
                             (return (+ from newline 1))))
                         (setf at (max low from))
                       finally (return low)))
               (row-end (at)
                 ;; The next row boundary after AT.
                 (declare (type fixnum at))
                 (loop while (< at high) do
                   (unless (and (<= from at) (< at to))
                     (fill-block at (min high (+ at +seek-block+))))
                   (let ((newline (position 10 block :start (- at from) :end (- to from))))
                     (when newline (return (+ from newline 1))))
                   (setf at to)
                       finally (return high)))
               (compare-row (row)
                 ;; Negative if the row sorts before the key, zero on a match.
                 ;; Stops at the first difference and never leaves the group.
                 (declare (type fixnum row))
                 (let ((limit (min high (+ row (length key)))))
                   (unless (and (<= from row) (<= limit to))
                     (fill-block row (min high (+ row +seek-block+))))
                   (loop for k of-type fixnum from 0 below (length key)
                         for at of-type fixnum from row
                         do (when (= at limit) (return -1))
                            (let ((order (- (aref block (- at from)) (aref key k))))
                              (unless (zerop order) (return order)))
                         finally (return 0)))))
        (loop while (< low high) do
          (let ((middle (+ low (floor (- high low) 2))))
            (unless (and (<= from middle) (< middle to))
              ;; Centre the block so that most rows need a single read.
              (let ((first (max low (- middle (floor +seek-block+ 2)))))
                (fill-block first (min high (+ first +seek-block+)))))
            (let* ((row (row-start middle)) (order (compare-row row)))
              (cond ((minusp order) (setf low (row-end middle)))
                    (t (when (zerop order) (setf found row))
                       (setf high row))))))
        found))))
