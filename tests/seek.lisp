(in-package #:cqlbase)

;; (test-seek WORK) writes synthetic groups under the directory WORK and checks
;; seek-patient against a linear reader. Load it after src/seek.lisp.

(defun seek-octets (text)
  (sb-ext:string-to-octets text :external-format :utf-8))

(defun seek-order (a b)
  "The bytewise order of LC_ALL=C sort."
  (let ((at (mismatch a b)))
    (and at (< at (length b))
         (or (= at (length a)) (< (aref a at) (aref b at))))))

(defun write-seek-groups (path groups)
  "Write each list of (id . event) as a sorted group. Return their byte bounds."
  (with-open-file (out path :direction :output :if-exists :supersede
                            :element-type '(unsigned-byte 8))
    ;; A preceding line stands for the header and the population.
    (write-sequence (seek-octets (format nil "header~%")) out)
    (loop for group in groups
          for start = (file-position out)
          do (dolist (row (sort (mapcar (lambda (row)
                                          (seek-octets (format nil "~A~C~A~%" (car row) #\Tab (cdr row))))
                                        group)
                                #'seek-order))
               (write-sequence row out))
          collect (cons start (file-position out)))))

(defun linear-offsets (path start end)
  "Map every ID in the group to its first offset. Read and compare every row."
  (let ((offsets (make-hash-table :test 'equal)))
    (with-open-file (in path :element-type '(unsigned-byte 8))
      (file-position in start)
      (let ((bytes (make-array (- end start) :element-type '(unsigned-byte 8))))
        (assert (= (length bytes) (read-sequence bytes in)))
        (loop with row = 0 while (< row (length bytes)) do
          (let ((id (map 'string #'code-char
                         (subseq bytes row (position 9 bytes :start row)))))
            (unless (gethash id offsets) (setf (gethash id offsets) (+ start row))))
          (setf row (1+ (position 10 bytes :start row))))))
    offsets))

(defun traced-seek (db start end patient)
  "Return the offset, the number of reads and the number of bytes requested."
  (let ((reads 0) (bytes 0))
    (sb-int:encapsulate 'read-block-at 'test-seek
                        (lambda (function fd buffer size offset)
                          ;; The octet before START only confirms the boundary.
                          (assert (<= (1- start) offset (+ offset size) end))
                          (incf reads)
                          (incf bytes size)
                          (funcall function fd buffer size offset)))
    (unwind-protect (values (seek-patient db start end patient) reads bytes)
      (sb-int:unencapsulate 'read-block-at 'test-seek))))

(defun check-seek-groups (path groups probes)
  (let ((bounds (write-seek-groups path groups)))
    (with-open-file (db path :external-format :utf-8)
      (read-line db)
      (let ((position (file-position db)))
        (loop for (start . end) in bounds
              for oracle = (linear-offsets path start end)
              do (let ((splits (make-splits start end))
                       (buffer (make-array +seek-block+ :element-type '(unsigned-byte 8))))
                   (flet ((check (id)
                          (let ((actual (traced-seek db start end id))
                                (expected (gethash id oracle))
                                (warm (find-patient-row (sb-sys:fd-stream-fd db)
                                                        start end id buffer splits)))
                            (assert (and (eql expected actual) (eql expected warm)) ()
                                    "~S in [~D, ~D): expected ~S, got ~S cold and ~S warm"
                                    id start end expected actual warm))))
                     (mapc #'check probes)
                     (loop for id being the hash-keys of oracle do (check id)))))
        (assert (= position (file-position db)))))
    bounds))

(defun random-seek-id (state)
  ;; A tiny alphabet makes prefixes, punctuation and duplicates common.
  (let ((id (make-string (1+ (random 4 state)))))
    (map-into id (lambda () (char "-.09AZaz" (random 8 state))))))

(defun seek-fails-p (db start end)
  (handler-case (progn (seek-patient db start end "A") nil)
    (error () t)))

(defun test-read-retry (path)
  ;; A short read followed by a kernel EFAULT must preserve the prefix.
  ;; Use a null pread destination once to reproduce the errno on any Linux CPU.
  (let ((bytes (make-array 8 :element-type '(unsigned-byte 8) :initial-element 255))
        (calls 0))
    (with-open-file (in path :element-type '(unsigned-byte 8))
      (sb-int:encapsulate 'read-block-at 'test-read-retry
        (lambda (read fd buffer size offset)
          (case (incf calls)
            (1 (funcall read fd buffer 2 offset))
            (2 (funcall read fd (sb-sys:int-sap 0) size offset))
            (3 (funcall read fd buffer size offset))
            (otherwise (error "Unexpected extra read")))))
      (unwind-protect (read-exactly (sb-sys:fd-stream-fd in) bytes 0 6)
        (sb-int:unencapsulate 'read-block-at 'test-read-retry)))
    (assert (= calls 3))
    (assert (equalp bytes #(104 101 97 100 101 114 255 255)))))

(defun test-seek-window (path)
  ;; A duplicate Coding and a record spanning several blocks share a patient.
  ;; The same ID also occurs at the start of the next coding group.
  (let* ((huge (format nil "z~C~A" #\Tab (make-string 20000 :initial-element #\λ)))
         (rows (list (cons "A" "a") (cons "A" "a") (cons "A" huge)
                     (cons "AA" "b") (cons "B" "c") (cons "B" "d")))
         (bounds (write-seek-groups path (list rows '(("B" . "next")))))
         (start (caar bounds)) (end (cdar bounds))
         (splits (make-splits start end))
         (buffer (make-array +seek-block+ :element-type '(unsigned-byte 8))))
    (with-open-file (db path :external-format :utf-8)
      (dolist (id '("B" "A" "AA" "A" "B"))
        (multiple-value-bind (row from size)
            (find-patient-row (sb-sys:fd-stream-fd db) start end id buffer splits)
          (assert (<= start from row end))
          (assert (<= (+ from size) end))
          (let ((n (map-events db from (length rows) nil t nil :patient id :end-offset end
                               :block buffer :pos (- row from) :end size)))
            (assert (= n (if (equal id "AA") 1 2)))))))))

(defun test-seek (work)
  "Check seek-patient under the directory WORK. Return T, or signal an error."
  (let* ((path (merge-pathnames "seek" (uiop:ensure-directory-pathname work)))
         (state (sb-ext:seed-random-state 61))
         (z64 (make-string 64 :initial-element #\Z))
         (z63 (subseq z64 1))
         (y64 (concatenate 'string z63 "Y"))
         (special (list "A" "A-" "A-1" "A.1" "A0" "AA" "Aa" "a" "-" "." "0" "z"
                        z63 y64 z64))
         ;; None of these can be stored, so all must be absent.
         (invalid (list "" "Å" "λ" (format nil "A~Ce" #\Tab) (format nil "A~%") " "
                        (concatenate 'string z64 "Z")))
         (lambdas (make-string 50000 :initial-element #\λ)))
    (test-seek-window path)
    (test-read-retry path)
    ;; Adjacent groups share IDs. Only the requested group may answer.
    (check-seek-groups path
                       (list (mapcar (lambda (id) (cons id "e")) special)
                             '(("A" . "next") ("AA" . "next"))
                             '(("B" . "only"))
                             nil
                             (loop for id in special
                                   append (loop for n below 4 collect (cons id n))))
                       (append special invalid '("B" "C" "zz")))
    ;; Random groups, with rows around the block size and longer than a block.
    (loop repeat 60 do
      (check-seek-groups
       path
       (loop repeat 3 collect
         (loop repeat (random 60 state)
               collect (cons (random-seek-id state)
                             (format nil "~D~C~A" (random 1000 state) #\Tab
                                     (case (random 12 state)
                                       (0 (subseq lambdas 0 (random 50000 state)))
                                       (1 (make-string (+ 16370 (random 20 state))
                                                       :initial-element #\x))
                                       (2 (format nil "I~C~A" #\Tab "😀é"))
                                       (t ""))))))
       (append invalid (loop repeat 40 collect (random-seek-id state)))))
    ;; Every alignment of a short row near the end of a block.
    (loop for size from (- +seek-block+ 80) to (+ +seek-block+ 4) do
      (check-seek-groups path
                         (list (list (cons "A" (make-string size :initial-element #\x))
                                     (cons z63 "e") (cons z64 "e") (cons z64 "f")))
                         (list "AA" y64)))
    ;; A large group costs a logarithmic number of reads, even when one patient
    ;; owns most of it.
    (destructuring-bind ((start . end))
        (write-seek-groups
         path (list (append (loop for n below 40000
                                  collect (cons (format nil "p~5,'0D" n) "event"))
                            (loop for n below 40000
                                  collect (cons "q" (format nil "~5,'0D" n))))))
      (let ((oracle (linear-offsets path start end)))
        (with-open-file (db path :external-format :utf-8)
          (dolist (id '("p00000" "p00001" "p19999" "p39999" "q" "o" "p2" "p20000x" "r"))
            (multiple-value-bind (offset reads bytes) (traced-seek db start end id)
              (assert (eql (gethash id oracle) offset))
              (assert (<= reads 20))
              (assert (< bytes (floor (- end start) 3))))))))
    ;; Long payloads are read once, not once per halving step.
    (destructuring-bind ((start . end))
        (write-seek-groups path (list (loop for id in '("A" "B" "C")
                                            collect (cons id (make-string 2000000 :initial-element #\λ)))))
      (with-open-file (db path :external-format :utf-8)
        (dolist (id '("A" "B" "C" "0" "D"))
          (assert (< (nth-value 2 (traced-seek db start end id))
                     (* 11/10 (- end start)))))))
    ;; An empty group is an ordinary miss. Malformed bounds are errors.
    (destructuring-bind ((start . end)) (write-seek-groups path '((("A" . "e") ("B" . "é"))))
      (with-open-file (db path :external-format :utf-8)
        (assert (eql start (seek-patient db start end "A")))
        (dolist (edge (list 0 start end)) (assert (null (seek-patient db edge edge "A"))))
        (loop for (from to) in (list (list end start) (list -1 end) (list start (1+ end))
                                     (list (1+ end) (1+ end)) (list (1+ start) end)
                                     (list start (1- end)) (list (1+ start) (1+ start))
                                     (list nil end) (list start nil) (list 0.0 end)
                                     (list start (ash 1 80)))
              do (assert (seek-fails-p db from to) () "Accepted bounds ~S ~S" from to))
        (assert (handler-case (progn (seek-patient db start end nil) nil)
                  (error () t)))))
    (delete-file path)
    t))
