(in-package #:playground)

(defun measure-page (fragment)
  (markup
   "<!DOCTYPE html>"
   (:html :lang "en"
    (str (page-head "Live CMS130" :live t :measure t))
    (:body :class "feed live measure"
     (:header
      (:a :class "brand" :href "/" (:img :alt "" :src "/assets/mark.svg") "CQLbase")
      (:span :class "slash" "/") (:span :class "page-name" "Live CMS130")
      (:div :class "top-actions"
       (:span :class "synthetic" (str (icon "flask-conical")) "Synthetic data only")
       (:a :href "/live" (str (icon "database")) "Live Playground")
       (:a :href "/" (str (icon "square-terminal")) "CQL console")))
     (:main :hx-target "#measure-workspace" :hx-sync "this:drop" :hx-swap "outerHTML settle:0ms"
            :hx-history "false" (str fragment))
     (:div :id "toast" :role "status" :hidden t "")))))

(defun measure-intro ()
  (measure-page
   (markup
    (:section :class "card loading" :id "start-live"
     :hx-post "/cms130" :hx-vals "{\"action\":\"start\"}" :hx-trigger "load" :hx-target "this"
     (:h1 "Colorectal cancer screening")
     (:p "Opening your private CMS130 database…")
     (:noscript "Enable JavaScript to start the interactive dashboard.")))))

(defun measure-fields (session action &optional patient)
  (markup
   (:input :type "hidden" :name "action" :value action)
   (:input :type "hidden" :name "csrf" :value (live-session-csrf session))
   (:input :type "hidden" :name "revision" :value (study-revision (live-session-data session)))
   (when patient (htm (:input :type "hidden" :name "patient" :value patient)))))

(defun measure-heading (session)
  (markup
   (:div :class "feed-heading"
    (:div (:h1 "Colorectal cancer screening")
     (:p "CMS130 · 2026 measurement period · 64 synthetic patients"))
    (:form :method "post" :action "/cms130" :hx-post "/cms130"
           :hx-confirm "Reset your CMS130 database and remove all changes?"
     (str (measure-fields session "reset"))
     (:button :class "outline" :id "measure-reset" :type "submit" (str (icon "rotate-ccw")) "Reset")))))

(defun measure-metrics (score)
  (let* ((eligible (score-eligible score)) (screened (score-screened score))
         (rate (when (plusp eligible) (/ (* 100 screened) eligible))))
    (markup
     (:section :class "card measure-metrics" :aria-label "CMS130 score" :aria-live "polite"
      (:div :class "measure-rate"
       (:svg :width "68" :height "68" :viewBox "0 0 68 68" :aria-hidden "true"
        (:circle :cx "34" :cy "34" :r "28" :class "ring-track")
        (:circle :cx "34" :cy "34" :r "28" :class "ring-fill" :pathLength "100"
                 :transform "rotate(-90 34 34)" :stroke-dasharray (format nil "~,3F 100" (or rate 0))))
       (:div "Screening rate"
        (:strong :id "screening-rate" (esc (if rate (format nil "~,2F%" rate) "N/A")))))
      (loop for label in '("Initial population" "Denominator" "Exclusions" "Eligible" "Screened")
            for number in (list (score-population score) (score-denominator score)
                              (score-excluded score) eligible screened)
            do (htm (:div (esc label) (:strong (esc (total number))))))))))

(defun state-label (state)
  (ecase state (:gap "Care gap") (:screened "Screened") (:excluded "Excluded") (:outside "Outside population")))

(defun case-label (study id) (format nil "Patient ~2,'0D" (case-number study id)))

(defun measure-grid (study score selected)
  (markup
   (:section :class "card cases"
    (:div :class "card-head" (:h2 "Patient cohort") (:span "Select a patient"))
    (:div :id "patient-grid" :role "group" :aria-label "Synthetic patients"
     (loop for patient in (study-patients study) for n from 1
           for state = (gethash patient (score-states score))
           for label = (format nil "Patient ~2,'0D · ~A" n (state-label state))
           do (htm (:button :type "button" :aria-pressed (if (equal patient selected) "true" "false")
                            :aria-label label :title label :data-state (string-downcase state)
                            :hx-get (format nil "/cms130?patient=~A" patient)
                            (esc (format nil "~2,'0D" n))))))
    (:div :class "case-key"
     (loop for state in '(:screened :gap :excluded :outside)
           for count in (list (score-screened score) (- (score-eligible score) (score-screened score))
                              (score-excluded score) (- (length (study-patients study)) (score-denominator score)))
           do (htm (:span (:i :data-state (string-downcase state) "") (esc (state-label state))
                      (:b (esc (total count))))))))))

(defun raw-label (value) (ecase value ((t) "true") ((nil) "false") (:null "null")))

(defun measure-explanation (id state added)
  (case state
    (:outside "This patient is outside the initial population. Adding a procedure will not change the score.")
    (:excluded "An exclusion applies. A positive numerator for this patient does not count toward the rate.")
    (:screened (if added "A completed colonoscopy is on file. The patient counts toward the screening rate."
                   "This patient already meets the screening rule. A second screening cannot count twice."))
    (:gap (if (equal id (measure-patient *measure*))
              "The previous colonoscopy ended on Dec 31, 2016, one day before the lookback window. Add a 2026 procedure to close the gap."
              "This patient is eligible and has no qualifying screening. Add a 2026 procedure to close the gap."))))

(defun evidence-panel (study id)
  (let ((matches (study-evidence study id)))
    (markup
     (:details :id "case-evidence"
      (:summary "Inspect CQL matches and FHIR records")
      (if matches
          (loop for (name . records) in matches do
            (htm (:div :class "evidence-item"
              (:strong (esc name))
              (if records
                  (loop for (key . json) in records do
                    (htm (:details (:summary (esc key))
                          (:pre (esc (live-json (engine::compact-json json 0 (length json))))))))
                  (htm (:code "true"))))))
          (htm (:p "No matching rules or procedures.")))))))

(defun measure-patient-panel (session score id stored)
  (let* ((study (live-session-data session)) (state (gethash id (score-states score)))
         (full (>= (length (study-history study)) +live-writes+)))
    (markup
     (:section :class "card case-detail"
      (:div :class "card-head"
       (:h2 (str (icon "user-round")) (esc (case-label study id)))
       (:span :class "case-status" :data-state (string-downcase state) (esc (state-label state))))
      (:code :class "case-id" (esc (format nil "Patient/~A" id)))
      (:div :class "raw-values"
       (loop for label in *group-names* for rows in (score-raw score)
             for answer = (raw-label (gethash id rows))
             do (htm (:div (:span (esc label)) (:code :data-answer answer (esc answer))))))
      (:p :class "case-explanation" (esc (measure-explanation id state stored)))
      (str (evidence-panel study id))
      (:div :class "screening-control"
       (:div (:strong "Colonoscopy") (:p "Jun 15, 2026 · Procedure"))
       (if full
           (htm (:span "Reset to make more changes."))
           (htm (:form :method "post" :action "/cms130" :hx-post "/cms130" :hx-disabled-elt "#screening-action"
                 (str (measure-fields session (if stored "delete" "insert") id))
                 (:button :type "submit" :id "screening-action" :class (if stored "outline" "primary")
                   (str (icon (if stored "rotate-ccw" "plus")))
                   (if stored (htm "Remove colonoscopy") (htm "Add colonoscopy")))))))))))

(defun measure-log (study generation)
  (markup
   (:section :class "card" :id "measure-log" :aria-live "polite"
    (:div :class "card-head"
     (:h2 (str (icon "activity")) "Change feed")
     (:span :class "live-status" (:span :class "dot" "") "Live · G" (esc (total generation))))
    (loop for change in (study-history study)
          for before = (study-change-before change) for after = (study-change-after change)
          do (htm
              (:div :class "measure-row"
               (:code (esc (format nil "G~D" (study-change-generation change))))
               (:span (esc (case-label study (study-change-patient change))) " · "
                      (esc (study-change-operation change)) " colonoscopy")
               (:span (if (study-change-deltas change)
                          (loop for delta in (study-change-deltas change) do
                            (htm (:span (esc (format nil "~A ~A → ~A" (getf delta :view)
                                                    (raw-label (getf delta :before))
                                                    (raw-label (getf delta :after)))))))
                          (htm "No CQL value changed")))
               (:strong (esc (if (= before after) "Score unchanged"
                                 (format nil "~D → ~D screened" before after))))
               (:span :class "write-time" :title "Commit and live view update, excluding HTTP and rendering"
                 (str (icon "timer")) (esc (format nil "~,2F ms" (study-change-millis change)))))))
    (:div :class "measure-row seed-row" (:code "G0") (:span "Initial snapshot")
     (:span "200 FHIR resources") (:span "64 patients")))))

(defun measure-source-panels (study id stored)
  (let* ((source (measure-source *measure*))
         (start (search "define \"Colonoscopy Performed\":" source))
         (end (search "define \"Flexible Sigmoidoscopy Performed\":" source)))
    (markup
     (:div :class "measure-evidence"
      (:section :class "card"
       (:div :class "card-head" (:h2 (str (icon "braces")) "FHIR Procedure")
        (:span (esc (if stored "Stored JSON" "Proposed JSON"))))
       (:pre :id "procedure-json" (esc (live-json (or stored (proposed-procedure study id))))))
      (:section :class "card"
       (:div :class "card-head" (:h2 (str (icon "file-code-2")) "Screening rule") (:span "CQL · v1.0.000"))
       (:pre (esc (string-right-trim '(#\Newline #\Return) (subseq source start end))))
       (:details (:summary "View full CMS130 source") (:pre (esc source))))))))

(defun measure-workspace (session id)
  (let* ((study (live-session-data session)) (score (study-score study)))
    (multiple-value-bind (stored generation) (stored-procedure study id)
      (markup
       (:div :id "measure-workspace" :data-generation (total generation)
             :data-numerator (total (score-screened score)) :data-eligible (total (score-eligible score))
             :data-excluded (total (score-excluded score))
        (str (measure-heading session))
        (str (measure-metrics score))
        (:div :class "measure-grid"
         (str (measure-grid study score id))
         (str (measure-patient-panel session score id stored)))
        (str (measure-log study generation))
        (str (measure-source-panels study id stored))
        (:p :class "measure-foot" "Private database · Expires after 20 minutes idle · "
         (esc (total generation)) " of " (esc (total +live-writes+)) " writes used"))))))

(defun measure-dispatch (session method start)
  (let* ((study (live-session-data session)) (post (eq method :post)) (action (when post (param "action")))
         (patient (cond ((or start (equal action "reset")) (measure-patient *measure*))
                        (post (param "patient"))
                        (t (or (ht:get-parameter "patient") (measure-patient *measure*))))))
    (cond (start (set-live-cookie session))
          ((not post) nil)
          ((not (equal (param "csrf") (live-session-csrf session)))
           (return-from measure-dispatch (live-failure 403 "Reload to refresh your session.")))
          ((not (equal (param "revision") (study-revision study)))
           (return-from measure-dispatch (live-failure 409 "Another tab changed the database. Reload."))))
    (unless (member patient (study-patients study) :test #'equal)
      (return-from measure-dispatch (live-failure 400 "Unknown patient.")))
    (when (and post (not start))
      (cond ((equal action "reset") (reset-study session))
            ((not (member action '("insert" "delete") :test #'equal))
             (return-from measure-dispatch (live-failure 400 "Unknown action.")))
            ((or (>= (length (study-history study)) +live-writes+)
                 (not (eq (equal action "insert") (null (stored-procedure study patient)))))
             (return-from measure-dispatch (live-failure 409 "Reload or reset your database.")))
            (t (change-screening study patient (equal action "insert")))))
    (let ((body (measure-workspace session patient)))
      (if (ht:header-in* "HX-Request") body (measure-page body)))))

(defun measure-request (method)
  (let ((*live-application* :measure))
    (if *measure*
        (live-request method :initializer #'build-study :dispatch #'measure-dispatch :intro #'measure-intro)
        (live-failure 404 "CMS130 inputs are unavailable."))))
