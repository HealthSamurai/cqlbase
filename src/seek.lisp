(in-package #:cqlbase)

;; Find one patient in a sorted posting group without reading the whole group.
;; Rows are <patient>TAB<event>...LF. The tab sorts below every FHIR ID
;; character, so comparing it as part of the key orders A before A-1, A.1 and AA
;; exactly as the import sort does. UTF-8 never uses the LF byte inside a
;; multibyte character, so row boundaries can be found without decoding.
(defconstant +seek-block+ 8192)

(defun fill-seek-key (key patient)
  "Write the ID and tab into KEY. Return their combined length, or NIL for an invalid ID."
  (declare (type octets key) (optimize (speed 3)))
  (check-type patient string)
  (when (<= 1 (length patient) 64)
    (dotimes (i (length patient))
      (let ((byte (char-code (char patient i))))
        (unless (< 32 byte 127) (return-from fill-seek-key nil))
        (setf (aref key i) byte)))
    (setf (aref key (length patient)) 9)
    (1+ (length patient))))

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

;; The upper steps of a binary search probe the same rows for many patients.
;; Remember only their separators. Slot 1 is the root, 2i and 2i+1 its children.
(defstruct split id row next)

(defun make-splits (start end)
  ;; Complete the last level so the remaining range fits in one buffer
  ;; whenever possible. Keep the existing eleven-level bound.
  (let ((blocks (ceiling (- end start) +seek-block+)))
    (make-array (min 2048 (ash 1 (integer-length (1- blocks)))) :initial-element nil)))

(defun block-split (block from to row middle)
  "Keep a separator only when the probe already contains the complete row."
  (when (<= from row middle (1- to))
    (let* ((lf (position 10 block :start (- middle from) :end (- to from)))
           (at (- row from))
           (tab (and lf (position 9 block :start at :end lf))))
      (when tab
        (make-split :id (ascii-field block at tab) :row row :next (+ from lf 1))))))

(defun find-patient-row (fd start end patient block splits)
  "Byte offset of PATIENT's first row in the sorted group [START, END), or NIL.
On a hit also return the block's file offset and valid byte count, zero if evicted.
The stream keeps its position. Each step at least halves the remaining byte range and
drops the probed row, so a long payload is scanned in at most one step."
  (let* ((key (make-array 65 :element-type '(unsigned-byte 8)))
         (width (fill-seek-key key patient)))
    (declare (dynamic-extent key))
    (unless (and width (< start end)) (return-from find-patient-row nil))
    (let (;; LOW and HIGH are always row boundaries. Rows before LOW have smaller
          ;; keys. FOUND is the earliest matching row seen so far.
          (low start) (high end) (found nil) (slot 1)
          ;; BLOCK currently holds file bytes [FROM, TO).
          (from 0) (to 0))
      (declare (type octets block key) (type fixnum low high from to slot)
               (type simple-vector splits)
               (optimize (speed 3)))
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
                 (let ((limit (min high (+ row width))))
                   (unless (and (<= from row) (<= limit to))
                     (fill-block row (min high (+ row +seek-block+))))
                   (loop for k of-type fixnum from 0 below width
                         for at of-type fixnum from row
                         do (when (= at limit) (return -1))
                            (let ((order (- (aref block (- at from)) (aref key k))))
                              (unless (zerop order) (return order)))
                         finally (return 0))))
               (probe (middle)
                 (declare (type fixnum middle))
                 (let ((split (when (< slot (length splits)) (svref splits slot))))
                   (when split
                     (let ((id (split-id split)))
                       (return-from probe
                         (values (split-row split) (cond ((string< id patient) -1)
                                                         ((string= id patient) 0) (t 1))
                                 (split-next split))))))
                 (unless (and (<= from middle) (< middle to))
                   (let ((first (max low (- middle (floor +seek-block+ 2)))))
                     ;; HIGH can split a patient's run. A filter may need the
                     ;; subsequent events, so read ahead up to the group end.
                     (fill-block first (min end (+ first +seek-block+)))))
                 (let* ((row (row-start middle)) (order (compare-row row)))
                   (when (< slot (length splits))
                     (setf (svref splits slot) (block-split block from to row middle)))
                   (values row order (when (minusp order) (row-end middle))))))
        (loop while (< low high) do
          (multiple-value-bind (row order next) (probe (+ low (floor (- high low) 2)))
            (when (< slot (length splits))
              (setf slot (+ (* 2 slot) (if (minusp order) 1 0))))
            (cond ((minusp order) (setf low next))
                  (t (when (zerop order) (setf found row))
                     (setf high row)))))
        ;; A positive result often has its first events in the last probe.
        ;; Return the buffer window so the caller can continue in place.
        (if (and found (<= from found) (< found to))
            (values found from (- to from))
            (values found found 0))))))

(defun seek-patient (db start end patient)
  (let ((fd (sb-sys:fd-stream-fd db)))
    (check-group db fd start end)
    (find-patient-row fd start end patient (make-array +seek-block+ :element-type '(unsigned-byte 8))
                      (make-splits start end))))
