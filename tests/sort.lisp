(in-package #:cqlbase)

;; (test-sort-rows WORK) sorts synthetic rows under the directory WORK and
;; compares each file with an in-memory sort. Load it after src/sort.lisp.

(defun sort-test-octets (text)
  (sb-ext:string-to-octets text :external-format :utf-8))

(defun sort-test-before-p (a b)
  "The bytewise order of LC_ALL=C sort."
  (let ((at (mismatch a b)))
    (and at (< at (length b))
         (or (= at (length a)) (< (aref a at) (aref b at))))))

(defun sort-test-write (path rows &key (last-newline t))
  (with-open-file (out path :direction :output :if-exists :supersede
                            :element-type '(unsigned-byte 8))
    (loop for (row . more) on rows
          do (write-sequence row out)
             (when (or more last-newline) (write-byte 10 out)))))

(defun sort-test-read (path)
  (with-open-file (in path :element-type '(unsigned-byte 8))
    (let ((bytes (make-array (file-length in) :element-type '(unsigned-byte 8))))
      (assert (= (length bytes) (read-sequence bytes in)))
      bytes)))

(defun sort-test-files (path)
  (mapcar #'file-namestring (uiop:directory-files (uiop:pathname-directory-pathname path))))

(defun check-sort-rows (path rows &rest options)
  "Sort ROWS, given as octets or text, and compare every byte of the file."
  (let ((rows (mapcar (lambda (row) (if (stringp row) (sort-test-octets row) row)) rows))
        (expected (merge-pathnames "expected" path)))
    (sort-test-write expected (sort (copy-list rows) #'sort-test-before-p))
    ;; Both spellings of the last row must give the same file.
    (dolist (last-newline '(t nil))
      (sort-test-write path rows :last-newline last-newline)
      ;; An empty last row cannot be written without its LF.
      (when (or last-newline (plusp (length (first (last rows)))))
        (assert (equal path (apply #'sort-rows path options)))
        (assert (equalp (sort-test-read expected) (sort-test-read path)) ()
                "Wrong order for ~D rows with ~S" (length rows) options)))
    (delete-file expected)
    (assert (equal (list (file-namestring path)) (sort-test-files path)))))

(defun random-sort-row (state)
  ;; A tiny alphabet makes prefixes and duplicates common. It includes octets
  ;; below and above LF, and two to four octet characters.
  (let ((row (make-string (case (random 20 state)
                            (0 (random 3000 state))
                            (1 (+ 20 (random 100 state)))
                            (t (random 12 state))))))
    (map-into row (lambda () (char (format nil "~C~C~C AAAa-.é東😀" (code-char 0) #\Tab (code-char 11))
                                   (random 13 state))))))

(defun sort-test-fails-p (function)
  (handler-case (progn (funcall function) nil)
    (error () t)))

(defun run-sort-tests (path)
  (let* ((state (sb-ext:seed-random-state 78))
         (tab (string #\Tab))
         (ids '("A" "A-" "A-1" "A.1" "A0" "AA" "Aa" "a" "-" "." "0" "Z"))
         (rows (append (loop for id in ids
                             append (list (format nil "P~A" id)
                                          (format nil "P~A~AObservation/~A" id tab id)
                                          (format nil "O~A" id) (format nil "O~A" id)
                                          (format nil "Xhttp://é~A東~A~A~A😀" tab tab id tab)))
                       (list "" "" tab (string (code-char 0)) (string (code-char 11)) "é" "😀" "東")))
         (long (make-string 300000 :initial-element #\λ)))
    (check-sort-rows path nil)
    (check-sort-rows path '(""))
    (check-sort-rows path '("only"))
    (check-sort-rows path rows)
    (dolist (fan-in '(2 3 5 16))
      (check-sort-rows path rows :budget 1024 :fan-in fan-in)
      (check-sort-rows path (reverse rows) :budget 1024 :fan-in fan-in)
      ;; More references than one memory load holds, all equal or all empty.
      (check-sort-rows path (make-list 700 :initial-element "same") :budget 1024 :fan-in fan-in)
      (check-sort-rows path (make-list 700 :initial-element "") :budget 1024 :fan-in fan-in))
    ;; Random rows around and above each buffer size.
    (loop repeat 150
          for rows = (loop repeat (random 250 state) collect (random-sort-row state))
          do (check-sort-rows path rows :budget (+ 1024 (random 6000 state))
                                        :fan-in (+ 2 (random 14 state)))
             (check-sort-rows path rows))
    ;; Every length near the slice, output block and row buffer of a small budget.
    (loop for size from 1 to 1100
          for text = (make-string size :initial-element #\x)
          do (check-sort-rows path (list (concatenate 'string text "b") text "x"
                                         (concatenate 'string text tab) text
                                         (concatenate 'string text "a"))
                              :budget 1024 :fan-in (+ 2 (mod size 3))))
    ;; Long rows that tie past every buffer, including exact duplicates.
    (let ((rows (append (loop for end in '("b" "" "a" "" "é")
                              collect (concatenate 'string long end))
                        (list long "λ" (subseq long 0 299999) "z"))))
      (check-sort-rows path rows :budget 65536 :fan-in 2)
      (check-sort-rows path rows :budget 65536)
      (check-sort-rows path rows))
    ;; The budget bounds allocation, whatever the number and length of the rows.
    (sort-test-write path (mapcar #'sort-test-octets
                                  (append (list long long)
                                          (loop repeat 100000
                                                collect (format nil "~36R" (random (expt 36 9) state)))
                                          (list (concatenate 'string long long long)))))
    (let ((before (sb-ext:get-bytes-consed)))
      (sort-rows path :budget 65536 :fan-in 8)
      (let ((used (- (sb-ext:get-bytes-consed) before)))
        (assert (< used 1500000) () "Sorting allocated ~D bytes" used)))
    ;; A failure in a later pass must remove the scratch file.
    (flet ((prepare ()
             (sort-test-write path (loop repeat 400 collect (sort-test-octets (random-sort-row state)))))
           (sort-small () (sort-rows path :budget 1024 :fan-in 2)))
      (dolist (failing '(1 2 3))
        (prepare)
        (let ((passes 0))
          (sb-int:encapsulate 'merge-sort-pass 'test-sort
                              (lambda (function &rest arguments)
                                (multiple-value-prog1 (apply function arguments)
                                  (when (= failing (incf passes)) (error "Injected failure")))))
          (unwind-protect (assert (sort-test-fails-p #'sort-small))
            (sb-int:unencapsulate 'merge-sort-pass 'test-sort))
          (assert (= failing passes)))
        (assert (equal (list (file-namestring path)) (sort-test-files path))))
      ;; A file that already has the scratch name is neither used nor deleted.
      (prepare)
      (let ((other (merge-pathnames "rows-sort" path)) (kept (list (sort-test-octets "keep"))))
        (sort-test-write other kept)
        (assert (sort-test-fails-p #'sort-small))
        (assert (equalp (sort-test-octets (format nil "keep~%")) (sort-test-read other)))
        (delete-file other)))
    (dolist (options '((:budget 1023) (:budget nil) (:fan-in 1) (:fan-in 2.0)
                       (:budget 1024 :fan-in 17)))
      (assert (sort-test-fails-p (lambda () (apply #'sort-rows path options)))))
    (assert (sort-test-fails-p (lambda () (sort-rows (merge-pathnames "missing" path)))))))

(defun test-sort-rows (work)
  "Check sort-rows in a new directory under WORK. Return T, or signal an error."
  (let ((directory (merge-pathnames "sort-test/" (uiop:ensure-directory-pathname (truename work)))))
    (when (uiop:directory-exists-p directory) (error "~A already exists" directory))
    (ensure-directories-exist directory)
    (unwind-protect (run-sort-tests (merge-pathnames "rows" directory))
      (uiop:delete-directory-tree directory :validate t))
    t))
