(asdf:defsystem "cqlbase"
  :description "Embedded FHIR snapshots and prepared CQL queries for SBCL"
  :depends-on ("yason" "sb-posix")
  :serial t
  :pathname "src"
  :components ((:file "package")
               (:file "octets")
               (:file "json")
               (:file "import")
               (:file "events")
               (:file "elm")
               (:file "cql")
               (:file "sort")
               (:file "catalog")
               (:file "resource-index")
               (:file "snapshot")
               (:file "seek")
               (:file "database")
               (:file "plan")
               (:file "evaluate")
               (:file "publication")
               (:file "resources")
               (:file "batch")
               (:file "views")))
