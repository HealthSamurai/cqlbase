(in-package #:cqlbase-console)

(defmacro markup (&body body)
  `(with-html-output-to-string (out nil :indent nil) ,@body))

(defun total (n) (format nil "~:D" n))

(defun hidden-inputs (result)
  (markup
   (:input :type "hidden" :name "definition" :value (escape-string (answer-definition result)))
   (:textarea :hidden t :name "source" (esc (answer-source result)))))

(defparameter *asset-version* (uiop:read-file-string "web/public/version.txt"))

(defun asset (name)
  (format nil "/assets/~A?v=~A" name *asset-version*))

(defun icon (name)
  (markup (:svg :class "icon" :aria-hidden "true"
            (:use :href (format nil "~A#~A" (asset "icons.svg") name) ""))))

(defun sidebar (page)
  (let ((counts (engine::database-counts *db*)))
    (markup
     (:aside :id "sidebar"
       (:div :class "brand" (:img :src "/assets/mark.svg" :alt "" :width 27 :height 27)
         (:span "CQLbase"))
       (:nav :aria-label "Main"
        (:a :href "/" :aria-current (when (eq page :query) "page")
            (str (icon "square-terminal")) "Query")
        (:a :href "/live" :aria-current (when (eq page :live) "page")
            (str (icon "activity")) "Live Queries"))
       (:div :class "dataset"
         (:div :class "section-title" "Database")
         (:div :class "metric" (str (icon "users")) "Patients"
               (:strong (esc (total (engine::totals-patients counts)))))
         (:div :class "metric" (str (icon "activity")) "Observations"
               (:strong (esc (total (engine::totals-observations counts)))))
         (:div :class "metric" (str (icon "clipboard-list")) "Conditions"
               (:strong (esc (total (engine::totals-conditions counts))))))))))

(defun topbar (title)
  (markup
   (:header
    (:h1 (esc title))
    (:div :class "top-actions"
      (:span :class "database-name" (str (icon "database"))
        (:strong (esc (file-namestring (engine::native-path (string-right-trim "/" *path*)))))
        (:span (if *store-p* (str "Durable store") (str "Read-only snapshot"))))
      (:button :id "guide-button" :title "Query guide" :aria-label "Query guide"
               (str (icon "book-open")) (:span "Guide"))))))

(defun example-picker (selection)
  (markup
   (:details :id "examples"
     (:summary "Examples" (str (icon "chevron-down")))
     (:div
       (loop for (key title pic source) in *examples*
             do (htm
                 (:a :href (format nil "/?example=~A" key) :data-example key
                     :aria-current (when (equal key selection) "true")
                   (str (icon pic)) (esc title)
                   (:template (esc source)))))))))

(defun editor (example)
  (markup
   (:form :id "editor" :hx-post "/query" :hx-target "#results" :hx-swap "outerHTML settle:0ms"
          :hx-indicator "#editor" :hx-disabled-elt "#run" :method "post" :action "/query"
     (:div :class "bar"
      (str (example-picker (first example)))
      (:label :class "definition" "Definition"
        (:input :name "definition" :id "definition" :required t :value "Result"))
      (:div :class "actions"
       (:button :type "button" :id "copy" :title "Copy CQL" :aria-label "Copy CQL"
                (str (icon "copy")))
       (when *store-p*
         (htm (:button :type "button" :id "save" :title "Save live query" :aria-label "Save live query"
               (str (icon "activity")) (:span "Save live query"))))
       (:label :class "picker"
        (:select :aria-label "Output" :name "mode"
         (:option :value "patients" "Patients")
         (:option :value "summary" :selected (> (engine::totals-patients (engine::database-counts *db*)) 100000)
                  "Summary"))
        (str (icon "chevron-down")))
       (:button :type "submit" :id "run" :class "primary" :title "Run query (Ctrl or Cmd + Enter)"
          (str (icon "play")) (:span "Run query") (:kbd "⌘ ↵"))))
     (:div :class "code"
       (:pre :class "gutter" :aria-hidden "true" :id "lines" "")
       (:pre :id "highlight" :aria-hidden "true" "")
       (:textarea :id "source" :name "source" :spellcheck "false"
                  :autocapitalize "off" :autocomplete "off" :wrap "off"
                  :aria-label "CQL source" :maxlength "65536" (esc (fourth example))))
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
     (:p "Choose an example or paste a CQL library. Enter its definition name and press Ctrl or ⌘ + Enter.")
     (:h3 "Output")
     (:p "Patients shows a value per patient. Boolean queries start with matches only. Summary counts matching patients or groups them by Observation count.")
     (:p "Plan shows the access paths. ELM shows the translated library. The timer excludes translation and rendering.")
     (:h3 "Live Queries")
     (:p "Save a scalar query on a durable store to track changes as new batches arrive. Query names are permanent within a store.")
     (:p "This local console has no login. Use synthetic data only.")
     (:p (:a :href "/assets/licenses.txt" "Licenses"))))))

(defun result-value (value)
  (markup
   (:span :class (case value ((t) "value true") ((nil) "value false") (:null "value unknown") (otherwise "number"))
     (when (eq value t) (htm (str (icon "check"))))
     (esc (display-value value)))))

(defun person-view (id)
  (let* ((plan (engine:prepare-cql (source) (definition)))
         (value (engine:execute-query *db* plan :patient id))
         (record (when (engine::database-originals *db*)
                   (engine:get-resource *db* (concatenate 'string "Patient/" id)))))
    (markup
      (:form :method "dialog" (:h2 "Patient/" (esc id))
             (:button :aria-label "Close" (str (icon "x"))))
      (:section
        (:p "Result " (str (result-value value)))
        (when record (htm (:pre (esc record))))))))

(defparameter +page-size+ 12)

(defun render-rows (rows page)
  (let* ((n (length rows))
         (last (max 1 (ceiling n +page-size+)))
         (page (min last (max page 1)))
         (start (* (1- page) +page-size+))
         (end (min n (+ start +page-size+))))
    (markup
     (:div :id "rows"
      (:div :class "scroll"
        (if (zerop n)
            (htm (:div :class "empty" (str (icon "search")) (:h3 "No matching patients")
                       (:p "Try another code or change your filters.")))
            (htm
             (:table
              (:thead (:tr (:th "Patient ID") (:th "Observations") (:th "Result")))
              (:tbody
               (loop for (id . value) in (subseq rows start end)
                     do (htm
                         (:tr
                           (:td (:button :type "button" :class "patient" :name "patient" :value id
                                         :hx-post "/patient" :hx-target "#person-content"
                                         :hx-include "#filters" (esc id)))
                           (:td (esc (total (engine::patient-total *db* id))))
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
                               :hx-target "#rows" :hx-swap "outerHTML settle:0ms" :name "page" :value at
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
         (reads (gethash "reads" plan))
         (read (when (= 1 (length reads)) (aref reads 0))))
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
         (:p (when (and read (gethash "code" read))
               (htm (esc (if (equal "http://loinc.org" (gethash "system" read))
                             "LOINC" (gethash "system" read)))
                    " " (esc (gethash "code" read)) " · "
                    (esc (total (gethash "postings" read))) " index entries before filtering"))
             (when (gethash "minimumEvents" plan)
               (htm " · ≥ " (esc (total (gethash "minimumEvents" plan))) " qualifying events per patient")))
         (unless bins (htm (:p "Each matching patient counts once."))))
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
        (:form :id "filters" :method "post" :action "/rows"
          (str (hidden-inputs result))
          (:label :class "search" (str (icon "search"))
           (:input :type "search" :aria-label "Search patients" :name "search"
                   :placeholder "Search by patient ID" :autocomplete "off" :maxlength "100"
                   :hx-post "/rows" :hx-trigger "input changed delay:250ms, search"
                   :hx-include "#filters" :hx-target "#rows" :hx-swap "outerHTML settle:0ms"))
          (unless show-all
            (htm (:label :class "picker"
              (:select :name "scope" :aria-label "Patient filter" :hx-post "/rows"
                       :hx-target "#rows" :hx-swap "outerHTML settle:0ms" :hx-include "#filters"
               (:option :value "matches" "Matches only") (:option :value "all" "All patients"))
              (str (icon "chevron-down"))))))
        (str (render-rows rows 1)))))))))

(defun render-error (reason)
  (markup (:section :id "results" :role "alert"
           (:div :class "error" (str (icon "circle-alert"))
             (:div (:h3 "Query failed") (:p (esc reason)))))))

(defun page-head (title &key live)
  (markup
    (:head
     (:meta :charset "utf-8")
     (:meta :name "viewport" :content "width=device-width, initial-scale=1")
     (:meta :name "htmx-config" :content "{\"allowEval\":false,\"allowScriptTags\":false,\"includeIndicatorStyles\":false,\"historyCacheSize\":0}")
     (:title (esc title) " · CQLbase")
     (:link :rel "icon" :href "/assets/mark.svg")
     (:link :rel "stylesheet" :href (asset "tokens.css"))
     (:link :rel "stylesheet" :href (asset "console.css"))
     (:link :rel "stylesheet" :href (asset "navigation.css"))
     (when live (htm (:link :rel "stylesheet" :href (asset "live.css"))))
     (:script :src "/assets/htmx.min.js" :defer t "")
     (when live (htm (:script :src (asset "live.js") :defer t "")))
     (:script :src (asset "console.js") :defer t ""))))

(defun save-dialog ()
  (markup
   (:dialog :id "save-dialog"
    (:form :method "dialog" (:h2 "Save live query")
      (:button :aria-label "Close" (str (icon "x"))))
    (:section
     (:p "Track the selected definition for each patient. The name and query are saved permanently in this store.")
     (:form :hx-post "/views" :hx-include "#editor" :hx-target "#save-error" :hx-disabled-elt "button"
      (:input :name "name" :required t :maxlength "100" :placeholder "Query name" :aria-label "Query name")
      (:button :class "primary" :type "submit" "Save"))
     (:p :id "save-error" :role "alert" "")))))

(defun render-page ()
  (let ((example (or (assoc (ht:get-parameter "example") *examples* :test #'equal) (first *examples*))))
    (markup
     "<!DOCTYPE html>"
     (:html :lang "en"
      (str (page-head "Query"))
      (:body
       (str (sidebar :query))
       (str (topbar "Query"))
       (:div :class "workspace"
         (:main (str (editor example))
                (:section :id "results" :class "ready"
                  (:div (str (icon "square-terminal"))
                        (:h3 "Ready to run")
                        (:p "Run the query to see results, the plan and ELM.")))))
       (str (guide))
       (when *store-p* (str (save-dialog)))
       (:dialog :id "person" (:div :id "person-content" ""))
       (:div :role "status" :id "toast" :hidden t ""))))))
