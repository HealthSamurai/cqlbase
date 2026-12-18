(require :asdf)
(require :sb-posix)
(asdf:load-system :yason)
;; The standalone runtime ships the Lisp source tree without ASDF metadata.
(dolist (file '("package" "octets" "json" "import" "events" "elm" "cql" "sort"
                "catalog" "resource-index" "seek" "overlay" "snapshot" "database" "publication"
                "resources" "libraries" "fhir-cql" "qicore-cql" "interpret" "collections"
                "prepare" "plan" "evaluate" "parallel" "store" "batch" "delta" "segments"
                "compaction" "views" "view-store" "changes" "cli"))
  (load (make-pathname :name file :type "lisp" :defaults *load-truename*)))
