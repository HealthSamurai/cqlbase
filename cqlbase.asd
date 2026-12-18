(asdf:defsystem "cqlbase"
  :description "Embedded FHIR snapshots and prepared CQL queries for SBCL"
  :depends-on ("yason")
  :serial t
  :pathname "src"
  :components ((:file "package")
               (:file "import")
               (:file "events")
               (:file "elm")
               (:file "catalog")
               (:file "snapshot")
               (:file "seek")
               (:file "database")))
