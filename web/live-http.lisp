(in-package #:playground)

(defvar *live-slots* (sb-thread:make-semaphore :count 4))

(defun live-https-p ()
  ;; The listener is loopback-only and Caddy sets X-Forwarded-Proto.
  (equal (ht:header-in* "X-Forwarded-Proto") "https"))

(defun live-cookie-name ()
  (if (live-https-p) "__Host-cqlbase-live" "cqlbase-live-local"))

(defun set-live-cookie (session)
  (setf (ht:header-out "Set-Cookie")
        (format nil "~A=~A; Path=/; HttpOnly; SameSite=Strict~:[~;; Secure~]"
                (live-cookie-name) (live-session-id session) (live-https-p))))

(defun live-failure (status message)
  (setf (ht:return-code*) status
        (ht:content-type*) "text/plain; charset=utf-8")
  message)

(defun live-post-allowed-p ()
  (let ((origin (ht:header-in* "Origin"))
        (protocol (if (live-https-p) "https" "http")))
    (and (member (ht:header-in* "Sec-Fetch-Site") '(nil "same-origin") :test #'equal)
         (or (not origin) (equal origin (format nil "~A://~A" protocol (ht:host)))))))

(defun live-dispatch (session method start)
  (let* ((box (live-session-data session))
         (post (eq method :post)) (action (when post (param "action"))))
    (cond (start
           (set-live-cookie session)
           (sync-sandbox box)
           (live-workspace session))
          ((not post)
           (sync-sandbox box)
           (let ((fragment (live-workspace session :key (ht:get-parameter "key")
                                                  :template (ht:get-parameter "new"))))
             (if (ht:header-in* "HX-Request") fragment (live-page fragment))))
          ((not (equal (param "csrf") (live-session-csrf session)))
           (live-failure 403 "Reload Live Change to refresh your session."))
          ((not (equal (param "revision") (sandbox-revision (sync-sandbox box))))
           (live-failure 409 "Another tab changed the database. Copy your edits and reload."))
          ((equal action "watch")
           (let ((expression (param "expression")) (key (param "key")) (template (param "new")))
             (handler-case
                 (progn
                   (watch-expression session expression)
                   (live-workspace session :key key :template template :draft (param "json" nil)))
               (query-error (e)
                 (live-workspace session :key key :template template :draft (param "json" nil)
                                         :expression expression :query-error (princ-to-string e))))))
          ((equal action "reset")
           (reset-sandbox session)
           (live-workspace session))
          (t
           (let ((key (param "key")) (draft (param "json")))
             (handler-case
                 (live-workspace session :key (write-sandbox box action key draft))
               (query-error (e)
                 (live-workspace session :key key :template (param "new")
                                 :draft (unless (equal action "delete") draft)
                                 :message (princ-to-string e)))))))))

(defun live-request (method)
  (when (eq method :head) (return-from live-request ""))
  (when (and (eq method :post) (not (live-post-allowed-p)))
    (return-from live-request (live-failure 403 "Expected a same-origin request.")))
  (let* ((token (ht:cookie-in (live-cookie-name)))
         (start (and (eq method :post) (equal (param "action") "start"))))
    ;; Only a same-origin HTMX bootstrap may allocate a store. A stale write
    ;; never creates one. All later writes require both cookie and form token.
    (when (and start (not (equal "true" (ht:header-in* "HX-Request"))))
      (return-from live-request (live-failure 403 "Start from the playground page.")))
    (unless (sb-thread:try-semaphore *live-slots*)
      (return-from live-request (live-failure 503 "The playground is busy. Please retry.")))
    (unwind-protect
         (handler-case
             (call-with-live-session token start #'build-sandbox
               (lambda (session) (live-dispatch session method start)))
           (live-session-missing ()
             (if (and (eq method :get) (not (ht:header-in* "HX-Request")))
                 (live-intro)
                 (live-failure 403 "Session expired. Reload to start a new database.")))
           (live-session-full () (live-failure 503 "All playground sessions are in use. Try again later."))
           (error (cause)
             (format *error-output* "Live request failed (~A).~%" (type-of cause))
             (live-failure 500 "Could not complete the request. Reload to check the stored data.")))
      (sb-thread:signal-semaphore *live-slots*))))
