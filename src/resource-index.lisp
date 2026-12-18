(in-package #:cqlbase)

;; Raw resources are sorted lines of Type/id, a tab and the original JSON. The
;; index holds one fixed-width little-endian entry per line, in the same order:
;;
;;    0  8 octets  absolute offset of the key
;;    8  8 octets  JSON length in octets
;;   16  4 octets  key length
;;   20  4 octets  CRC-32 of the key
;;   24  4 octets  CRC-32 of the JSON
;;   28  4 octets  CRC-32 of the preceding 28 octets
(defconstant +resource-entry-size+ 32)

(defun little-endian (bytes start size)
  (loop for i below size sum (ash (aref bytes (+ start i)) (* 8 i))))

(defun (setf little-endian) (value bytes start size)
  (dotimes (i size value)
    (setf (aref bytes (+ start i)) (ldb (byte 8 (* 8 i)) value))))

(defun check-resource-key (key)
  (let ((slash (position #\/ key)))
    (unless (and slash (<= 3 (length key) 129)) (error "Invalid resource key ~S" key))
    (check-type-name (subseq key 0 slash))
    (check-id (subseq key (1+ slash)))
    key))

(defun write-resource-entry (out offset key json)
  "Write one entry to the octet stream OUT. OFFSET is where KEY starts in the final file."
  (check-type offset (unsigned-byte 63))
  (check-resource-key key)
  (when (or (zerop (length json)) (find #\Newline json))
    (error "Resource JSON for ~A must be one non-empty line" key))
  (let ((entry (make-array +resource-entry-size+ :element-type '(unsigned-byte 8)))
        (key-bytes (sb-ext:string-to-octets key :external-format :utf-8))
        (json-bytes (sb-ext:string-to-octets json :external-format :utf-8)))
    (setf (little-endian entry 0 8) offset
          (little-endian entry 8 8) (length json-bytes)
          (little-endian entry 16 4) (length key-bytes)
          (little-endian entry 20 4) (crc32 key-bytes (length key-bytes))
          (little-endian entry 24 4) (crc32 json-bytes (length json-bytes))
          (little-endian entry 28 4) (crc32 entry 28))
    (write-sequence entry out)))

(defun check-resource-layout (db index-start count data-start data-end)
  (unless (and (typep count 'unsigned-byte)
               (<= 0 data-start data-end index-start)
               (<= (+ index-start (* count +resource-entry-size+)) (file-length db)))
    (error "Invalid or truncated resource index")))

(defun read-resource-key (db index-start count data-start data-end ordinal)
  "Check one entry and its key. Return the key, and the offset, length and CRC-32 of its
JSON, followed by the offset of the key."
  (let* ((entry (read-octets db (+ index-start (* ordinal +resource-entry-size+))
                             +resource-entry-size+))
         (offset (little-endian entry 0 8))
         (json-size (little-endian entry 8 8))
         (key-size (little-endian entry 16 4))
         (json-start (+ offset key-size 1))
         (next (+ json-start json-size 1)))
    (unless (= (crc32 entry 28) (little-endian entry 28 4))
      (error "Checksum mismatch in resource index entry ~D" ordinal))
    ;; Sizes come from the file. Bound them before allocating any buffer.
    ;; The first and last records must also meet the ends of the data.
    (unless (and (<= 3 key-size 129) (plusp json-size)
                 (if (zerop ordinal) (= offset data-start) (> offset data-start))
                 (if (= ordinal (1- count)) (= next data-end) (< next data-end)))
      (error "Resource index entry ~D is out of bounds" ordinal))
    (let ((bytes (read-octets db offset (1+ key-size))))
      (unless (= (crc32 bytes key-size) (little-endian entry 20 4))
        (error "Checksum mismatch in resource key ~D" ordinal))
      (unless (= (aref bytes key-size) 9)
        (error "Missing tab after resource key ~D" ordinal))
      (values (check-resource-key
               (sb-ext:octets-to-string bytes :end key-size :external-format :latin-1))
              json-start json-size (little-endian entry 24 4) offset))))

(defun read-resource-json (db key start size crc)
  (let ((bytes (read-octets db start (1+ size))))
    (unless (= (crc32 bytes size) crc)
      (error "Checksum mismatch in JSON of ~A" key))
    (unless (= (aref bytes size) 10)
      (error "Missing newline after ~A" key))
    (sb-ext:octets-to-string bytes :end size :external-format :utf-8)))

(defun resource-at (db index-start count data-start data-end ordinal)
  "Return the key, the JSON, the record's offset and the offset just past its newline.
A full scan must also check that keys increase and that each record starts where the
previous one ended."
  (check-resource-layout db index-start count data-start data-end)
  (unless (and (integerp ordinal) (< -1 ordinal count))
    (error "Resource ordinal ~A is out of range" ordinal))
  (multiple-value-bind (key start size crc offset)
      (read-resource-key db index-start count data-start data-end ordinal)
    (values key (read-resource-json db key start size crc) offset (+ start size 1))))

(defun find-resource-json (db index-start count data-start data-end key)
  "Return the original JSON stored under the exact KEY, or NIL if there is none."
  (check-resource-layout db index-start count data-start data-end)
  (let ((low 0) (high count))
    (loop while (< low high) do
      (let ((middle (floor (+ low high) 2)))
        (multiple-value-bind (found start size crc)
            (read-resource-key db index-start count data-start data-end middle)
          (cond ((string= key found)
                 (return (read-resource-json db found start size crc)))
                ((string< key found) (setf high middle))
                (t (setf low (1+ middle)))))))))
