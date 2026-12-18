(in-package #:playground)

(defclass console (ht:acceptor) ())

(defun console-request (path)
  (let* ((ds (find-dataset (param "dataset")))
         (result (if (and (population-p ds) (not (equal path "/query")))
                     (fail "Only population counts are available for this dataset.")
                     (execute-query ds (param "source") (when (equal path "/patient") (param "patient"))))))
    (cond
      ((equal path "/query") (render-results result))
      ((equal path "/patient") result)
      (t
       (let* ((filter (param "search"))
              (rows (visible-rows result (equal "all" (param "scope"))
                                  (subseq filter 0 (min 100 (length filter))))))
         (if (equal path "/export")
             (progn
               (setf (ht:content-type*) "text/csv; charset=utf-8"
                     (ht:header-out "Content-Disposition") "attachment; filename=cqlbase.csv")
               (export-csv rows))
             (render-rows result rows
                          (if (cl-ppcre:scan "^[0-9]{1,4}$" (param "page"))
                              (parse-integer (param "page")) 1))))))))

(defun bad-query (message)
  (when (ht:header-in* "HX-Request")
    (setf (ht:header-out "HX-Retarget") "#results"
          (ht:header-out "HX-Reswap") "outerHTML"))
  (render-error message))

(defmethod ht:acceptor-dispatch-request ((server console) request)
  (declare (ignore request))
  (setf (ht:content-type*) "text/html; charset=utf-8"
        (ht:header-out "Cache-Control") "no-store")
  (handler-case
      (let ((path (ht:script-name*)) (method (ht:request-method*)))
        (cond
          ((and (member method '(:get :head)) (equal path "/cms130"))
           (measure-request method))
          ((and (member method '(:get :head)) (equal path "/live"))
           (live-request method))
          ((and (member method '(:get :head)) (equal path "/") (ht:get-parameter "replay"))
           (let ((step (ht:get-parameter "replay")))
             (if (cl-ppcre:scan "\\A[0-4]\\z" step)
                 (let ((generation (aref *replay* (parse-integer step))))
                   (if (ht:header-in* "HX-Request") generation (render-replay-page generation)))
                 (progn (setf (ht:return-code*) 404) "Unknown replay step"))))
          ((and (member method '(:get :head)) (equal path "/"))
           (let* ((example (find-example (ht:get-parameter "example")))
                  (dataset (find-dataset (or (ht:get-parameter "dataset")
                                             (if (fifth example) "clinical"
                                                 (dataset-id (first *datasets*)))))))
             (render-page dataset (if (population-p dataset)
                                      (find-example (ht:get-parameter "example") *population-examples*)
                                      example))))
          ((and (eq method :post) (member path '("/query" "/rows" "/patient" "/export" "/live" "/cms130") :test #'equal))
           (cond
             ((not (equal (first (uiop:split-string (or (ht:header-in* "Content-Type") "")
                                                     :separator ";"))
                          "application/x-www-form-urlencoded"))
              (setf (ht:return-code*) 415) "Expected a form")
             ((or (not (ht:header-in* "Content-Length"))
                  (> (parse-integer (ht:header-in* "Content-Length")) 16384))
              (setf (ht:return-code*) 413) "Request too large")
             ((and (ht:header-in* "Sec-Fetch-Site")
                   (not (member (ht:header-in* "Sec-Fetch-Site") '("same-origin" "none") :test #'equal)))
              (setf (ht:return-code*) 403) "Expected a same-origin request")
             ((equal path "/live") (live-request method))
             ((equal path "/cms130") (measure-request method))
             (t (console-request path))))
          (t (setf (ht:return-code*) 404) "Not found")))
    (query-error (e) (bad-query (princ-to-string e)))
    (engine::elm-error (e) (bad-query (engine::elm-error-message e)))
    (error (e)
      (bad-query (if (search "No Condition coverage" (princ-to-string e))
                     "This snapshot has no Condition coverage. Select Clinical cases to query diagnoses."
                     "The engine could not evaluate this query. Check the supported expressions in the guide.")))))

(defun start ()
  (setf ht:*show-lisp-errors-p* nil ht:*show-lisp-backtraces-p* nil)
  (ht:start (make-instance 'console :address "127.0.0.1" :port 8791
                           :document-root nil :access-log-destination nil :message-log-destination nil
                           :read-timeout 10 :write-timeout 10
                           :taskmaster (make-instance 'ht:one-thread-per-connection-taskmaster
                                                       :max-thread-count 16 :max-accept-count 24)))
  (format t "CQL console ready on loopback.~%")
  (loop (sleep 60) (sweep-live-sessions)))
