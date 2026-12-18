(in-package #:cqlbase)

(defun merge-edits (edits scan callback)
  "Merge sorted base (key,value) pairs with sparse replacements and tombstones."
  (let ((keys (sort (loop for key being the hash-keys of edits collect key) #'string<))
        (count 0))
    (labels ((emit (key value)
               (when value (incf count) (funcall callback key value)))
             (edit () (let ((key (pop keys))) (emit (copy-seq key) (gethash key edits)))))
      (funcall scan (lambda (key value)
                      (loop while (and keys (string< (first keys) key)) do (edit))
                      (if (equal (first keys) key) (edit) (emit key value))))
      (loop while keys do (edit)))
    count))

(defun posting-id (row)
  (subseq row 0 (position #\Tab row)))

(defun posting-resource (kind row)
  (let ((start (1+ (position #\Tab row))))
    (concatenate 'string (ecase kind (:exists-observation "Observation/") (:exists-condition "Condition/"))
                 (subseq row start (position #\Tab row :start start)))))

(defun map-current-group (db key callback &optional patient)
  "Merge one coding group's immutable rows with the surviving edited rows.
Nested planner probes restore the outer stream position, including on errors."
  (let* ((overlay (database-overlay db))
         (edits (and overlay (gethash key (overlay-groups overlay))))
         (rows (when edits (group-edit-rows edits)))
         (in (database-stream db))
         (previous (file-position in))
         (group (gethash key (database-groups db)))
         (start (when group
                  (if patient
                      (seek-patient in (posting-group-start group) (posting-group-end group) patient)
                      (posting-group-start group)))))
    (when patient
      (setf rows (remove-if-not (lambda (row) (equal patient (posting-id row))) rows)))
    (unwind-protect
         (progn
           (when start
             (file-position in start)
             (loop repeat (posting-group-rows group)
                   while (or (null patient) (< (file-position in) (posting-group-end group)))
                   for row = (read-line in)
                   while (or (null patient) (equal patient (posting-id row)))
                   unless (and edits (nth-value 1 (gethash (posting-resource (first key) row)
                                                           (overlay-records overlay))))
                     do (loop while (and rows (string< (first rows) row)) do (funcall callback (pop rows)))
                        (funcall callback row)))
           (mapc callback rows))
      (file-position in previous))))

(defun map-edited-matches (db plan callback per-event minimum &optional patient)
  "Count once per patient or distinct event, applying filters after retractions."
  (check-coverage (database-counts db) plan)
  (let ((filter (getf plan :where)) (last nil) (event nil) (hits 0) (matches 0))
    (map-current-group
     db (list (getf plan :operation) (getf plan :system) (getf plan :code))
     (lambda (row)
       (let ((id (posting-id row)))
         (unless (equal id last) (setf last id event nil hits 0))
         (unless (or (equal row event) (and (not per-event) (plusp hits)))
           (setf event row)
           (when (or (null filter) (eq t (event-test filter row)))
             (incf hits)
             (when (or (null minimum) (= minimum hits))
               (incf matches)
               (when callback (funcall callback id)))))))
     patient)
    matches))
