(require :asdf)
(asdf:load-system :yason)
(defpackage #:cqlbase (:use #:cl))

(load "src/elm.lisp")
(load "src/import.lisp")
(load "src/snapshot.lisp")
(load "src/cli.lisp")
