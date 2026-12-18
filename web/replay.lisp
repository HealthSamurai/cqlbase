(in-package #:playground)

;; Build a real change sequence once at startup. Visitors can only read the
;; rendered steps. Their query text never reaches this temporary store.
(defun demo-observation (id patient)
  (format nil "{\"resourceType\":\"Observation\",\"id\":\"~A\",\"subject\":{\"reference\":\"Patient/~A\"},\"code\":{\"coding\":[{\"system\":\"http://loinc.org\",\"code\":\"17861-6\"}]}}" id patient))

(defun demo-patient (id)
  (format nil "{\"resourceType\":\"Patient\",\"id\":\"~A\"}" id))

(defun demo-value (v)
  (ecase v (:absent "absent") ((nil) "false") ((t) "true")))

(defun replay-step (index count rows)
  (let* ((labels #("Initial snapshot" "New patient" "New calcium test" "Corrected patient reference" "Patient removed"))
         (description #("Only A has a calcium test. Subscribe to receive the three current values and a cursor."
                        "D joins the dataset without a calcium test. The cohort size stays the same."
                        "An Observation for C matches the query. Only C needs a new result."
                        "The lab corrects the test from C to B. Both values change in one commit."
                        "A and the associated test are deleted together. B still matches."))
         (last (= index 4)))
    (markup
     (:section :class "replay-step"
      (:div :class "replay-meta" (:span "Calcium test · LOINC 17861-6") (:span "Step " (esc (total (1+ index))) " / 5"))
      (:h3 (esc (aref labels index)))
      (:p (esc (aref description index)))
      (:div :class "feed-count" (:strong (esc (total count))) (if (= count 1) (htm " match") (htm " matches"))
       (:span "Generation " (esc (total index))))
      (:div :class "feed-rows"
       (dolist (row rows)
         (let ((op (getf row :operation)))
           (htm (:div :class "feed-row"
                 (:strong "Patient " (esc (getf row :patient)))
                 (:span (esc (string-downcase op)))
                 (:code (unless (eq op :initial)
                          (htm (esc (demo-value (getf row :before))) " → "))
                        (esc (demo-value (getf row :after)))))))))
      (:div :class "feed-actions"
       (:span "Read-only replay")
       (:button :class "primary" :type "button"
                :hx-get (format nil "/?replay=~D" (if last 0 (1+ index))) :hx-target "#replay-content"
                (if last (htm "Replay") (htm "Next change"))
                (str (icon (if last "rotate-ccw" "chevron-right")))))))))

(defun build-replay ()
  (engine::call-with-workspace
   (uiop:temporary-directory)
   (lambda (work)
     (let* ((input (merge-pathnames "sample.ndjson" work))
            (root (merge-pathnames "demo.store/" work))
            (steps (make-array 5)))
       (with-open-file (out input :direction :output :external-format :utf-8)
         (dolist (id '("A" "B" "C")) (write-line (demo-patient id) out))
         (write-line (demo-observation "original" "A") out))
       (engine:create-store root (list input))
       (engine:with-live-database (live root :durable t)
         (engine:materialize-cql live "calcium" (uiop:read-file-string "web/examples/calcium.cql") "Result")
         (multiple-value-bind (rows token count) (engine:subscribe-view live "calcium")
           (setf (aref steps 0)
                 (replay-step 0 count (loop for id in '("A" "B" "C")
                                            collect (list :patient id :operation :initial :after (gethash id rows)))))
           (engine:apply-batch live (list (engine:insert-resource (demo-patient "D"))))
           (engine:apply-batch live (list (engine:insert-resource (demo-observation "test" "C"))))
           (engine:apply-batch live (list (engine:replace-resource "Observation/test" (demo-observation "test" "B"))))
           (engine:apply-batch live (list (engine:delete-resource "Patient/A")
                                          (engine:delete-resource "Observation/original")))
           (loop for i from 1 to 4 do
             (multiple-value-bind (page next) (engine:view-changes root "calcium" token :limit 1)
               (let ((entry (first page)))
                 (assert (= i (getf entry :generation)))
                 (setf (aref steps i) (replay-step i (getf entry :after-count) (getf entry :changes))
                       token next))))
           (assert (null (engine:view-changes root "calcium" token)))))
       steps))))

(defparameter *replay* (build-replay))
