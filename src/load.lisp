(require :asdf)
(require :sb-posix)
(asdf:load-system :yason)
;; The standalone runtime ships the Lisp source tree without ASDF metadata.
(dolist (file '("package" "octets" "json" "import" "events" "elm" "cql" "sort"
                "catalog" "resource-index" "snapshot" "seek" "database" "plan" "evaluate" "publication" "store" "resources" "batch" "views" "view-store" "changes" "cli"))
  (load (make-pathname :name file :type "lisp" :defaults *load-truename*)))
