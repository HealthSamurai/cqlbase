(in-package #:cqlbase)

;; Sort the staging rows bytewise, like LC_ALL=C sort, in bounded memory.
;; The first phase sorts as many rows as fit and writes them back over the bytes
;; they came from, so staging becomes a sequence of sorted runs. Each following
;; pass merges up to FAN-IN adjacent runs from one file into the same byte range
;; of another. Staging and one scratch file swap roles between passes, so the
;; peak disk use is twice the input.
;;
;; Rows are compared without their LF. Including it would place A<LF> after
;; A<TAB>, because the tab is the smaller octet. The word comparisons assume a
;; little-endian machine.
(deftype sort-octets () '(simple-array (unsigned-byte 8) (*)))

;; A row in memory is one fixnum, its start above its length. Both fit in 30 bits.
(deftype sort-refs () '(simple-array (unsigned-byte 62) (*)))
(defconstant +sort-length-bits+ 30)

(declaim (inline sort-word sort-newline sort-compare))

(defun sort-word (text at)
  (declare (type sort-octets text) (type (unsigned-byte 31) at))
  (sb-sys:with-pinned-objects (text)
    (sb-sys:sap-ref-64 (sb-sys:vector-sap text) at)))

(defun sort-newline (text start end)
  "Index of the first LF in TEXT from START below END, or NIL."
  (declare (type sort-octets text) (type (unsigned-byte 31) start end))
  ;; Skip eight octets at a time. A zero octet in X marks an LF.
  (loop while (<= (+ start 8) end)
        do (let ((x (logxor (sort-word text start) #x0a0a0a0a0a0a0a0a)))
             (declare (type (unsigned-byte 64) x))
             (unless (zerop (logand (ldb (byte 64 0) (- x #x0101010101010101))
                                    (logxor x #xffffffffffffffff)
                                    #x8080808080808080))
               (return)))
           (incf start 8))
  (loop while (< start end)
        do (when (= 10 (aref text start)) (return start))
           (incf start)))

(defun sort-compare (text a a-size b b-size)
  "Negative, zero or positive as the octets at A sort before, with or after those at B."
  (declare (type sort-octets text) (type (unsigned-byte 31) a a-size b b-size))
  (let ((size (min a-size b-size)) (i 0))
    (declare (type (unsigned-byte 31) size i))
    (loop while (<= (+ i 8) size)
          do (let* ((x (sort-word text (+ a i))) (y (sort-word text (+ b i)))
                    (d (logxor x y)))
               (declare (type (unsigned-byte 64) x y d))
               (unless (zerop d)
                 ;; The lowest differing octet comes first in the file.
                 (let ((shift (logandc2 (1- (integer-length (logand d (ldb (byte 64 0) (- d))))) 7)))
                   (declare (type (integer 0 56) shift))
                   (return-from sort-compare
                     (- (logand 255 (ash x (- shift))) (logand 255 (ash y (- shift))))))))
             (incf i 8))
    (loop while (< i size)
          do (let ((d (- (aref text (+ a i)) (aref text (+ b i)))))
               (unless (zerop d) (return-from sort-compare d)))
             (incf i))
    (- a-size b-size)))

(defun sort-memory (text refs spare count)
  "Merge sort the first COUNT row references. SPARE holds half as many."
  (declare (type sort-octets text) (type sort-refs refs spare) (type (unsigned-byte 31) count)
           (optimize (speed 1)))
  (labels ((after-p (a b)
             (declare (type (unsigned-byte 62) a b))
             (plusp (sort-compare text (ash a (- +sort-length-bits+)) (ldb (byte +sort-length-bits+ 0) a)
                                  (ash b (- +sort-length-bits+)) (ldb (byte +sort-length-bits+ 0) b))))
           (insertion (start end)
             (declare (type (unsigned-byte 31) start end))
             (loop for i of-type (unsigned-byte 31) from (1+ start) below end
                   do (let ((ref (aref refs i)) (j i))
                        (declare (type (unsigned-byte 31) j))
                        (loop while (and (> j start) (after-p (aref refs (1- j)) ref))
                              do (setf (aref refs j) (aref refs (1- j)))
                                 (decf j))
                        (setf (aref refs j) ref))))
           (recur (start end)
             (declare (type (unsigned-byte 31) start end))
             (if (<= (- end start) 8)
                 (insertion start end)
                 (let ((middle (+ start (floor (- end start) 2))))
                   (declare (type (unsigned-byte 31) middle))
                   (recur start middle)
                   (recur middle end)
                   ;; Nothing to do if the halves are already in order.
                   (when (after-p (aref refs (1- middle)) (aref refs middle))
                     (replace spare refs :start2 start :end2 middle)
                     (let ((left 0) (left-end (- middle start)) (right middle) (to start))
                       (declare (type (unsigned-byte 31) left left-end right to))
                       (loop while (and (< left left-end) (< right end))
                             do (if (after-p (aref spare left) (aref refs right))
                                    (setf (aref refs to) (aref refs right) right (1+ right))
                                    (setf (aref refs to) (aref spare left) left (1+ left)))
                                (incf to))
                       (replace refs spare :start1 to :start2 left :end2 left-end)))))))
    (recur 0 count)))

(defstruct (sort-sink (:constructor make-sort-sink (stream block)))
  stream (block nil :type sort-octets) (fill 0 :type (unsigned-byte 31)))

(defun flush-sort-sink (sink)
  (write-sequence (sort-sink-block sink) (sort-sink-stream sink) :end (sort-sink-fill sink))
  (setf (sort-sink-fill sink) 0))

(defun write-sort-octets (sink text start end)
  (declare (type sort-octets text) (type (unsigned-byte 31) start end) (optimize (speed 1)))
  (let ((block (sort-sink-block sink)) (size (- end start)))
    (when (> size (- (length block) (sort-sink-fill sink))) (flush-sort-sink sink))
    (if (> size (length block))
        (write-sequence text (sort-sink-stream sink) :start start :end end)
        (progn
          (replace block text :start1 (sort-sink-fill sink) :start2 start :end2 end)
          (incf (sort-sink-fill sink) size)))))

(defun write-sorted-runs (staging text refs spare block)
  "Sort each memory load of STAGING in place. Return the run bounds in file order."
  (declare (type sort-octets text) (type sort-refs refs spare) (optimize (speed 1)))
  (with-open-file (in staging :element-type '(unsigned-byte 8))
    ;; OUT only revisits octets that IN has already delivered.
    (with-open-file (out staging :direction :output :if-exists :overwrite
                                 :element-type '(unsigned-byte 8))
      (let ((sink (make-sort-sink out block)) (bounds (list 0)) (fill 0))
        (declare (type (unsigned-byte 31) fill))
        (loop
          (setf fill (read-sequence text in :start fill))
          (when (zerop fill) (return (nreverse bounds)))
          (let ((count 0) (next 0) (start (first bounds)))
            (declare (type (unsigned-byte 31) count next))
            (loop while (< count (length refs))
                  do (let ((end (sort-newline text next fill)))
                       (unless end (return))
                       (setf (aref refs count) (logior (ash next +sort-length-bits+) (- end next))
                             next (1+ end))
                       (incf count)))
            (cond ((plusp count)
                   (sort-memory text refs spare count)
                   (file-position out start)
                   (loop for i below count
                         for row = (ash (aref refs i) (- +sort-length-bits+))
                         do (write-sort-octets sink text row
                                               (+ row 1 (ldb (byte +sort-length-bits+ 0) (aref refs i)))))
                   (flush-sort-sink sink)
                   (push (+ start next) bounds))
                  (t
                   ;; A row longer than the buffer is a run by itself, already in place.
                   (loop
                     (incf start fill)
                     (setf fill (read-sequence text in))
                     (when (zerop fill) (error "Truncated row in ~A" staging))
                     (let ((end (sort-newline text 0 fill)))
                       (when end
                         (setf next (1+ end))
                         (return))))
                   (push (+ start next) bounds)))
            ;; Keep what follows the run. SBCL's REPLACE handles the overlap.
            (replace text text :start2 next :end2 fill)
            (decf fill next)))))))

(defstruct (sort-reader (:constructor make-sort-reader (base limit next end)))
  ;; The slice [BASE, LIMIT) of the buffer. Its octets [ROW, FILL) are loaded and
  ;; the rest of the run is [NEXT, END) in the file.
  (base 0 :type (unsigned-byte 31)) (limit 0 :type (unsigned-byte 31))
  (next 0 :type (unsigned-byte 62)) (end 0 :type (unsigned-byte 62))
  (row base :type (unsigned-byte 31)) (fill base :type (unsigned-byte 31))
  ;; The LF ending the current row, or FILL for a row longer than the slice.
  (row-end base :type (unsigned-byte 31))
  (long nil) (done nil))

(defun load-sort-reader (reader in text)
  "Append octets of the run to the slice."
  (let* ((fill (sort-reader-fill reader)) (next (sort-reader-next reader))
         (size (min (- (sort-reader-limit reader) fill) (- (sort-reader-end reader) next))))
    (file-position in next)
    (unless (and (plusp size) (= (+ fill size) (read-sequence text in :start fill :end (+ fill size))))
      (error "Cannot read a sort run at byte ~D" next))
    (incf (sort-reader-fill reader) size)
    (incf (sort-reader-next reader) size)))

(defun start-sort-row (reader in text row)
  "Make the row at index ROW current."
  (declare (type sort-octets text) (type (unsigned-byte 31) row) (optimize (speed 1)))
  (let* ((fill (sort-reader-fill reader)) (end (sort-newline text row fill)))
    (setf (sort-reader-row reader) row (sort-reader-long reader) nil)
    (cond (end (setf (sort-reader-row-end reader) end))
          ((and (= row fill) (= (sort-reader-next reader) (sort-reader-end reader)))
           (setf (sort-reader-done reader) t))
          (t
           (let* ((base (sort-reader-base reader)) (kept (+ base (- fill row))))
             (replace text text :start1 base :start2 row :end2 fill)
             (setf (sort-reader-row reader) base (sort-reader-fill reader) kept)
             (load-sort-reader reader in text)
             (let ((end (sort-newline text kept (sort-reader-fill reader))))
               (setf (sort-reader-long reader) (null end)
                     (sort-reader-row-end reader) (or end (sort-reader-fill reader)))))))))

(defun write-sort-row (reader in text sink)
  "Copy the current row with its LF and move to the next one."
  (declare (type sort-octets text) (optimize (speed 1)))
  (loop while (sort-reader-long reader)
        do (write-sort-octets sink text (sort-reader-row reader) (sort-reader-fill reader))
           (let ((base (sort-reader-base reader)))
             (setf (sort-reader-row reader) base (sort-reader-fill reader) base)
             (load-sort-reader reader in text)
             (let ((end (sort-newline text base (sort-reader-fill reader))))
               (setf (sort-reader-long reader) (null end)
                     (sort-reader-row-end reader) (or end (sort-reader-fill reader))))))
  (let ((next (1+ (sort-reader-row-end reader))))
    (write-sort-octets sink text (sort-reader-row reader) next)
    (start-sort-row reader in text next)))

(defun long-rows-ordered-p (a b in sink)
  "Compare the unloaded rest of two long rows through the emptied output block."
  (flush-sort-sink sink)
  (let* ((block (sort-sink-block sink)) (half (floor (length block) 2))
         (a-next (sort-reader-next a)) (b-next (sort-reader-next b)))
    (declare (type sort-octets block) (type (unsigned-byte 62) a-next b-next))
    (loop
      (let ((size (min half (- (sort-reader-end a) a-next) (- (sort-reader-end b) b-next))))
        (file-position in a-next)
        (let ((a-size (read-sequence block in :end size)))
          (file-position in b-next)
          (unless (and (plusp size)
                       (= size a-size (- (read-sequence block in :start half :end (+ half size)) half)))
            (error "Cannot compare sort runs at bytes ~D and ~D" a-next b-next)))
        (loop for i below size
              for x = (aref block i)
              for y = (aref block (+ half i))
              do (cond ((= x y) (when (= x 10) (return-from long-rows-ordered-p t)))
                       (t (return-from long-rows-ordered-p
                            (or (= x 10) (and (/= y 10) (< x y)))))))
        (incf a-next size)
        (incf b-next size)))))

(defun merge-sort-runs (in text sink bounds)
  "Merge the adjacent runs delimited by BOUNDS with a tree of losers."
  (declare (type sort-octets text) (optimize (speed 1)))
  (let* ((count (1- (length bounds))) (slice (floor (length text) count))
         (readers (coerce (loop for (start end) on bounds
                                for i below count
                                collect (make-sort-reader (* i slice) (* (1+ i) slice) start end))
                          'simple-vector))
         (losers (make-array count :element-type '(unsigned-byte 31) :initial-element 0)))
    (declare (type (unsigned-byte 31) count slice))
    (labels ((ordered-p (i j)
               (let ((a (svref readers i)) (b (svref readers j)))
                 (declare (type sort-reader a b))
                 (cond ((sort-reader-done a) nil)
                       ((sort-reader-done b) t)
                       (t (let ((order (sort-compare
                                        text
                                        (sort-reader-row a) (- (sort-reader-row-end a) (sort-reader-row a))
                                        (sort-reader-row b) (- (sort-reader-row-end b) (sort-reader-row b)))))
                            ;; A long row fills its slice, so it can only tie with
                            ;; another long row. A shorter prefix sorts first.
                            (if (and (zerop order) (sort-reader-long a) (sort-reader-long b))
                                (long-rows-ordered-p a b in sink)
                                (<= order 0)))))))
             (play (node)
               ;; Node N has children 2N and 2N+1. The readers are the leaves.
               (declare (type (unsigned-byte 31) node))
               (if (>= node count)
                   (- node count)
                   (let ((a (play (* 2 node))) (b (play (1+ (* 2 node)))))
                     (declare (type (unsigned-byte 31) a b))
                     (if (ordered-p a b)
                         (progn (setf (aref losers node) b) a)
                         (progn (setf (aref losers node) a) b))))))
      (loop for reader across readers do (start-sort-row reader in text (sort-reader-base reader)))
      (let ((winner (play 1)))
        (declare (type (unsigned-byte 31) winner))
        (loop until (sort-reader-done (svref readers winner))
              do (write-sort-row (svref readers winner) in text sink)
                 (loop for node of-type (unsigned-byte 31) = (floor (+ winner count) 2)
                         then (floor node 2)
                       while (plusp node)
                       do (when (ordered-p (aref losers node) winner)
                            (rotatef (aref losers node) winner))))))))

(defun merge-sort-pass (from to text block bounds fan-in)
  "Merge every FAN-IN adjacent runs of FROM into TO. Return the new bounds."
  (with-open-file (in from :element-type '(unsigned-byte 8))
    (with-open-file (out to :direction :output :if-exists :overwrite :element-type '(unsigned-byte 8))
      (let ((sink (make-sort-sink out block)))
        (prog1 (cons (first bounds)
                     (loop while (rest bounds)
                           do (let ((group (loop repeat (1+ fan-in) for bound in bounds collect bound)))
                                (merge-sort-runs in text sink group)
                                (setf bounds (nthcdr (1- (length group)) bounds)))
                           collect (first bounds)))
          (flush-sort-sink sink))))))

(defun terminate-last-row (staging)
  "Add a missing final LF, as sort does. Return the file size."
  (with-open-file (file staging :direction :io :if-exists :overwrite :element-type '(unsigned-byte 8))
    (let ((size (file-length file)))
      (when (plusp size)
        (file-position file (1- size))
        (unless (= 10 (read-byte file))
          (file-position file size)
          (write-byte 10 file)
          (incf size)))
      size)))

(defun sort-rows (staging &key (budget (* 16 1024 1024)) (fan-in 32))
  "Sort the LF-terminated rows of the file STAGING in place, like LC_ALL=C sort.
Keep duplicates. BUDGET bounds the row, index and output buffers in octets,
whatever the row length. FAN-IN is the largest number of runs merged at once.
The scratch file beside STAGING is removed on any exit. After an error STAGING
itself may be partly sorted or incomplete, so discard it. Return STAGING."
  (check-type budget (integer 1024 #.(ash 1 30)))
  (unless (typep fan-in `(integer 2 ,(floor budget 64)))
    (error "The sort fan-in must be between 2 and ~D, got ~S" (floor budget 64) fan-in))
  (let* ((file (truename staging))
         ;; Keep the type, because RENAME-FILE fills a missing one from the source.
         (scratch (make-pathname :name (concatenate 'string (pathname-name file) "-sort")
                                 :defaults file))
         (size (terminate-last-row file))
         (block-size (min 65536 (floor budget 8)))
         ;; A reference takes 8 octets and the merge needs half as many again.
         (rows (max 1 (min size (floor budget 48))))
         (spare-rows (ceiling rows 2))
         (text-size (min size (- budget block-size (* 8 (+ rows spare-rows)))))
         (owned nil))
    (when (plusp size)
      (let* ((text (make-array text-size :element-type '(unsigned-byte 8)))
             (block (make-array block-size :element-type '(unsigned-byte 8)))
             (bounds (write-sorted-runs file text
                                        (make-array rows :element-type '(unsigned-byte 62))
                                        (make-array spare-rows :element-type '(unsigned-byte 62))
                                        block)))
        (when (cddr bounds)
          (unwind-protect
               (let ((from file) (to scratch))
                 ;; Never overwrite or delete a file that this call did not create.
                 (with-open-file (out scratch :direction :output :if-exists :error
                                              :element-type '(unsigned-byte 8))
                   (declare (ignorable out))
                   (setf owned t))
                 (loop while (cddr bounds)
                       do (setf bounds (merge-sort-pass from to text block bounds fan-in))
                          (rotatef from to))
                 (when (equal from scratch) (rename-file scratch file)))
            (when owned (uiop:delete-file-if-exists scratch))))))
    staging))
