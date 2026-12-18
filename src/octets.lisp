(in-package #:cqlbase)

(deftype octets () '(simple-array (unsigned-byte 8) (*)))

(declaim (inline octets-at-p))
(defun octets-at-p (key block start width)
  (declare (type octets key block) (type fixnum start width))
  (loop for i below width always (= (aref key i) (aref block (+ start i)))))

;; Indexed reads must stay on the file descriptor pinned by open-database.
(sb-alien:define-alien-routine ("pread" read-block-at) sb-alien:long
  (fd sb-alien:int) (buffer sb-sys:system-area-pointer)
  (size sb-alien:unsigned-long) (offset sb-alien:long))

(defun read-into (fd bytes offset size &optional (start 0))
  "Read up to SIZE octets at OFFSET into BYTES starting at START."
  (declare (type octets bytes) (type fixnum start size))
  (assert (<= 0 start (+ start size) (length bytes)))
  (sb-sys:with-pinned-objects (bytes)
    (flet ((fetch () (read-block-at fd (sb-sys:sap+ (sb-sys:vector-sap bytes) start)
                                   size offset)))
      (let ((n (fetch)))
        ;; Pinning prevents movement, but SBCL on ARM64 can write-protect
        ;; the buffer after GC. A Lisp store trips the write barrier that
        ;; a kernel copy cannot. Retry once, preserving any earlier bytes.
        (if (and (minusp n) (= (sb-alien:get-errno) sb-posix:efault))
            (progn (fill bytes 0 :start start :end (+ start size)) (fetch))
            n)))))

(defun read-exactly (fd bytes offset size)
  "Fill the first SIZE octets without moving the stream position."
  (declare (type octets bytes) (type fixnum offset size))
  (assert (<= 0 size (length bytes)))
  (let ((done 0))
    (declare (type fixnum done))
    (loop while (< done size) do
      (let ((n (read-into fd bytes (+ offset done) (- size done) done)))
        (cond ((plusp n) (incf done n))
              ((zerop n) (error "Truncated snapshot at byte ~D" (+ offset done)))
              ((/= (sb-alien:get-errno) sb-unix:eintr)
               (error "Cannot read snapshot at byte ~D: ~A" (+ offset done)
                      (sb-int:strerror (sb-alien:get-errno)))))))))

(defun read-octets (stream offset size)
  (let ((bytes (make-array size :element-type '(unsigned-byte 8))))
    (read-exactly (sb-sys:fd-stream-fd stream) bytes offset size)
    bytes))

;; Gzip trailers and the fixed-width resource index use the same IEEE CRC-32.
(declaim (type (simple-array (unsigned-byte 32) (256)) *crc-table*))
(defparameter *crc-table*
  (let ((table (make-array 256 :element-type '(unsigned-byte 32))))
    (dotimes (i 256 table)
      (let ((crc i))
        (loop repeat 8 do (setf crc (logxor (ash crc -1) (if (oddp crc) #xEDB88320 0))))
        (setf (aref table i) crc)))))

(defun extend-crc (crc octets end)
  "Extend the inverted CRC-32 with the first END octets."
  (declare (type (unsigned-byte 32) crc) (type octets octets) (type fixnum end)
           (optimize (speed 2)))
  (dotimes (i end crc)
    (setf crc (logxor (ash crc -8)
                      (aref *crc-table* (logand #xFF (logxor crc (aref octets i))))))))

(defun crc32 (bytes end)
  (logxor #xFFFFFFFF (extend-crc #xFFFFFFFF bytes end)))
