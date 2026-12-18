(require :asdf)
(asdf:load-system :yason)
;; The standalone runtime ships the Lisp source tree without ASDF metadata.
(dolist (file '("package" "import" "events" "elm" "cql" "catalog" "snapshot" "seek" "database" "cli"))
  (load (make-pathname :name file :type "lisp" :defaults *load-truename*)))
