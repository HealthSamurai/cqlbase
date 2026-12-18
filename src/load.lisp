(require :asdf)
(require :sb-posix)
(asdf:load-system :yason)
;; The standalone runtime ships the Lisp source tree without ASDF metadata.
(dolist (file '("package" "octets" "json" "import" "events" "elm" "cql" "sort"
                "catalog" "resource-index" "seek" "overlay" "snapshot" "database" "plan" "evaluate" "publication" "store" "resources" "batch" "delta" "segments" "compaction" "views" "view-store" "changes" "cli"))
  (load (make-pathname :name file :type "lisp" :defaults *load-truename*)))
