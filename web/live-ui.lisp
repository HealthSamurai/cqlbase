(in-package #:playground)

(defun live-page (fragment)
  (markup
   "<!DOCTYPE html>"
   (:html :lang "en"
    (str (page-head "Live Change" :live t))
    (:body :class "live"
     (:aside :id "sidebar" (str (navigation "live")))
     (:main :hx-target "#live-workspace" :hx-sync "this:drop" :hx-swap "outerHTML settle:0ms" :hx-history "false"
      (str fragment))
     (:div :id "toast" :role "status" :hidden t "")))))

(defun live-intro ()
  ;; Crawlers and link previews do not allocate a store on GET.
  (live-page
   (markup
    (:section :class "card loading" :id "start-live"
     :hx-post "/live" :hx-vals "{\"action\":\"start\"}" :hx-trigger "load" :hx-target "this"
     (:h1 "Live Change")
     (:p "Opening a private database for your browser…")
     (:noscript "Enable JavaScript to start the interactive editor.")))))

(defun live-fields (session action &optional key)
  (markup
   (:input :type "hidden" :name "action" :value action)
   (:input :type "hidden" :name "csrf" :value (live-session-csrf session))
   (:input :type "hidden" :name "revision" :value (sandbox-revision (live-session-data session)))
   (when key (htm (:input :type "hidden" :name "key" :value key)))))

(defun live-heading (session)
  (markup
   (:div :class "feed-heading"
    (:div (:h1 "Live Change")
     (:p "Set a CQL rule, then edit synthetic FHIR data to see who enters or leaves the cohort."))
    (:form :method "post" :action "/live" :hx-post "/live"
     :hx-confirm "Reset the query, resources and history to the initial example?"
     (str (live-fields session "reset"))
     (:button :class "outline" :type "submit" (str (icon "rotate-ccw")) "Reset")))))

(defun live-template (type records)
  (let* ((id (loop for i from 1 for name = (format nil "new-~D" i)
                   unless (record-text (format nil "~A/~A" type name) records) return name))
         (ref (or (and (record-text "Patient/B" records) "Patient/B")
                  (find-if (lambda (k) (uiop:string-prefix-p "Patient/" k)) (mapcar #'car records)))))
    (cond ((equal type "Patient") (demo-patient id))
          ((equal type "Condition") (demo-condition id ref))
          (t (demo-observation id (subseq ref 8))))))

(defun resource-picker (records key template)
  (markup
   (:div :class "live-tools"
    (:label :class "picker"
     (str (icon (if template "plus" "braces")))
     (:select :aria-label (if template "Resource template" "FHIR resource")
        :name (if template "new" "key") :hx-get "/live" :hx-trigger "change"
        (dolist (name (if template '("Observation" "Patient" "Condition") (mapcar #'car records)))
          (htm (:option :value name :selected (equal name (or template key)) (esc name)))))
     (str (icon "chevron-down")))
    (if template
        (htm (:button :type "button" :class "text-button" :hx-get "/live" (str (icon "x")) "Cancel"))
        (htm (:button :type "button" :class "text-button" :hx-get "/live?new=Observation"
               (str (icon "plus")) "New resource"))))))

(defun live-editor (session key template draft message)
  (let* ((box (live-session-data session))
         (records (sandbox-records box))
         (text (live-json (if template (live-template template records) (record-text key records))))
         (intro (and (zerop (session-writes box)) (not template) (equal key "Observation/test"))))
    (markup
     (:section :class "card edit-card" :aria-label "FHIR editor"
      (str (resource-picker records key template))
      (:form :id "live-form" :method "post" :action "/live" :hx-post "/live" :hx-disabled-elt "#save-resource"
       (str (live-fields session (if template "create" "update") (unless template key)))
       (when template (htm (:input :type "hidden" :name "new" :value template)))
       (when (and draft (not (equal text draft))) (htm (:template :id "json-draft" (esc draft))))
       (:div :class "code"
        (:pre :class "gutter" :id "json-lines" :aria-hidden "true" "")
        (:pre :id "json-paint" :aria-hidden "true" "")
        (:textarea :id "resource-json" :aria-label "FHIR JSON" :name "json" :wrap "off"
                   :spellcheck "false" :autocomplete "off" :autocapitalize "off"
                   :aria-invalid (when message "true") (esc text)))
       (cond (message (htm (:div :class "editor-tip invalid" :id "live-error" :role "alert"
                             (str (icon "circle-alert")) (:span (esc message)))))
             (intro (htm (:div :class "editor-tip"
                           (str (icon "info"))
                           (:span "Try moving the test from " (:code "Patient/C") " to "
                            (:button :type "button" :id "move-test" :title "Edit the reference in JSON" "Patient/B")
                            ", then save."))))
             (template (htm (:div :class "editor-tip" (str (icon "info"))
                              "Choose a template above and give the resource a unique id.")))
             (t (htm (:div :class "editor-tip" (str (icon "info"))
                      "Keep resourceType and id unchanged when editing.")))))
      (:div :class "live-actions"
       (if template
           (htm (:span :class "format-label" "FHIR R4 · JSON"))
           (htm (:form :method "post" :action "/live" :hx-post "/live"
                  :hx-confirm (format nil "Delete ~A from your database?" key)
                  (str (live-fields session "delete" key))
                  (:button :type "submit" :class "remove" :aria-label "Delete resource"
                   (str (icon "trash-2")) "Delete"))))
       (:span :id "dirty" :aria-live "polite" "")
       (:button :id "save-resource" :type "submit" :form "live-form" :class "primary"
        (str (icon (if template "plus" "save")))
        (if template (htm "Create resource") (htm "Save changes"))))))))

(defun live-chart (history)
  ;; Each dot is an observed generation. The dotted guide is the current count.
  (let* ((series (reverse history)) (n (length series))
         (cap (loop for step in history maximize (hash-table-count (generation-rows step)))))
    (flet ((x (i) (format nil "~D%" (+ 3 (round (* 94 i) (max 1 (1- n))))))
           (y (step) (- 78 (round (* 66 (generation-count step)) cap))))
      (markup
       (:div :class "live-chart"
        (:svg :width "100%" :height "88" :role "img"
          :aria-label (format nil "Cohort size by generation, starting at zero. ~{~D~^, ~}"
                              (mapcar #'generation-count series))
          (dolist (h '(12 45 78))
            (htm (:line :x1 "3%" :x2 "97%" :y1 h :y2 h :class "guide-line")))
          (when (= n 1)
            (htm (:line :x1 "3%" :x2 "97%" :y1 (y (first series)) :y2 (y (first series))
                        :class "baseline")))
          (loop for (step next) on series for i from 0 when next do
            (htm (:rect :x (x i) :y (y step) :width (format nil "~,3F%" (/ 94 (1- n)))
                        :height (- 78 (y step)) :class "size-area")
                 (:line :x1 (x i) :x2 (x (1+ i)) :y1 (y step) :y2 (y step) :class "size-line")
                 (:line :x1 (x (1+ i)) :x2 (x (1+ i)) :y1 (y step) :y2 (y next) :class "size-line")))
          (loop for step in series for i from 0 do
            (when (= i (1- n)) (htm (:circle :cx (x i) :cy (y step) :r "9" :class "pulse")))
            (htm (:circle :cx (x i) :cy (y step) :r (if (> n 15) 3 4)
                   :class (if (= i (1- n)) "size-point selected" "size-point")
                   (:title (esc (format nil "Generation ~D · ~D in cohort" i (generation-count step))))))))
       (:div (:span "G0") (if (> n 1) (htm (:span "G" (esc (total (1- n)))))
                               (htm (:span :class "baseline-label" "Initial snapshot")))))))))

(defun change-summary (step previous)
  (let ((entered (count-if #'entered-p (generation-changes step)))
        (left (count-if #'left-p (generation-changes step)))
        (count (generation-count step)))
    (cond ((= 0 entered left) "Cohort membership is unchanged.")
          (t (format nil "~:[~*~;~D entered~]~:[~;, ~]~:[~*~;~D left~]. ~A"
                     (plusp entered) entered (and (plusp entered) (plusp left)) (plusp left) left
                     (if (= count (generation-count previous))
                         (format nil "The total stays at ~D." count)
                         (format nil "The total changes from ~D to ~D."
                                 (generation-count previous) count)))))))

(defun roster-value (value)
  (if (eq value :absent)
      (markup (:span :class "value absent" "absent"))
      (result-value value)))

(defun change-label (change)
  (cond ((entered-p change) "entered")
        ((left-p change) "left")
        ((eq (getf change :after) :absent) "deleted")
        ((eq (getf change :before) :absent) "added")
        (t "changed")))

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
              (let ((label (change-label change)))
                (htm (:span :class (format nil "change ~A" label) (esc (string-capitalize label))))))
            (:span :class "values"
             (when change
               (htm (str (roster-value (getf change :before))) (str (icon "chevron-right"))))
             (str (roster-value (gethash id (generation-rows step) :absent))))))))))))

(defun version-view (title class json other)
  (let ((compare (when other (live-json-lines other))))
    (markup
     (:div :class class (:h3 (esc title))
      (:pre :tabindex 0 :aria-label (format nil "FHIR JSON, ~A" title)
       (dolist (line (live-json-lines json))
         (htm (:span :class (when (and other (not (member line compare :test #'equal))) "differs")
               (cl-ppcre:register-groups-bind (indent key value) ("^( *)(\"[^\"]*\": )?(.*)$" line)
                 (htm (str indent)
                      (when key (htm (:b :class "type" (esc key))))
                      (if (uiop:string-prefix-p "\"" value)
                          (htm (:i :class "string" (esc value)))
                          (htm (esc value)))))
               (fmt "~%")))))))))

(defun watch-dialog (session key template expression message)
  (let ((box (live-session-data session)))
    (markup
     (:dialog :id "watch-dialog" :aria-labelledby "watch-title"
      (:form :method "dialog"
       (:h2 :id "watch-title" "Edit live query")
       (:button :aria-label "Close" (str (icon "x"))))
      (:form :id "watch-form" :method "post" :action "/live" :hx-post "/live"
             :hx-include "#resource-json" :hx-disabled-elt "#apply-query"
       (str (live-fields session "watch" key))
       (when template (htm (:input :type "hidden" :name "new" :value template)))
       (:label :class "picker"
        (:select :id "watch-examples" :aria-label "Query examples"
         (:option :value "" "Examples")
         (loop for (name text) in *live-examples*
               do (htm (:option :value (escape-string text) (esc name)))))
        (str (icon "chevron-down")))
       (:label :for "expression" "CQL expression")
       (:textarea :id "expression" :name "expression" :rows "5" :maxlength "4096"
                  :spellcheck "false" :autocapitalize "off" :autocomplete "off"
                  :aria-invalid (when message "true")
                  (esc (or expression (sandbox-expression box))))
       (when message (htm (:p :id "watch-error" :role "alert" (esc message))))
       (:p "Return true or false for each patient. LOINC and ICD are available.")
       (:p "A new query keeps saved resources and starts a fresh chart and change log.")
       (:button :id "apply-query" :class "primary" :type "submit" "Apply query"))))))

(defun live-cohort (box)
  (let* ((history (sandbox-history box)) (step (first history))
         (count (generation-count step)) (population (hash-table-count (generation-rows step))))
    (markup
     (:section :class "card cohort-card" :aria-label "Live cohort"
      (:div :class "card-head"
       (:h2 "CQL query")
       (:span :class "live-status" "Live")
       (:button :id "edit-query" :class "outline" :type "button" :aria-haspopup "dialog"
                (str (icon "pencil-line")) "Edit query"))
      (:pre :class "live-expression" :aria-label "Active CQL expression" (esc (sandbox-expression box)))
      (:div :class "cohort-metrics"
       (:div (:span "In cohort")
        (:div :class "big-count" (:strong (esc (total count))) " / " (esc (total population)))
        (:span (esc (if (= count 1) "patient" "patients"))))
       (str (live-chart history)))
      (:div :id "live-roster" :aria-live "polite"
       (:div :class "roster-head" (:h3 "Patients") (:span "Generation " (esc (total (live-number box)))))
       (str (roster step))
       (when (second history)
         (htm (:p :class "cohort-delta" (str (icon "git-commit-horizontal"))
                (esc (change-summary step (second history)))))))))))

(defun live-commit (step i)
  (destructuring-bind (key old new) (generation-resource step)
    (markup
     (:details :class "resource live-change"
      (:summary
       (:span :class "commit-id" "G" (esc (total i)))
       (:span :class "operation" (esc (generation-label step)) " " (:code (esc key)))
       (:span :class "pills"
        (if (generation-changes step)
            (dolist (change (generation-changes step))
              (let ((label (change-label change)))
                (htm (:span :class (format nil "change ~A" label)
                      (esc (getf change :patient)) " " (esc label)))))
            (htm "No membership change")))
       (:span :class "feed-count" (esc (total (generation-count step))) " in cohort")
       (str (icon "chevron-down")))
      (:div :class "versions"
       (when old (htm (str (version-view "Before" "before" old new))))
       (when new (htm (str (version-view "After" "after" new old)))))))))

(defun live-log (box)
  (let ((seed (car (last (sandbox-history box)))))
    (markup
     (:section :class "card live-log"
      (:div :class "card-head"
       (:h2 (str (icon "activity")) "Changes")
       (:span (esc (format nil "~D of ~D commits this session" (session-writes box) +live-writes+))))
      (loop for step in (sandbox-history box) for i downfrom (live-number box)
            while (plusp i) do (str (live-commit step i)))
      (:div :class "seed"
       (:span :class "commit-id" "G0") (:span (esc (generation-label seed)))
       (:span (esc (generation-description seed)))
       (:span :class "feed-count" (esc (total (generation-count seed))) " in cohort"))))))

(defun live-workspace (session &key key template draft message expression query-error)
  (let* ((box (live-session-data session))
         (records (sandbox-records box))
         (key (cond ((record-text key records) key)
                    ((record-text "Observation/test" records) "Observation/test")
                    (t (caar records))))
         (template (find template '("Observation" "Patient" "Condition") :test #'equal)))
    (markup
     (:div :id "live-workspace" :data-generation (total (live-number box))
           :data-count (total (generation-count (first (sandbox-history box))))
      (str (live-heading session))
      (:div :class "live-grid"
       (str (live-cohort box))
       (str (live-editor session key template draft message)))
      (str (live-log box))
      (str (watch-dialog session key template expression query-error))))))
