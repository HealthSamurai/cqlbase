(in-package #:playground)

;; Temporary private workspaces for Live Playground visitors. USERS counts the
;; requests running in a session or waiting for its lock. Only a session without
;; users can be removed, so its directory stays valid for the whole callback.
;;
;; *LIVE-REGISTRY-LOCK* guards the table and every slot except DATA. It is held
;; only for bookkeeping, never during file or database work. DATA belongs to the
;; request that holds the session's own lock.
(defconstant +live-session-limit+ 32)
(defparameter *live-session-idle* (* 20 60 internal-time-units-per-second))
(defparameter *live-session-age* (* 2 60 60 internal-time-units-per-second))
(defvar *live-sessions* (make-hash-table :test 'equal))
(defvar *live-registry-lock* (sb-thread:make-mutex :name "live session registry"))
(defvar *live-application* :editor)
(defgeneric close-session-data (data))
(defmethod close-session-data (data) (declare (ignore data)))

(define-condition live-session-missing (error) ()
  (:report "This live session does not exist or has expired."))
(define-condition live-session-full (error) ()
  (:report "All live sessions are in use. Try again later."))

(defun live-nonce ()
  "Return 32 bytes from the kernel as 64 lowercase hexadecimal digits."
  (let ((bytes (make-array 32 :element-type '(unsigned-byte 8))))
    (with-open-file (in "/dev/urandom" :element-type '(unsigned-byte 8))
      (assert (= 32 (read-sequence bytes in))))
    (format nil "~(~{~2,'0x~}~)" (coerce bytes 'list))))

;; A new session starts with one user, the request that creates it.
(defstruct live-session
  (application *live-application*)
  (id (live-nonce)) (csrf (live-nonce)) directory data
  (lock (sb-thread:make-mutex :name "live session"))
  (created (get-internal-real-time)) (touched (get-internal-real-time))
  (users 1) closed)

;; The next two functions require the registry lock.
(defun live-session-expired-p (session)
  (let ((now (get-internal-real-time)))
    (or (>= (- now (live-session-created session)) *live-session-age*)
        (and (zerop (live-session-users session))
             (>= (- now (live-session-touched session)) *live-session-idle*)))))

(defun claim-expired-sessions ()
  "Close unused sessions. The claim keeps other sweeps away during removal."
  (loop for session being the hash-values of *live-sessions*
        when (and (zerop (live-session-users session))
                  (or (live-session-closed session) (live-session-expired-p session)))
          do (setf (live-session-closed session) t (live-session-users session) 1)
          and collect session))

(defun remove-live-session (session)
  "Delete a closed session claimed by the caller. Return true on success.
After a failure it keeps its place in the table and the next sweep tries again."
  (let ((removed (handler-case
                     (let ((directory (live-session-directory session)))
                       (close-session-data (live-session-data session))
                       (when directory
                         (uiop:delete-directory-tree directory :validate t
                                                               :if-does-not-exist :ignore))
                       t)
                   (error () (format *error-output* "Could not delete a live session directory.~%")
                     nil))))
    (sb-thread:with-mutex (*live-registry-lock*)
      (if removed
          (remhash (live-session-id session) *live-sessions*)
          (setf (live-session-users session) 0)))
    removed))

(defun sweep-live-sessions ()
  "Delete expired sessions that no request is using. Return the number deleted."
  (count-if #'remove-live-session
            (sb-thread:with-mutex (*live-registry-lock*) (claim-expired-sessions))))

(defun reserve-live-session ()
  (flet ((reserve ()
           (let ((session (make-live-session)))
             (sb-thread:with-mutex (*live-registry-lock*)
               (when (< (hash-table-count *live-sessions*) +live-session-limit+)
                 (setf (gethash (live-session-id session) *live-sessions*) session))))))
    (or (reserve)
        (progn (sweep-live-sessions) (reserve))
        (error 'live-session-full))))

(defun make-live-directory ()
  ;; mkdtemp creates the directory with mode 0700. Its name reveals no session ID.
  (let ((template (merge-pathnames "cqlbase-live-XXXXXX" (uiop:temporary-directory))))
    (sb-ext:parse-native-namestring (sb-posix:mkdtemp (sb-ext:native-namestring template))
                                    nil *default-pathname-defaults* :as-directory t)))

(defun create-live-session (initializer)
  (let ((session (reserve-live-session)) (ready nil))
    (unwind-protect
         (let ((directory (make-live-directory)))
           (setf (live-session-directory session) directory
                 (live-session-data session) (funcall initializer directory)
                 ready t)
           session)
      (unless ready
        (setf (live-session-closed session) t)
        (remove-live-session session)))))

(defun claim-live-session (token)
  "Count the caller as a user before it waits, so a sweep cannot remove the session."
  (sb-thread:with-mutex (*live-registry-lock*)
    (let ((session (and token (gethash token *live-sessions*))))
      (when (and session (eq *live-application* (live-session-application session))
                 (not (live-session-closed session))
                 (not (live-session-expired-p session)))
        (incf (live-session-users session))
        session))))

(defun call-with-live-session (token create-p initializer callback)
  "Call CALLBACK with the session named by TOKEN, one request at a time.
An unknown TOKEN signals LIVE-SESSION-MISSING, or with CREATE-P starts a session
under a new ID. INITIALIZER receives its empty directory and returns the payload.
CALLBACK must not call this function again. Return all values of CALLBACK."
  (let ((session (or (claim-live-session token)
                     (if create-p
                         (create-live-session initializer)
                         (error 'live-session-missing)))))
    (unwind-protect
         (sb-thread:with-mutex ((live-session-lock session)) (funcall callback session))
      (sb-thread:with-mutex (*live-registry-lock*)
        (decf (live-session-users session))
        (setf (live-session-touched session) (get-internal-real-time))))))
