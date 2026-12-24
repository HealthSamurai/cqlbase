(in-package #:cqlbase-console)

(defun view-link (name)
  (concatenate 'string "/live?name=" (ht:url-encode name)))

(defun save-view ()
  (let ((name (string-trim '(#\Space #\Tab) (param "name"))))
    (unless (<= 1 (length name) 100) (error "Enter a name of 1 to 100 characters."))
    (engine:with-live-database (live *path* :durable t)
      (engine:materialize-cql live name (source) (definition)))
    (setf (ht:header-out "HX-Redirect") (view-link name))
    ""))

(defun changes ()
  ;; Poll only the selected view's committed deltas. Opening the catalog or
  ;; evaluating CQL here would repeat work even when no data has changed.
  (multiple-value-bind (batches cursor)
      (engine:view-changes *path* (param "name") (param "cursor"))
    (setf (ht:content-type*) "application/json")
    (with-output-to-string (out)
      (yason:encode
       (engine::cql-object
        "cursor" cursor "batches"
        (map 'vector
             (lambda (batch)
               (engine::cql-object
                "generation" (getf batch :generation)
                "matches" (or (getf batch :after-count) 'yason:null)
                "changes" (map 'vector
                               (lambda (row)
                                 (vector (getf row :patient)
                                         (engine::encode-change-value (getf row :before))
                                         (engine::encode-change-value (getf row :after))))
                               (getf batch :changes))))
             batches))
       out))))

(defun monitor (live view)
  (let ((name (engine::materialization-name view)))
    (multiple-value-bind (rows cursor count) (engine:subscribe-view live name)
      (markup
       (:section :id "monitor" :data-name (escape-string name) :data-cursor (escape-string cursor)
        (:div :class "live-heading"
         (:h2 (esc name))
         (:span :id "watching" :role "status" "Watching")
         (:button :id "pause" "Pause"))
        (:div :class "stats"
         (:span "Generation " (:strong :id "generation" (esc (total (engine:database-generation *db*)))))
         (:span "Patients " (:strong :id "patients" (esc (total (hash-table-count rows)))))
         (when count (htm (:span "Matches " (:strong :id "matches" (esc (total count)))))))
        (:details :class "library"
         (:summary (str (icon "file-code-2")) (esc (engine::materialization-definition view))
                   (str (icon "chevron-down")))
         (:pre (esc (engine::materialization-source view))))
        (:h3 "Result changes")
        (:p :id "stream-status" "Waiting for a change to a patient’s result.")
        (:table
         (:thead (:tr (:th "Generation") (:th "Patient ID") (:th "Before") (:th "After")))
         (:tbody :id "changes" "")))))))

(defun live-content (live)
  (let* ((views (engine::live-database-views live))
         (selected (if (ht:get-parameter "name")
                       (engine::find-view live (ht:get-parameter "name"))
                       (first views))))
    (markup
     (:section :class "view-list"
      (:a :class "new" :href "/" (str (icon "plus")) "New live query")
      (loop for view in views for name = (engine::materialization-name view)
            do (htm (:a :href (escape-string (view-link name))
                        :aria-current (when (eq view selected) "page")
                     (:strong (esc name))
                     (:small (esc (engine::materialization-definition view)))))))
     (if selected (str (monitor live selected))
         (htm (:section :class "live-empty"
               (:h2 (if views (str "Query not found") (str "No live queries yet")))
               (:p "Open Query, enter your CQL and select Save live query.")))))))

(defun live-page (&optional live)
  (markup
   "<!DOCTYPE html>"
   (:html :lang "en"
    (str (page-head "Live Queries" :live t))
    (:body :class "live"
     (str (sidebar :live))
     (str (topbar "Live Queries"))
     (:main
      (if live (str (live-content live))
          (htm (:section :class "live-empty"
                (:h2 "This snapshot is read-only")
                (:p "Create a durable store from your original NDJSON files to save live queries.")
                (:pre "cqlbase create study.store data/
cqlbase ui study.store")))))
     (str (guide))))))
