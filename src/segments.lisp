(in-package #:cqlbase)

;; The WAL always identifies the *logical* commit. The segment index names the
;; exact prefix of that history already folded into a sparse, partitioned base.
;; Moving this cutoff cannot invalidate a writer or create a change-feed event.
(defconstant +segment-count+ 64)
(defconstant +segment-index-size+ (+ 108 (* 20 +segment-count+) 4))
(defstruct segment generation size checksum)
(defstruct segment-index base through (bytes 0) (files (make-array +segment-count+ :initial-element nil)))

(defun segment-number (key)
  (let ((data (sb-ext:string-to-octets key :external-format :utf-8)))
    (mod (crc32 data (length data)) +segment-count+)))

(defun segment-file (root number segment)
  (merge-pathnames (format nil "segment-~2,'0D-~D.bin" number (segment-generation segment)) root))

(defun segment-index-file (root)
  (merge-pathnames "segments.bin" root))

(defun write-synced-bytes (path bytes)
  (with-open-file (out path :direction :output :if-exists :error :element-type '(unsigned-byte 8))
    (sb-posix:fchmod (sb-sys:fd-stream-fd out) #o600)
    (write-sequence bytes out)
    (finish-output out)
    (sb-posix:fsync (sb-sys:fd-stream-fd out))))

(defun write-segment-index (work index)
  (let ((data (make-array +segment-index-size+ :element-type '(unsigned-byte 8) :initial-element 0))
        (end (- +segment-index-size+ 4))
        (temp (segment-index-file work)))
    (setf (little-endian data 0 4) #x31535143) ; CQS1
    (replace data (segment-index-base index) :start1 4)
    (replace data (segment-index-through index) :start1 52)
    (setf (little-endian data 100 8) (segment-index-bytes index))
    (loop for item across (segment-index-files index) for at from 108 by 20
          when item do
            (setf (little-endian data at 8) (segment-generation item)
                  (little-endian data (+ at 8) 8) (segment-size item)
                  (little-endian data (+ at 16) 4) (segment-checksum item)))
    (setf (little-endian data end 4) (crc32 data end))
    (write-synced-bytes temp data)
    temp))

(defun read-segment-index (root head)
  (with-open-file (in (segment-index-file root) :element-type '(unsigned-byte 8))
    (unless (= +segment-index-size+ (file-length in)) (error "Invalid segment index length"))
    (let* ((data (read-octets in 0 +segment-index-size+))
           (end (- +segment-index-size+ 4))
           (base (subseq data 4 52)) (through (subseq data 52 100))
           (index (make-segment-index :base base :through through :bytes (little-endian data 100 8))))
      (unless (and (= #x31535143 (little-endian data 0 4))
                   (= (crc32 data end) (little-endian data end 4))
                   (valid-frame-p base) (incremental-frame-p base)
                   (not (segmented-frame-p base)) (zerop (frame-depth base))
                   (valid-frame-p through) (or (equalp base through) (segmented-frame-p through))
                   (= (frame-identity base) (frame-identity through) (frame-identity head))
                   (= (frame-slot base) (frame-slot through) (frame-slot head))
                   (<= (frame-generation base) (frame-generation through) (frame-generation head)))
        (error "Invalid segment index checksum or lineage"))
      (loop for i below +segment-count+ for at from 108 by 20
            for generation = (little-endian data at 8)
            for size = (little-endian data (+ at 8) 8)
            for crc = (little-endian data (+ at 16) 4) do
              (cond ((zerop generation)
                     (unless (zerop (+ size crc)) (error "Invalid empty segment ~D" i)))
                    (t
                     (unless (and (< (frame-generation base) generation)
                                  (<= generation (frame-generation through)) (plusp size))
                       (error "Invalid segment ~D" i))
                     (setf (aref (segment-index-files index) i)
                           (make-segment :generation generation :size size :checksum crc)))))
      index)))

(defun initial-segment-index (root head)
  ;; Legacy layers are already immutable. Their oldest parent is the full
  ;; snapshot. Defer walking and verifying the chain to the worker or reopen.
  (let ((base (if (zerop (frame-depth head)) head
                  (with-open-file (in (layer-file root 1) :element-type '(unsigned-byte 8))
                    (read-octets in 0 +frame-size+)))))
    (unless (and (valid-frame-p base) (incremental-frame-p base)
                 (not (segmented-frame-p base)) (zerop (frame-depth base))
                 (= (frame-identity head) (frame-identity base))
                 (= (frame-slot head) (frame-slot base))
                 (= (frame-generation head) (+ (frame-generation base) (frame-depth head))))
      (error "Invalid base for segment index"))
    (make-segment-index :base base :through base)))

;; A net change retains the original retractions and the final additions.
;; Intermediate versions cancel, including insert followed by delete. Keep
;; projection order and multiplicity, even for repeated Codings.
(defstruct net-change existed json removed added)

(defun map-layer-changes (data start visit)
  (with-input-from-string (in (sb-ext:octets-to-string data :start start :external-format :utf-8))
    (loop for row = (read-line in nil) while row
          for op = (char row 0)
          for tab = (position #\Tab row)
          for key = (subseq row 1 tab)
          for change = (make-net-change :existed (char/= op #\I)
                                         :json (when tab (subseq row (1+ tab)))) do
      (unless (and (find op "IRD") (if (char= op #\D) (null tab) tab))
        (error "Invalid segment operation"))
      (loop for ch = (peek-char nil in nil) while (and ch (find ch "+-"))
            do (read-char in)
               (if (char= ch #\+)
                   (push (read-line in) (net-change-added change))
                   (push (read-line in) (net-change-removed change))))
      (funcall visit (check-resource-key key) change))))

(defun fold-change (records key next)
  (let ((prior (gethash key records)))
    (when prior
      (unless (and (eq (not (null (net-change-json prior))) (net-change-existed next))
                   (equal (net-change-added prior) (net-change-removed next)))
        (error "Broken change history at ~A" key))
      (setf (net-change-existed next) (net-change-existed prior)
            (net-change-removed next) (net-change-removed prior)))
    (if (or (net-change-existed next) (net-change-json next))
        (setf (gethash key records) next)
        (remhash key records))))

(defun segment-payload (records)
  (sb-ext:string-to-octets
   (with-output-to-string (out)
     (loop for key in (sort (loop for k being the hash-keys of records collect k) #'string<)
           for change = (gethash key records)
           for json = (net-change-json change) do
             (write-char (cond ((null json) #\D) ((net-change-existed change) #\R) (t #\I)) out)
             (write-string key out)
             (when json (write-char #\Tab out) (write-string json out))
             (terpri out)
             (dolist (row (reverse (net-change-removed change))) (write-char #\- out) (write-line row out))
             (dolist (row (reverse (net-change-added change))) (write-char #\+ out) (write-line row out))))
   :external-format :utf-8))

(defun load-segment (root number item records)
  (when item
    (with-open-file (in (segment-file root number item) :element-type '(unsigned-byte 8))
      (unless (= (file-length in) (segment-size item)) (error "Invalid segment length at ~D" number))
      (let ((data (read-octets in 0 (segment-size item))))
        (unless (= (crc32 data (length data)) (segment-checksum item))
          (error "Invalid segment checksum at ~D" number))
        (map-layer-changes data 0
           (lambda (key change)
             (unless (and (= number (segment-number key)) (null (gethash key records)))
               (error "Misplaced or duplicate segment key ~A" key))
             (setf (gethash key records) change)))))))

(defmethod recover-segments (root head)
  (let ((index (read-segment-index root head)))
    (values (read-tail root head (segment-index-through index)) (segment-index-base index) index)))

(defmethod restore-segments ((reader database) index)
  ;; Validate all partitions as one logical batch. A Patient and its events
  ;; can live in different partitions and must see the same final state.
  (let ((records (make-hash-table :test 'equal)))
    (loop for item across (segment-index-files index) for number from 0
          do (load-segment (store-root reader) number item records))
    (if (plusp (hash-table-count records))
        (restore-layer reader (segment-payload records) 0)
        (setf (database-overlay reader) (make-overlay)))
    (setf (overlay-bytes (database-overlay reader)) (segment-index-bytes index))))
