;; Keep HTTP dependencies out of the embeddable ASDF system.
(pushnew :hunchentoot-no-ssl *features*)
(asdf:load-system :hunchentoot)
(asdf:load-system :cl-who)
(defpackage #:cqlbase-console
  (:use #:cl #:cl-who)
  (:local-nicknames (#:ht #:hunchentoot) (#:engine #:cqlbase))
  (:export #:start))
(in-package #:cqlbase-console)
(setf (html-mode) :html5)

(defun asset-bytes (name)
  (with-open-file (in (concatenate 'string "web/public/" name) :element-type '(unsigned-byte 8))
    (let ((data (make-array (file-length in) :element-type '(unsigned-byte 8))))
      (assert (= (length data) (read-sequence data in)))
      data)))

;; Read only the allowlist at build time. No document root or source checkout at runtime.
(defparameter *assets*
  (loop for (type . names) in
        '(("text/css" "tokens.css" "console.css" "navigation.css" "live.css")
          ("application/javascript" "console.js" "live.js" "htmx.min.js")
          ("image/svg+xml" "icons.svg" "mark.svg")
          ("font/woff2" "inter.woff2" "jetbrains-mono.woff2")
          ("text/plain; charset=utf-8" "licenses.txt"))
        append (loop for name in names
                     collect (list (concatenate 'string "/assets/" name) type
                                   (asset-bytes name)))))
(load "web/query.lisp")
(load "web/ui.lisp")
(load "web/live.lisp")
(load "web/http.lisp")
