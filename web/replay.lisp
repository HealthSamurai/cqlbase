(in-package #:playground)

;; Replay a real change sequence once at startup. Visitors can only read the
;; rendered generations. Their query text never reaches this temporary store.
(defun demo-observation (id patient &optional (status "final"))
  (format nil "{\"resourceType\":\"Observation\",\"id\":\"~A\",\"status\":\"~A\",\"subject\":{\"reference\":\"Patient/~A\"},\"code\":{\"coding\":[{\"system\":\"http://loinc.org\",\"code\":\"17861-6\"}]}}" id status patient))

(defun demo-patient (id)
  (format nil "{\"resourceType\":\"Patient\",\"id\":\"~A\"}" id))

(defparameter *demo-resources*
  (append (list (demo-observation "original" "A")) (mapcar #'demo-patient '("A" "B" "C"))))

;; Label, explanation and the batch to commit as (operation key json).
(defparameter *demo-events*
  `(("New patient D" "D joins the dataset without a calcium test."
     (:insert "Patient/D" ,(demo-patient "D")))
    ("New test for C" "A calcium test arrives for C. Only C needs a new result."
     (:insert "Observation/test" ,(demo-observation "test" "C")))
    ("Test corrected, C → B" "The lab reassigns the test from C to B. Both results change in one commit."
     (:replace "Observation/test" ,(demo-observation "test" "B" "corrected")))
    ("Patient A deleted" "Patient A and the associated test are deleted together."
     (:delete "Patient/A") (:delete "Observation/original"))))

;; ROWS maps every patient to a value after the commit. RESOURCES holds
;; (key before after) with the exact text read from the store.
(defstruct generation label description count rows changes resources)

(defun entered-p (change)
  (and (eq t (getf change :after)) (not (eq t (getf change :before)))))
(defun left-p (change)
  (and (eq t (getf change :before)) (not (eq t (getf change :after)))))

(defun apply-changes (rows changes)
  "Advance a copy of the subscribed snapshot and check it against the feed."
  (let ((next (make-hash-table :test 'equal)))
    (maphash (lambda (id value) (setf (gethash id next) value)) rows)
    (dolist (change changes next)
      (let ((id (getf change :patient)) (after (getf change :after)))
        (assert (eq (getf change :before) (gethash id next :absent)))
        (if (eq after :absent) (remhash id next) (setf (gethash id next) after))))))

(defun commit-event (live root event)
  (destructuring-bind (label description &rest batch) event
    (flet ((read-batch ()
             (engine:with-store (db root)
               (loop for (nil key) in batch collect (engine:get-resource db key)))))
      (let ((before (read-batch)))
        (engine:apply-batch
         live (loop for (operation key json) in batch
                    collect (ecase operation
                              (:insert (engine:insert-resource json))
                              (:replace (engine:replace-resource key json))
                              (:delete (engine:delete-resource key)))))
        (make-generation :label label :description description
                         :resources (mapcar #'list (mapcar #'second batch) before (read-batch)))))))

(defun initial-generation (root rows count)
  (make-generation
   :label "Initial snapshot" :count count :rows rows
   :description "Only A has a calcium test. Subscribing returns every current result and a cursor."
   :resources (engine:with-store (db root)
                (loop for json in *demo-resources*
                      for key = (engine::original-key json)
                      collect (list key nil (engine:get-resource db key))))))

(defun record-replay (source)
  (engine::call-with-workspace
   (uiop:temporary-directory)
   (lambda (work)
     (let ((input (merge-pathnames "sample.ndjson" work))
           (root (merge-pathnames "demo.store/" work)))
       (with-open-file (out input :direction :output :external-format :utf-8)
         (dolist (json *demo-resources*) (write-line json out)))
       (engine:create-store root (list input))
       (engine:with-live-database (live root :durable t)
         (engine:materialize-cql live "calcium" source "Result")
         (multiple-value-bind (rows token count) (engine:subscribe-view live "calcium")
           (let ((history (list (initial-generation root rows count))))
             (dolist (event *demo-events*) (push (commit-event live root event) history))
             (setf history (nreverse history))
             (loop for step in (rest history) for i from 1 do
               (multiple-value-bind (page next) (engine:view-changes root "calcium" token :limit 1)
                 (let ((entry (first page)))
                   (assert (= i (getf entry :generation)))
                   (setf rows (apply-changes rows (getf entry :changes))
                         token next
                         (generation-rows step) rows
                         (generation-changes step) (getf entry :changes)
                         (generation-count step) (getf entry :after-count)))))
             (assert (null (engine:view-changes root "calcium" token)))
             (assert (equalp rows (engine:view-result live "calcium")))
             (coerce history 'vector))))))))

;; Timeline. Positions across are percentages, so one SVG fits every width.
(defparameter +plot-top+ 46)
(defparameter +plot-base+ 146)
(defparameter +lanes-top+ 216)
(defparameter +lane-height+ 32)

(defun column (i) (format nil "~D%" (+ 10 (* 20 i))))
(defun column-end (i) (if (= i 4) "100%" (column (1+ i))))

(defun size-chart (history selected)
  (let* ((counts (map 'list #'generation-count history))
         (top (max 1 (reduce #'max counts))))
    (flet ((y (n) (round (- +plot-base+ (* (- +plot-base+ +plot-top+) (/ n top))))))
      (markup
       (loop for n from 0 to top do
         (htm (:line :class "guide-line" :x1 "10%" :x2 "100%" :y1 (y n) :y2 (y n))
              (:text :class "chart-label" :x 14 :y (+ 4 (y n)) (esc (total n)))))
       (loop for i from 0 for n in counts for y = (y n) do
         (htm (:rect :class "size-area" :x (column i) :width (if (= i 4) "10%" "20%")
                     :y y :height (- +plot-base+ y))
              (:line :class "size-line" :x1 (column i) :x2 (column-end i) :y1 y :y2 y)))
       (loop for i from 1 for (old new) on counts while new unless (= old new) do
         (htm (:line :class "size-line" :x1 (column i) :x2 (column i) :y1 (y old) :y2 (y new))))
       (loop for i from 0 for n in counts for old = n then previous for previous = n do
         (htm (:circle :class (if (= i selected) "size-point selected" "size-point")
                       :cx (column i) :cy (y n) :r (if (= i selected) 8 5))
              (:text :class "chart-value" :x (column i) :y (+ (y n) (if (< n old) 26 -16))
                     (esc (total n)))))))))

(defun patient-lanes (history)
  (let ((ids (sort (remove-duplicates
                    (loop for step across history
                          append (loop for id being the hash-keys of (generation-rows step) collect id))
                    :test #'equal)
                   #'string<)))
    (markup
     (loop for id in ids for y from +lanes-top+ by +lane-height+ do
       (htm (:text :class "lane-name" :x 14 :y (+ y 5) (esc id)))
       (loop with values = (map 'vector (lambda (step) (gethash id (generation-rows step) :absent)) history)
             for start = 0 then end while (< start (length values))
             ;; Draw each unchanged run once so adjoining segments leave no seams.
             for value = (aref values start)
             for end = (or (position value values :start start :test-not #'eq) (length values))
             unless (eq value :absent) do
               (htm (:line :class (if (eq value t) "lane-in" "lane-out")
                           :x1 (column start) :x2 (column-end (1- end)) :y1 y :y2 y)))
       (loop for step across history for i from 0
             for change = (find id (generation-changes step) :test #'equal
                                                             :key (lambda (row) (getf row :patient)))
             when (and change (or (entered-p change) (left-p change))) do
               (htm (:circle :class (if (entered-p change) "mark-entered" "mark-left")
                             :cx (column i) :cy y :r 7)))))))

(defun timeline (history selected expression)
  (markup
   (:section :class "card" :aria-labelledby "timeline-title"
    (:div :class "card-head timeline-head"
     (:div (:h2 :id "timeline-title" "Patients with a calcium test")
           (:code (esc expression)))
     (:div :class "legend" :aria-hidden "true"
      (:span (:svg (:line :class "lane-in" :x1 0 :x2 18 :y1 5 :y2 5)) "In cohort")
      (:span (:svg (:line :class "lane-out" :x1 0 :x2 18 :y1 5 :y2 5)) "Not matching")
      (:span (:svg (:circle :class "mark-entered" :cx 9 :cy 5 :r 5)) "Entered")
      (:span (:svg (:circle :class "mark-left" :cx 9 :cy 5 :r 3.5)) "Left")))
    (:div :class "timeline"
     (loop for step across history for i from 0 do
       (htm (:a :class "event" :id (format nil "event-~D" i) :data-generation i
                :href (format nil "/?replay=~D" i) :hx-get (format nil "/?replay=~D" i)
                :aria-current (when (= i selected) "step")
                (:small (if (zerop i) (htm "Start") (htm "Event " (esc (total i)))))
                (esc (generation-label step)))))
     (:div :class "event-space")
     (:svg :height (+ +lanes-top+ (* +lane-height+ 4) -4) :role "img"
           :aria-label (format nil "Cohort size after each event: ~{~D~^, ~}. The lanes show membership by patient."
                               (map 'list #'generation-count history))
      (:text :class "chart-label" :x 14 :y 18 "Cohort size")
      (str (size-chart history selected))
      (:text :class "chart-label" :x 14 :y (- +lanes-top+ 24) "Membership by patient")
      (str (patient-lanes history)))))))

(defun change-summary (step previous)
  (let ((entered (count-if #'entered-p (generation-changes step)))
        (left (count-if #'left-p (generation-changes step)))
        (count (generation-count step)))
    (cond ((null previous) "The subscription starts here.")
          ((= 0 entered left) "Cohort membership is unchanged.")
          (t (format nil "~:[~*~;~D entered~]~:[~;, ~]~:[~*~;~D left~]. ~A"
                     (plusp entered) entered (and (plusp entered) (plusp left)) (plusp left) left
                     (if (= count (generation-count previous))
                         (format nil "The total stays at ~D." count)
                         (format nil "The total changes from ~D to ~D."
                                 (generation-count previous) count)))))))

(defun replay-value (value)
  (if (eq value :absent)
      (markup (:span :class "value absent" "absent"))
      (result-value value)))

(defun roster (step)
  (let* ((changes (generation-changes step))
         (removed (loop for change in changes
                        when (eq :absent (getf change :after)) collect (getf change :patient)))
         (ids (sort (append removed (loop for id being the hash-keys of (generation-rows step) collect id))
                    #'string<)))
    (markup
     (:ul :class "members" :aria-label "Patient results"
      (dolist (id ids)
        (let ((change (find id changes :test #'equal :key (lambda (row) (getf row :patient)))))
          (htm
           (:li :class "member"
            (:strong "Patient " (esc id))
            (when change
              (destructuring-bind (class label)
                  (cond ((entered-p change) '("entered" "Entered"))
                        ((left-p change) '("left" "Left"))
                        ((eq :absent (getf change :after)) '("left" "Deleted"))
                        (t '("added" "Added")))
                (htm (:span :class (format nil "change ~A" class) (esc label)))))
            (:span :class "values"
             (when change
               (htm (str (replay-value (getf change :before))) (str (icon "chevron-right"))))
             (str (replay-value (gethash id (generation-rows step) :absent))))))))))))

;; Only whitespace differs from the stored text. Member order is preserved.
(defun json-lines (json)
  (labels ((quoted (value) (with-output-to-string (out) (yason:encode value out)))
           (pad (depth text) (format nil "~VA~A" (* 2 depth) "" text))
           (body (parts) (loop for (part . more) on parts
                               append (if more
                                          (append (butlast part)
                                                  (list (format nil "~A," (car (last part)))))
                                          part)))
           (walk (value depth prefix)
             (flet ((block-of (open close parts)
                      (append (list (pad depth (format nil "~A~A" prefix open)))
                              (body parts) (list (pad depth close)))))
               (cond ((hash-table-p value)
                      (block-of "{" "}" (loop for key being the hash-keys of value using (hash-value item)
                                              collect (walk item (1+ depth)
                                                            (format nil "~A: " (quoted key))))))
                     ((and (vectorp value) (not (stringp value)))
                      (block-of "[" "]" (map 'list (lambda (item) (walk item (1+ depth) "")) value)))
                     (t (list (pad depth (format nil "~A~A" prefix (quoted value)))))))))
    (walk (yason:parse json :json-arrays-as-vectors t) 0 "")))

(defun version-view (title class json other &optional (lines #'json-lines))
  (let ((compare (when other (funcall lines other))))
    (markup
     (:div :class class (:h3 (esc title))
      (:pre :tabindex 0 :aria-label (format nil "FHIR JSON, ~A" title)
       (dolist (line (funcall lines json))
         (htm (:span :class (when (and other (not (member line compare :test #'equal))) "differs")
               (cl-ppcre:register-groups-bind (indent key value) ("^( *)(\"[^\"]*\": )?(.*)$" line)
                 (htm (str indent)
                      (when key (htm (:b :class "type" (esc key))))
                      (if (uiop:string-prefix-p "\"" value)
                          (htm (:i :class "string" (esc value)))
                          (htm (esc value)))))
               (fmt "~%")))))))))

(defun resource-view (entry open)
  (destructuring-bind (key before after) entry
    (markup
     (:details :class "resource" :open open
      (:summary (str (icon "braces")) (:code (esc key))
       (cond ((null before) (htm (:span :class "change entered" "Created")))
             ((null after) (htm (:span :class "change left" "Deleted")))
             (t (htm (:span :class "change updated" "Updated"))))
       (str (icon "chevron-down")))
      (:div :class "versions"
       (when before (htm (str (version-view "Before" "before" before after))))
       (when after (htm (str (version-view "After" "after" after before)))))))))

(defun render-generation (history index expression)
  (let* ((step (aref history index))
         (previous (when (plusp index) (aref history (1- index))))
         (count (generation-count step))
         (resources (generation-resources step)))
    (markup
     (str (timeline history index expression))
     (:div :class "details"
      (:section :class "card event-detail" :aria-labelledby "event-title"
       (:h2 :id "event-title" (esc (generation-label step)))
       (:p (esc (generation-description step)))
       (:div :class "cohort" :id "event-summary"
        (:strong (esc (total count)) (if (= count 1) (htm " patient") (htm " patients")) " in cohort")
        " " (:p (esc (change-summary step previous))))
       (str (roster step)))
      (:section :class "card resources" :aria-labelledby "resources-title"
       (:div :class "card-head"
        (:h2 :id "resources-title" "FHIR resources")
        (:span "Generation " (esc (total index))
               (when (and previous (rest resources)) (htm " · one commit"))))
       (loop for entry in resources for i from 0
             do (str (resource-view entry (or (plusp index) (zerop i))))))))))

(defun build-replay ()
  (let* ((source (uiop:read-file-string "web/examples/calcium.cql"))
         (expression (string-trim '(#\Space #\Newline) (subseq source (search "exists" source))))
         (history (record-replay source)))
    (assert (= 5 (length history)))
    (coerce (loop for i below (length history) collect (render-generation history i expression))
            'vector)))

(defun render-replay-page (generation)
  (markup
   "<!DOCTYPE html>"
   (:html :lang "en"
    (str (page-head "Change feed"))
    (:body :class "feed"
     (:header
      (:a :class "brand" :href "/" (:img :alt "" :src "/assets/mark.svg") "CQLbase")
      (:span :class "slash" "/") (:span :class "page-name" "Change feed")
      (:div :class "top-actions"
       (:span :class "synthetic" (str (icon "flask-conical")) "Synthetic data")
       (:a :href "/live" (str (icon "database")) "Live Playground")
       (:a :href "/" (str (icon "square-terminal")) "CQL console")))
     (:main
      (:div :class "feed-heading"
       (:div (:h1 "Change feed")
             (:p "Replay four recorded changes or " (:a :class "live-link" :href "/live" "edit FHIR resources in Live Playground") "."))
       (:div :class "player"
        (:span :class "keys" (:kbd "←") (:kbd "→") "Step through")
        (:button :type "button" :id "restart" (str (icon "rotate-ccw")) "Restart")
        (:button :type "button" :id "play" :class "primary" (str (icon "play")) (:span "Play"))))
      (:div :id "generation" :hx-target "this" :hx-sync "this:drop" :hx-replace-url "true"
       (str generation)))
     (:div :id "announce" :role "status" "")
     (:div :role "status" :id "toast" :hidden t "")))))

(defparameter *replay* (build-replay))
