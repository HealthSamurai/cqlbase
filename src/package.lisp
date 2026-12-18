(defpackage #:cqlbase
  (:use #:cl)
  (:export #:open-database #:close-database #:with-database
           #:prepare-query #:prepare-query-json #:query-result-type #:execute-query
           #:unknown-patient #:database-closed
           #:elm-error #:elm-error-message))
