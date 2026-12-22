(in-package #:playground)

(defmacro markup (&body body)
  `(with-html-output-to-string (out nil :indent nil) ,@body))

(defun icon (name)
  (markup (:svg :class "icon" :aria-hidden "true"
            (:use :href (format nil "/assets/icons.svg#~A" name) ""))))

(defun total (n) (format nil "~:D" n))
(defun query-link (ds key)
  (format nil "/?dataset=~A&amp;example=~A" (dataset-id ds) key))

(defun hidden-inputs (result)
  (markup
   (:input :type "hidden" :name "dataset" :value (dataset-id (answer-dataset result)))
   (:textarea :hidden t :name "source" (esc (answer-source result)))))

(defun sidebar (ds selection)
  (let ((counts (dataset-counts ds)))
    (markup
     (:aside :id "sidebar"
       (:div :class "section-title" "Query examples")
       (:nav :aria-label "Query examples"
        (loop for (key title pic file clinical) in (if (population-p ds) *population-examples* *examples*)
              for target = (if clinical (find-dataset "clinical") ds)
              do (htm
                  (:a :href (query-link target key) :data-example key :data-file file
                      :aria-current (when (equal key selection) "page")
                      :title (when clinical "Use the 12-patient clinical dataset")
                    (str (icon pic)) (esc title)
                    (:template (esc (program-source (cdr (assoc key *templates* :test #'equal)))))))))
       (when (and (not (population-p ds)) (find-if #'population-p *datasets*))
         (htm (:a :class "page-link" :href "/?dataset=million"
                (str (icon "layers-3")) "1M patient queries" (str (icon "chevron-right")))))
       (:a :class "page-link" :href "/live" :target "_blank" :rel "noopener" :title "Open in a new tab"
        (str (icon "database")) "Live Playground" (str (icon "arrow-up-right")))
       (when *measure*
         (htm (:a :class "page-link" :href "/cms130" :target "_blank" :rel "noopener"
               (str (icon "stethoscope")) "Live CMS130" (str (icon "arrow-up-right")))))
       (:a :class "page-link" :href "/?replay=3" :target "_blank" :rel "noopener" :title "Open in a new tab"
        (str (icon "activity")) "Change feed" (str (icon "arrow-up-right")))
       (:a :class "page-link" :href "/assets/benchmarks.html"
        (str (icon "chart-no-axes-column-increasing")) "Benchmarks" (str (icon "chevron-right")))
       (:div :class "dataset"
         (:div :class "section-title" "Dataset")
         (:div :class "metric" (str (icon "users")) "Patients"
               (:strong (esc (total (engine::totals-patients counts)))))
         (:div :class "metric" (str (icon "activity")) "Observations"
               (:strong (esc (total (engine::totals-observations counts)))))
         (:div :class "metric" (str (icon "clipboard-list")) "Conditions"
               (:strong (if (zerop (engine::totals-conditions counts))
                            (htm (:span :title "Conditions not imported" "—"))
                            (esc (total (engine::totals-conditions counts)))))))
       (:div :class "sidebar-foot"
        (:span :class "dot") "CQLbase online"
        (:a :class "engine" :href "/assets/licenses.txt" :target "_blank" :rel "noopener" "Licenses"))))))

(defun topbar (ds selection)
  (markup
   (:header
    (:button :id "toggle" :title "Toggle sidebar" :aria-label "Toggle sidebar"
             :aria-controls "sidebar" (str (icon "panel-left")))
    (:a :class "brand" :href "/" (:img :alt "" :src "/assets/mark.svg") "CQLbase")
    (:span :class "slash" "/")
    (:h1 "CQL Console")
    (:div :class "top-actions"
      (:span :class "synthetic" (str (icon "flask-conical")) "Synthetic data")
      (:form :id "dataset-picker" :action "/" :method "get"
        (:input :type "hidden" :name "example" :value selection)
        (:label :class "picker" (str (icon "database"))
          (:select :aria-label "Dataset" :name "dataset"
            (dolist (item *datasets*)
              (htm (:option :value (dataset-id item) :selected (eq item ds)
                    (esc (dataset-title item)) " · "
                    (esc (total (engine::totals-patients (dataset-counts item))))))))
          (str (icon "chevron-down"))))
      (:button :id "guide-button" :title "Query guide" :aria-label "Query guide"
               (str (icon "book-open")) (:span "Guide"))))))

(defun editor (ds example source)
  (markup
   (:form :id "editor" :hx-post "/query" :hx-target "#results" :hx-swap "outerHTML"
          :hx-indicator "#editor" :hx-disabled-elt "#run" :method "post" :action "/query"
     (:input :type "hidden" :name "dataset" :value (dataset-id ds))
     (:div :class "bar"
      (:div :class "filename" (str (icon "file-code-2")) (esc (fourth example)) ".cql")
      (:div :class "actions"
       (:button :type "button" :id "copy" :title "Copy CQL" :aria-label "Copy CQL"
                (str (icon "copy")))
       (:button :type "reset" :title "Reset example" :aria-label "Reset example"
                (str (icon "rotate-ccw")))
       (:button :type "submit" :id "run" :class "primary" :title "Run query (Ctrl or Cmd + Enter)"
          (str (icon "play")) (:span "Run query") (:kbd "⌘ ↵"))))
     (:div :class "code"
       (:pre :class "gutter" :aria-hidden "true" :id "lines" "")
       (:pre :id "highlight" :aria-hidden "true" "")
       (:textarea :id "source" :name "source" :spellcheck "false"
                  :autocapitalize "off" :autocomplete "off" :wrap "off"
                  :aria-label "CQL source" :maxlength "4096"
                  (esc source)))
     (:div :class "editor-status"
         (:span "FHIR R4") (:span "Patient context")
         (:span :id "pending" :role "status" "")
         (:span :id "position" "Ln 1, Col 1")))))

(defun guide ()
  (markup
   (:dialog :id "guide"
    (:form :method "dialog" (:h2 "Query guide")
           (:button :aria-label "Close" (str (icon "x"))))
    (:section
     (:p "This is a read-only sandbox. Use synthetic data only. The console keeps a small in-memory translation cache shared by visitors.")
     (when (find-if #'population-p *datasets*)
       (htm (:h3 "Population · 1,000,000")
            (:p "Select Weight distribution to group patients by event count. Edit 90.0 to 91.0, or append >= 2 to count patients with repeated matches. Population queries use one Observation code. The other datasets support individual rows and CSV export.")))
     (:h3 "Try a query")
     (:p "Choosing an example loads its CQL and clears the previous results. Click Run query to execute it.")
     (:p "Change the code in Calcium test from " (:code "17861-6") " to "
         (:code "14804-9") " and run it on Synthea. The number of matches changes from 129 to 11.")
     (:p "Keep the first three lines and name the expression " (:code "Result") ". Use up to four definitions. Press Ctrl or ⌘ + Enter to run.")
     (:h3 "Supported expressions")
     (:p "Use " (:code "exists") " with an Observation or Condition code, "
         (:code "not") ", " (:code "and") ", " (:code "or") ", " (:code "is null") " and "  (:code "Count([Observation])")
         ". Count also accepts an Observation code and the clinical date and quantity filters. "
         "Use " (:code "Count([Observation]) >= 2") " to select patients with repeated observations.")
     (:h3 "Choose a dataset")
     (:p "Synthea contains 1,000 synthetic patients. Five patients covers repeated and missing observations. Clinical cases includes diagnoses and 2026 measurements for 12 patients. A dash means the field is unavailable.")
     (:h3 "Read the results")
     (:p "Boolean queries start with matches. Select All patients to see false and null values. Counts include zero. Click a patient for the individual result. CSV includes every filtered row. Plan shows the access paths and remaining filters for the table. ELM shows the translated library. The timer measures the SBCL query, excluding translation and rendering.")))))

(defun result-value (value)
  (markup
   (:span :class (case value ((t) "value true") ((nil) "value false") (:null "value unknown") (otherwise "number"))
     (when (eq value t) (htm (str (icon "check"))))
     (esc (display-value value)))))

(defun field-text (person key)
  (let ((v (gethash key person))) (if (equal v "") "—" v)))

(defun short-id (id)
  (if (> (length id) 18)
      (format nil "~A…~A" (subseq id 0 8) (subseq id (- (length id) 4))) id))

(defun person-view (ds plan id)
  (let ((person (gethash id (dataset-people ds))))
    (unless person (fail "Unknown patient."))
    (let ((value (engine:execute-query (dataset-database ds) plan :patient id)))
      (markup
        (:form :method "dialog" (:h2 (esc (gethash "name" person)))
               (:button :aria-label "Close" (str (icon "x"))))
        (:section (:code "Patient/" (esc id))
          (:dl
           (:dt "Gender") (:dd (esc (field-text person "gender")))
           (:dt "Birth date") (:dd (esc (field-text person "birthDate")))
           (:dt "Observations") (:dd (esc (total (gethash "observations" person))))
           (:dt "Conditions") (:dd (esc (if (plusp (engine::totals-conditions (dataset-counts ds)))
                                          (total (gethash "conditions" person)) "—")))
           (:dt "Result") (:dd (str (result-value value)))))))))

(defparameter +page-size+ 12)

(defun render-rows (result rows page)
  (let* ((n (length rows))
         (last (max 1 (ceiling n +page-size+)))
         (page (min last (max page 1)))
         (start (* (1- page) +page-size+))
         (end (min n (+ start +page-size+)))
         (people (dataset-people (answer-dataset result))))
    (markup
     (:div :id "rows"
      (:div :class "scroll"
        (if (zerop n)
            (htm (:div :class "empty" (str (icon "search")) (:h3 "No matching patients")
                       (:p "Try another code or change your filters.")))
            (htm
             (:table
              (:thead (:tr (:th "Patient") (:th "Patient ID") (:th "Gender")
                           (:th "Birth date") (:th :class "num" "Observations") (:th "Result")))
              (:tbody
               (loop for (id . value) in (subseq rows start end)
                     for person = (gethash id people)
                     do (htm
                         (:tr
                           (:td (:button :type "button" :class "patient" :name "patient" :value id
                                         :hx-post "/patient" :hx-target "#person-content"
                                         :hx-include "#filters"
                                  (esc (gethash "name" person))))
                           (:td :class "mono" :title id (esc (short-id id)))
                           (:td :class "gender" (esc (field-text person "gender")))
                           (:td (esc (field-text person "birthDate")))
                           (:td :class "num" (esc (total (gethash "observations" person))))
                           (:td (str (result-value value)))))))))))
      (:footer
       (:span (fmt "~D–~D of ~:D" (if (zerop n) 0 (1+ start)) end n))
       (:div :class "pagination"
        (:span (fmt "Page ~D of ~D" page last))
        (loop for (label pic at) in (list (list "First page" "chevrons-left" 1)
                                         (list "Previous page" "chevron-left" (1- page))
                                         (list "Next page" "chevron-right" (1+ page))
                                         (list "Last page" "chevrons-right" last))
              do (htm (:button :type "button" :disabled (or (= page at) (< at 1) (> at last))
                               :aria-label label :title label :hx-post "/rows" :hx-include "#filters"
                               :hx-target "#rows" :hx-swap "outerHTML" :name "page" :value at
                               (str (icon pic)))))))))))

(defun render-plan (result)
  (let ((plan (answer-plan result)))
    (markup
     (:section :id "plan"
      (cond
        ((answer-bins result)
         (htm (:h3 "Population distribution")
              (:p "Count observations per patient, then group patients by that count. Zero is included.")))
        ((answer-matches result)
         (htm (:h3 "Population count")
              (:p "Count each matching patient once, regardless of the number of qualifying events.")))
        (t (htm (:h3 "All patient values")
                (:p "The table evaluates all " (esc (total (gethash "patients" plan)))
                    " patients before applying display filters. Each read number refers to an entry in the reads array, starting at zero."))))
      (:pre (esc (with-output-to-string (out)
                   (yason:encode plan (yason:make-json-output-stream out :indent 2)))))))))

(defun render-population (result)
  (let* ((plan (answer-plan result))
         (n (gethash "patients" plan))
         (matches (answer-matches result))
         (bins (answer-bins result))
         (read (aref (gethash "reads" plan) 0)))
    (markup
     (:div :class "result-body population"
       (:form :id "filters" :hidden t (str (hidden-inputs result)))
       (:div :class "summary"
         (:h3 (esc (if bins "Patients with at least one match" "Matching patients")))
         (:div :class "figure" (:strong (esc (total matches))) " of " (esc (total n))
           (:b (fmt "~,2F%" (/ (* 100.0d0 matches) n))))
         (:progress :max n :value matches :aria-label "Share of matching patients" "")
         (when bins
           (htm (:p (:strong (esc (total (answer-events result)))) " matching observations")))
         (:p (when (gethash "code" read)
               (htm (esc (if (equal "http://loinc.org" (gethash "system" read))
                             "LOINC" (gethash "system" read)))
                    " " (esc (gethash "code" read)) " · "
                    (esc (total (gethash "postings" read))) " index entries before filtering"))
             (when (gethash "minimumEvents" plan)
               (htm " · ≥ " (esc (total (gethash "minimumEvents" plan))) " qualifying events per patient")))
         (unless bins (htm (:p "Live count on a synthetic snapshot. Each matching patient counts once."))))
       (when bins
         (htm (:section :class "bins"
                (:h3 "Matching observations per patient")
                (loop with high = (reduce #'max bins)
                      for count across bins for i from 0
                      for label = (if (= i 5) "5+" (princ-to-string i))
                      do (htm (:div (:span (esc label))
                               (:progress :value count :max high
                                          :aria-label (format nil "~A observations" label) "")
                               (:span (esc (total count)))))))))))))

(defun render-results (result)
  (let* ((show-all (answer-show-all-p result))
         (rows (visible-rows result nil "")))
    (markup
     (:section :id "results"
      (:input :class "tab-control" :aria-label "Results" :type "radio" :name "view" :id "table-view" :checked t)
      (:input :class "tab-control" :aria-label "Plan" :type "radio" :name "view" :id "plan-view")
      (:input :class "tab-control" :aria-label "ELM" :type "radio" :name "view" :id "elm-view")
      (:div :class "results-head"
       (:label :for "table-view" (str (icon "table-2")) "Results"
         (:span :class "badge" (esc (total (or (answer-matches result) (length rows))))))
       (:label :for "plan-view" (str (icon "layers-3")) "Plan")
       (:label :for "elm-view" (str (icon "braces")) "ELM")
       (:span :class "duration" :title "SBCL query time, excluding CQL translation and HTML rendering"
         (str (icon "timer"))
         (esc (if (< (answer-millis result) 0.1) "< 0.1 ms"
                  (format nil "~,1F ms" (answer-millis result))))))
      (str (render-plan result))
      (:pre :id "elm" (esc (answer-elm result)))
      (if (answer-matches result)
          (str (render-population result))
          (htm (:div :class "result-body"
        (:form :id "filters" :method "post" :action "/export"
          (str (hidden-inputs result))
          (:label :class "search" (str (icon "search"))
           (:input :type "search" :aria-label "Search patients" :name "search"
                   :placeholder "Search by name or ID" :autocomplete "off" :maxlength "100"
                   :hx-post "/rows" :hx-trigger "input changed delay:250ms, search"
                   :hx-include "#filters" :hx-target "#rows" :hx-swap "outerHTML"))
          (unless show-all
            (htm (:label :class "picker"
              (:select :name "scope" :aria-label "Patient filter" :hx-post "/rows"
                       :hx-target "#rows" :hx-swap "outerHTML" :hx-include "#filters"
               (:option :value "matches" "Matches only") (:option :value "all" "All patients"))
              (str (icon "chevron-down")))))
          (:button :class "export" :type "submit" :aria-label "Export CSV" :title "Export filtered rows as CSV"
             (str (icon "download")) (:span "Export CSV")))
        (str (render-rows result rows 1)))))))))

(defun render-error (reason)
  (markup (:section :id "results" :role "alert"
           (:div :class "error" (str (icon "circle-alert"))
             (:div (:h3 "Query failed") (:p (esc reason)))))))

(defun page-head (title &key live measure)
  (markup
    (:head
     (:meta :charset "utf-8")
     (:meta :name "viewport" :content "width=device-width, initial-scale=1")
     (:meta :name "htmx-config" :content "{\"allowEval\":false,\"allowScriptTags\":false,\"includeIndicatorStyles\":false,\"historyCacheSize\":0}")
     (:title (esc title) " · CQLbase")
     (:link :rel "icon" :href "/assets/mark.svg")
     (:link :rel "stylesheet" :href "/assets/tokens.css")
     (:link :rel "stylesheet" :href "/assets/console.css")
     (when live (htm (:link :rel "stylesheet" :href "/assets/live.css")))
     (when measure (htm (:link :rel "stylesheet" :href "/assets/measure.css")))
     (:script :src "/assets/htmx.min.js" :defer t "")
     (when live (htm (:script :src "/assets/live.js" :defer t "")))
     (:script :src "/assets/console.js" :defer t ""))))

(defun render-page (ds example)
  (let* ((key (first example))
         (source (program-source (cdr (assoc key *templates* :test #'equal)))))
    (markup
     "<!DOCTYPE html>"
     (:html :lang "en"
      (str (page-head "CQL Console"))
      (:body
       (str (topbar ds key))
       (:div :class "workspace"
         (str (sidebar ds key))
         (:main (str (editor ds example source))
                (:section :id "results" :class "ready"
                  (:div (str (icon "square-terminal"))
                        (:h3 "Ready to run")
                        (:p "Run the query to see results, the plan and ELM.")))))
       (str (guide))
       (:dialog :id "person" (:div :id "person-content" ""))
       (:div :role "status" :id "toast" :hidden t ""))))))
