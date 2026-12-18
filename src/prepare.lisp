(in-package #:cqlbase)

(defun compile-cql (source)
  "Compile a supported CQL library to ELM without resolving external inputs."
  (handler-case (compile-indexed-cql source)
    (cql-error (original)
      (unless (and (stringp source) (<= (length source) +cql-max-characters+)) (error original))
      (let ((tokens (cql-tokenize source)))
        (if (loop for index from 1 below (length tokens)
                  thereis (and (equal (cql-token-text (aref tokens (1- index))) "using")
                               (equal (cql-token-text (aref tokens index)) "QICore")))
            (compile-qicore-cql source)
            (compile-fhir-cql source))))))

(defun local-document (input &optional allow-cql)
  (cond ((hash-table-p input)
         ;; A prepared plan cannot inherit mutable state from its caller.
         (parse-document (with-output-to-string (out) (yason:encode input out))))
        ((and allow-cql (equal "cql" (pathname-type (native-path input))))
         (compile-cql (read-source input)))
        (t (read-elm input))))

(defun prepare-library (input &key libraries value-sets)
  "Bind CQL or ELM and its entire versioned graph from explicit local inputs.
INPUT and LIBRARIES are paths or ELM documents. VALUE-SETS contains FHIR
ValueSets or Bundles as paths or parsed objects."
  (flet ((library (file) (elm-object (local-document file t) "library" "document")))
    (bind-libraries (library input) (mapcar #'library libraries)
                    (mapcar #'local-document value-sets))))

(defun extended-elm-p (lib name)
  ;; Retain the indexed resolver's diagnostics for ordinary scalar plans.
  (let ((visited (make-hash-table)))
    (labels ((visit (node)
               (cond ((elm-array-p node) (some #'visit node))
                     ((hash-table-p node)
                      (let ((type (j node "type")))
                        (cond ((equal type "ExpressionRef") (definition (j node "name")))
                              ((equal type "Retrieve") t)
                              ((member type '("Property" "Query" "FunctionRef" "InValueSet" "Flatten")
                                       :test #'equal) t)
                              ((equal type "Literal") (search "String" (j node "valueType" "")))
                              (t (or (visit (j node "operand")) (visit (j node "source")))))))))
             (definition (label)
               (let ((def (find label (elm-definitions lib "statements") :test #'equal
                                :key (lambda (item) (j item "name")))))
                 (when (and def (not (gethash def visited)))
                   (setf (gethash def visited) t)
                   (visit (j def "expression"))))))
      (or (plusp (length (elm-definitions lib "valueSets")))
          (plusp (length (elm-definitions lib "codes")))
          (some (lambda (item) (not (equal (j item "path") "FHIRHelpers")))
                (elm-definitions lib "includes"))
          (definition name)))))

(defun prepare-document (doc name libraries sets)
  (if (or libraries sets
          (and (hash-table-p (j doc "library"))
               (or (plusp (length (elm-definitions (j doc "library") "valueSets")))
                   (some (lambda (item) (not (equal (j item "path") "FHIRHelpers")))
                         (elm-definitions (j doc "library") "includes")))))
      (prepare-definition (prepare-library doc :libraries libraries :value-sets sets) name)
      (handler-case (%prepare (lower-elm doc name))
        (elm-error (cause)
          (unless (and (hash-table-p (j doc "library")) (extended-elm-p (j doc "library") name))
            (error cause))
          (prepare-definition (prepare-library doc) name)))))

(defun prepare-query-json (text definition &key libraries value-sets)
  "Prepare a named expression from ELM JSON."
  (prepare-document (parse-document text) definition libraries value-sets))

(defun prepare-cql (source definition &key libraries value-sets)
  "Prepare CQL text and return its ELM document as a second value."
  (let ((elm (compile-cql source)))
    (values (prepare-document elm definition libraries value-sets) elm)))

(defun prepare-query (path definition &key libraries value-sets)
  "Read CQL or ELM once. The result can be used after removing the file."
  (let ((type (pathname-type (native-path path))))
    (unless (member type '("cql" "json") :test #'equal)
      (error "Expected a .cql or .json library"))
    (prepare-document (local-document path t) definition libraries value-sets)))
