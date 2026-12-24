(in-package #:cqlbase-console)

(defclass console (ht:acceptor) ())

(defun reject (status message)
  (setf (ht:return-code*) status)
  message)

(defun console-request (path)
  (cond
    ((equal path "/patient") (person-view (param "patient")))
    ((equal path "/query") (render-results (run-query)))
    (t
     (let* ((result (run-query))
            (rows (visible-rows result (equal "all" (param "scope")) (param "search"))))
       (render-rows rows (if (cl-ppcre:scan "^[0-9]{1,9}$" (param "page"))
                             (parse-integer (param "page")) 1))))))

(defun dispatch (path)
  (let ((asset (assoc path *assets* :test #'equal)))
    (cond
      ((member (ht:request-method*) '(:get :head))
       (cond
         (asset (setf (ht:content-type*) (second asset)) (third asset))
         ((equal path "/") (render-page))
         ((equal path "/live")
          (if *store-p*
              (engine:with-live-database (live *path* :durable t)
                (let ((*db* (engine::live-database-reader live))) (live-page live)))
              (live-page)))
         (t (reject 404 "Not found"))))
      ((not (eq (ht:request-method*) :post)) (reject 405 "Method not allowed"))
      ((not (equal (ht:header-in* "Origin") (concatenate 'string "http://" (ht:host))))
       (reject 403 "Expected a same-origin request"))
      ((not (equal (first (uiop:split-string (or (ht:header-in* "Content-Type") "") :separator ";"))
                   "application/x-www-form-urlencoded"))
       (reject 415 "Expected a form"))
      ((or (not (ht:header-in* "Content-Length"))
           (> (parse-integer (ht:header-in* "Content-Length")) 1048576))
       (reject 413 "Request too large"))
      ((and *store-p* (equal path "/views")) (save-view))
      ((and *store-p* (equal path "/changes")) (changes))
      ((member path '("/query" "/rows" "/patient") :test #'equal) (console-request path))
      (t (reject 404 "Not found")))))

(defvar *reader-lock* (sb-thread:make-mutex))

(defun handle-request (path)
  (if (or (equal path "/changes") (equal path "/views") (uiop:string-prefix-p "/assets/" path))
      (dispatch path)
      (sb-thread:with-mutex (*reader-lock*)
        ;; A CLI writer may have published a new generation between requests.
        (when *store-p*
          (handler-case (engine::check-current-snapshot *db*)
            (engine:stale-snapshot ()
              (let ((new (engine:open-store *path*)))
                (engine:close-database *db*)
                (setf *db* new)))))
        (dispatch path))))

(defmethod ht:acceptor-dispatch-request ((server console) request)
  (declare (ignore request))
  (setf (ht:content-type*) "text/html; charset=utf-8"
        (ht:header-out "Cache-Control") "no-store"
        (ht:header-out "X-Content-Type-Options") "nosniff"
        (ht:header-out "Referrer-Policy") "no-referrer"
        (ht:header-out "Content-Security-Policy")
        "default-src 'self'; frame-ancestors 'none'; base-uri 'none'; form-action 'self'; object-src 'none'")
  (let ((path (ht:script-name*)))
    (cond
      ((not (member (ht:host) '("127.0.0.1:8080" "localhost:8080") :test #'equal))
       (reject 403 "Use the local console address"))
      (t
       (handler-case (handle-request path)
         (engine:cursor-gap () (reject 409 "Change history expired. Reload to subscribe again."))
         (error (cause)
           (let ((message (princ-to-string cause)))
             (cond ((equal path "/views") (escape-string message))
                   ((member path '("/query" "/rows" "/patient") :test #'equal)
                    (setf (ht:header-out "HX-Retarget") "#results"
                          (ht:header-out "HX-Reswap") "outerHTML")
                    (render-error message))
                   (t (reject 500 (escape-string message)))))))))))

(defun start (path)
  (setf *path* path *store-p* (uiop:directory-exists-p path)
        *db* (engine::open-input path)
        ht:*show-lisp-errors-p* nil ht:*show-lisp-backtraces-p* nil)
  (let ((server (make-instance 'console :address "127.0.0.1" :port 8080
                               :document-root nil :access-log-destination nil :message-log-destination nil
                               :read-timeout 30 :write-timeout 30
                               :taskmaster (make-instance 'ht:one-thread-per-connection-taskmaster
                                                           :max-thread-count 16 :max-accept-count 24))))
    (unwind-protect
         (progn
           (ht:start server)
           (format t "CQLbase ~A at http://127.0.0.1:8080/~%" path)
           (finish-output)
           (handler-case (loop (sleep 3600)) (sb-sys:interactive-interrupt () nil)))
      (ht:stop server)
      (engine:close-database *db*))))
