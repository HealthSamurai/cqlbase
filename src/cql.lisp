(in-package #:cqlbase)

;;; Translate the supported CQL subset to ELM for FHIR 4.0.1.
;;;
;;; The lexer keeps all source text in strings. The parser builds a small tree
;;; using the operator precedence of the CQL grammar. The compiler then resolves
;;; names, checks types and emits ELM in the form produced by CQFramework,
;;; with source locators on patient-level expressions. Valid CQL outside the
;;; subset is an error.
;;; Load this file after events.lisp. It uses INSTANT-MS and DECIMAL-VALUE.

(defparameter +cql-max-characters+ 65536)
(defparameter +cql-max-tokens+ 4096)
(defparameter +cql-max-depth+ 64 "Nesting of one expression.")
(defparameter +cql-max-definitions+ 128)
(defparameter +cql-max-expanded-nodes+ 1024
  "Size of a definition after the resolver replaces references by their content.")

(define-condition cql-error (error)
  ((message :initarg :message :reader cql-error-message)
   (line :initarg :line :reader cql-error-line)
   (column :initarg :column :reader cql-error-column))
  (:documentation "A problem in CQL source. Line and column start at 1.")
  (:report (lambda (condition stream)
             (format stream "CQL ~D:~D: ~A"
                     (cql-error-line condition)
                     (cql-error-column condition)
                     (cql-error-message condition)))))

(defun cql-fail-at (line column control &rest arguments)
  (error 'cql-error :line line :column column
                    :message (apply #'format nil control arguments)))

(defun cql-quote (text)
  "Show source text in a diagnostic without copying a long token."
  (if (> (length text) 60)
      (format nil "'~A...'" (subseq text 0 57))
      (format nil "'~A'" text)))

;;; Lexer

;; KIND is :WORD, :IDENTIFIER (quoted), :STRING, :INTEGER, :DECIMAL, :DATETIME,
;; :SYMBOL or :END. TEXT is decoded for strings and quoted identifiers.
(defstruct cql-token kind text line column end-column)

(defparameter +cql-keywords+
  '("library" "version" "using" "called" "include" "public" "private" "parameter"
    "default" "codesystem" "valueset" "codesystems" "code" "from" "concept" "List"
    "Interval" "Tuple" "Choice" "define" "context" "fluent" "function" "returns"
    "external" "with" "without" "in" "let" "where" "return" "all" "distinct"
    "aggregate" "starting" "sort" "by" "asc" "ascending" "desc" "descending" "is"
    "not" "null" "true" "false" "as" "cast" "exists" "properly" "between" "and"
    "duration" "difference" "union" "intersect" "except" "contains" "or" "xor"
    "implies" "year" "month" "week" "day" "hour" "minute" "second" "millisecond"
    "date" "time" "timezone" "timezoneoffset" "years" "months" "weeks" "days"
    "hours" "minutes" "seconds" "milliseconds" "convert" "to" "start" "end" "of"
    "width" "successor" "predecessor" "singleton" "point" "minimum" "maximum" "div"
    "mod" "if" "then" "else" "case" "flatten" "expand" "collapse" "per" "when"
    "before" "after" "starts" "ends" "occurs" "same" "includes" "during" "within"
    "meets" "overlaps" "display" "Code" "Concept")
  "Words that name a declaration or an alias only when quoted.")

(defun cql-digit-p (character)
  (and character (char<= #\0 character #\9)))

(defun cql-letter-p (character)
  (and character
       (or (char<= #\a character #\z) (char<= #\A character #\Z)
           (char= character #\_))))

(defun cql-tokenize (source)
  "Return the tokens of SOURCE as a vector ending with an :END token."
  (let ((tokens (make-array 256 :adjustable t :fill-pointer 0))
        (length (length source))
        (position 0) (line 1) (column 1))
    (labels
        ((look (&optional (ahead 0))
           (let ((index (+ position ahead)))
             (and (< index length) (char source index))))
         (next ()
           (let ((character (char source position)))
             (incf position)
             (if (char= character #\Newline)
                 (setf line (1+ line) column 1)
                 (incf column))
             character))
         (add (kind text start-line start-column)
           (when (>= (length tokens) +cql-max-tokens+)
             (cql-fail-at start-line start-column
                          "Source has more than ~D tokens" +cql-max-tokens+))
           ;; No token spans lines, so the lexer is now just after its last character.
           (vector-push-extend (make-cql-token :kind kind :text text
                                               :line start-line :column start-column
                                               :end-column (1- column))
                               tokens))
         (take-while (test)
           (let ((start position))
             (loop while (and (look) (funcall test (look))) do (next))
             (subseq source start position)))
         (hex (start-line start-column)
           (let ((value 0))
             (dotimes (index 4 value)
               (let ((digit (and (look) (< (char-code (look)) 128)
                                 (digit-char-p (look) 16))))
                 (unless digit
                   (cql-fail-at start-line start-column
                                "Expected four hexadecimal digits after \\u"))
                 (next)
                 (setf value (+ (* value 16) digit))))))
         (unicode (start-line start-column)
           ;; JSON output needs complete characters, so combine surrogate pairs.
           (let ((code (hex start-line start-column)))
             (flet ((lone ()
                      (cql-fail-at start-line start-column
                                   "Unpaired surrogate in a \\u escape")))
               (cond ((<= #xDC00 code #xDFFF) (lone))
                     ((<= #xD800 code #xDBFF)
                      (unless (and (eql (look) #\\) (eql (look 1) #\u)) (lone))
                      (next) (next)
                      (let ((low (hex start-line start-column)))
                        (unless (<= #xDC00 low #xDFFF) (lone))
                        (code-char (+ #x10000 (ash (- code #xD800) 10)
                                      (- low #xDC00)))))
                     (t (code-char code))))))
         (escape (start-line start-column)
           (let ((character (and (look) (next))))
             (case character
               ((#\' #\" #\` #\\ #\/) character)
               (#\f #\Page) (#\n #\Newline) (#\r #\Return) (#\t #\Tab)
               (#\u (unicode start-line start-column))
               (t (cql-fail-at start-line start-column "Unknown escape sequence")))))
         (quoted (kind)
           (let ((start-line line) (start-column column) (delimiter (next)))
             (add kind
                  (with-output-to-string (out)
                    (loop
                      (unless (look)
                        (cql-fail-at start-line start-column "Unclosed ~:[identifier~;string~]"
                                     (eq kind :string)))
                      (let* ((at-line line) (at-column column) (character (next)))
                        (cond ((char= character delimiter) (return))
                              ((char= character #\\)
                               (setf character (escape at-line at-column))))
                        ;; Snapshots and FHIR codes cannot contain these either.
                        (when (or (< (char-code character) 32)
                                  (= (char-code character) 127))
                          (cql-fail-at at-line at-column
                                       "Control characters are not supported in ~:[identifiers~;strings~]"
                                       (eq kind :string)))
                        (when (<= #xD800 (char-code character) #xDFFF)
                          (cql-fail-at at-line at-column "Invalid Unicode character"))
                        (write-char character out))))
                  start-line start-column)))
         (numeral ()
           (let* ((start-line line) (start-column column)
                  (text (take-while #'cql-digit-p))
                  (kind :integer))
             (when (and (eql (look) #\.) (cql-digit-p (look 1)))
               (next)
               (setf kind :decimal
                     text (concatenate 'string text "." (take-while #'cql-digit-p))))
             (when (cql-letter-p (look))
               (cql-fail-at start-line start-column "Invalid or unsupported number"))
             (add kind text start-line start-column)))
         (comment ()
           (let ((start-line line) (start-column column))
             (next)
             (if (char= (next) #\/)
                 (loop until (member (look) '(nil #\Newline)) do (next))
                 (loop
                   (unless (look 1)
                     (cql-fail-at start-line start-column "Unclosed comment"))
                   (when (and (char= (look) #\*) (char= (look 1) #\/))
                     (next) (next)
                     (return))
                   (next))))))
      ;; Editors may save a byte order mark.
      (when (and (look) (= (char-code (look)) #xFEFF)) (incf position))
      (loop while (look) do
        (let ((character (look)) (start-line line) (start-column column))
          (cond
            ((member character '(#\Space #\Tab #\Newline #\Return)) (next))
            ((and (char= character #\/) (member (look 1) '(#\/ #\*))) (comment))
            ((cql-letter-p character)
             (add :word (take-while (lambda (c) (or (cql-letter-p c) (cql-digit-p c))))
                  start-line start-column))
            ((cql-digit-p character) (numeral))
            ((char= character #\') (quoted :string))
            ((member character '(#\" #\`)) (quoted :identifier))
            ((char= character #\@)
             (next)
             (add :datetime (take-while (lambda (c) (or (cql-digit-p c) (find c "-+:.TZ"))))
                  start-line start-column))
            ((and (look 1)
                  (member (subseq source position (+ position 2))
                          '(">=" "<=" "!=" "!~" "->") :test #'string=))
             (add :symbol (coerce (list (next) (next)) 'string) start-line start-column))
            ((find character ":.,()[]{}=<>~+-*/^|&%")
             (add :symbol (string (next)) start-line start-column))
            ((char<= #\! character #\~)
             (cql-fail-at line column "Unexpected character ~A" (cql-quote (string character))))
            (t (cql-fail-at line column "Unexpected character U+~4,'0X" (char-code character))))))
      (add :end "end of input" line column))
    tokens))

;;; Parser

;; KIND names an operation. VALUE holds names and literal text as strings.
;; LINE and COLUMN are the place to report. FIRST and LAST are the outer tokens.
(defstruct cql-node kind value children line column first last (depth 1))

(defstruct cql-definition name node token (state :new) elm type size)

(defstruct cql-library
  name version using include context
  (systems nil)                         ; reversed (name uri) entries
  (definitions nil)                     ; reversed in the parser, then in order
  (names (make-hash-table :test #'equal)))

(defvar *cql-tokens*)
(defvar *cql-position*)
(defvar *cql-depth*)

(defun cql-peek (&optional (ahead 0))
  (aref *cql-tokens* (min (+ *cql-position* ahead) (1- (length *cql-tokens*)))))

(defun cql-next ()
  (prog1 (cql-peek) (incf *cql-position*)))

(defun cql-fail (place control &rest arguments)
  "Signal an error at PLACE, a token or a node."
  (multiple-value-bind (line column)
      (if (cql-token-p place)
          (values (cql-token-line place) (cql-token-column place))
          (values (cql-node-line place) (cql-node-column place)))
    (apply #'cql-fail-at line column control arguments)))

(defun cql-describe (token)
  (case (cql-token-kind token)
    (:end "end of input")
    (:string (format nil "string ~A" (cql-quote (cql-token-text token))))
    (:datetime (cql-quote (concatenate 'string "@" (cql-token-text token))))
    (t (cql-quote (cql-token-text token)))))

(defun cql-at-p (text &optional (ahead 0))
  "Is the next token the keyword or symbol TEXT?"
  (let ((token (cql-peek ahead)))
    (and (member (cql-token-kind token) '(:word :symbol))
         (string= (cql-token-text token) text))))

(defun cql-accept (text)
  (and (cql-at-p text) (cql-next)))

(defun cql-expect (text)
  (or (cql-accept text)
      (cql-fail (cql-peek) "Expected '~A', found ~A" text (cql-describe (cql-peek)))))

(defun cql-expect-kind (kind description)
  (if (eq (cql-token-kind (cql-peek)) kind)
      (cql-next)
      (cql-fail (cql-peek) "Expected ~A, found ~A" description (cql-describe (cql-peek)))))

(defun cql-name-p (token)
  (or (eq (cql-token-kind token) :identifier)
      (and (eq (cql-token-kind token) :word)
           (not (member (cql-token-text token) +cql-keywords+ :test #'string=)))))

(defun cql-expect-name (description)
  (let ((token (cql-peek)))
    (cond ((not (cql-name-p token))
           (cql-fail token "Expected ~A, found ~:[~;reserved word ~]~A" description
                     (eq (cql-token-kind token) :word) (cql-describe token)))
          ((zerop (length (cql-token-text token)))
           (cql-fail token "Expected ~A, found an empty identifier" description))
          (t (cql-next)))))

(defun cql-expect-text (description)
  "Read a nonempty string."
  (let ((token (cql-expect-kind :string description)))
    (when (zerop (length (cql-token-text token)))
      (cql-fail token "Expected ~A, found an empty string" description))
    (cql-token-text token)))

(defun cql-before-p (token other)
  (or (< (cql-token-line token) (cql-token-line other))
      (and (= (cql-token-line token) (cql-token-line other))
           (< (cql-token-column token) (cql-token-column other)))))

(defun cql-new-node (kind place value &rest children)
  "Make a node reported at the token PLACE. CHILDREN are in source order."
  (let ((first (if children (cql-node-first (first children)) place))
        (last (if children (cql-node-last (first (last children))) place))
        (depth (1+ (reduce #'max children :key #'cql-node-depth :initial-value 0))))
    (when (> depth +cql-max-depth+)
      (cql-fail place "Expression has more than ~D nested levels" +cql-max-depth+))
    (make-cql-node :kind kind :value value :children children :depth depth
                   :line (cql-token-line place) :column (cql-token-column place)
                   :first (if (cql-before-p place first) place first)
                   :last (if (cql-before-p last place) place last))))

(defun cql-close (node last)
  "Extend NODE to the token LAST."
  (setf (cql-node-last node) last)
  node)

;; A higher level binds more tightly. This is the order in the CQL grammar.
(defparameter +cql-operators+
  '((">=" 5 :at-least) (">" 5 :greater) ("<=" 5 :at-most) ("<" 5 :less) ("during" 4 :in)
    ("=" 3 :equal) ("!=" 3 :not-equal) ("in" 2 :in) ("and" 1 :and) ("or" 0 :or)))
(defparameter +cql-as-level+ 8 "Also the level of 'is'.")
(defparameter +cql-not-level+ 7)
(defparameter +cql-exists-level+ 6)

(defparameter +cql-unsupported-operators+
  '("xor" "implies" "union" "intersect" "except" "|" "~" "!~" "+" "-" "*" "/" "^" "&"
    "div" "mod" "between" "properly" "contains" "before" "after" "same" "starts" "ends"
    "occurs" "includes" "included" "within" "meets" "overlaps" "sort" "return" "let"
    "with" "without" "aggregate"))

(defun cql-check-operator ()
  "Name an unsupported operator instead of reporting it as unexpected input."
  (let ((token (cql-peek)))
    (when (and (member (cql-token-kind token) '(:word :symbol))
               (member (cql-token-text token) +cql-unsupported-operators+ :test #'string=))
      (cql-fail token "Unsupported operator or clause ~A" (cql-describe token)))))

(declaim (ftype function cql-parse-expression cql-expression cql-compile-definition))

(defun cql-parse-retrieve ()
  (let* ((start (cql-expect "["))
         (resource (cql-expect-name "a resource type"))
         (system nil) (code nil) (display nil))
    (when (cql-accept ":")
      (unless (cql-at-p "Code")
        (cql-fail (cql-peek) "Expected Code '...' from a code system, found ~A"
                  (cql-describe (cql-peek))))
      (cql-next)
      (setf code (cql-expect-text "a code string"))
      (cql-expect "from")
      (setf system (cql-expect-name "a code system name"))
      (when (cql-accept "display")
        (setf display (cql-expect-text "a display string"))))
    (cql-close (cql-new-node :retrieve start (list resource code system display))
               (cql-expect "]"))))

(defun cql-parse-interval ()
  (let ((start (cql-expect "Interval")))
    (when (cql-at-p "(")
      (cql-fail (cql-peek) "Open interval bounds are not supported. Use Interval[start, end]"))
    (cql-expect "[")
    (let ((low (cql-parse-expression)))
      (cql-expect ",")
      (let ((high (cql-parse-expression)))
        (when (cql-at-p ")")
          (cql-fail (cql-peek) "Open interval bounds are not supported. Use Interval[start, end]"))
        (cql-close (cql-new-node :interval start nil low high) (cql-expect "]"))))))

(defun cql-parse-primary ()
  (let ((token (cql-peek)))
    (flet ((literal () (cql-new-node (cql-token-kind token) (cql-next) (cql-token-text token))))
      (cond
        ((cql-accept "(")
         ;; Locators include the parentheses around an expression.
         (let ((node (cql-parse-expression)))
           (setf (cql-node-first node) token)
           (cql-close node (cql-expect ")"))))
        ((cql-at-p "[") (cql-parse-retrieve))
        ((cql-at-p "Interval") (cql-parse-interval))
        ((cql-accept "not")
         (cql-new-node :not token nil (cql-parse-expression +cql-not-level+)))
        ((cql-accept "exists")
         (cql-new-node :exists token nil (cql-parse-expression +cql-exists-level+)))
        ((member (cql-token-kind token) '(:string :integer :decimal :datetime)) (literal))
        ((cql-accept "null") (cql-new-node :null token nil))
        ((or (cql-accept "true") (cql-accept "false"))
         (cql-new-node :boolean token (cql-token-text token)))
        ((cql-name-p token)
         (cql-expect-name "a name")
         (cond ((not (cql-at-p "(")) (cql-new-node :name token (cql-token-text token)))
               ((string= (cql-token-text token) "Count")
                (cql-next)
                (let ((argument (cql-parse-expression)))
                  (cql-close (cql-new-node :count token nil argument) (cql-expect ")"))))
               (t (cql-fail token "Unsupported function ~A" (cql-describe token)))))
        ((member (cql-token-kind token) '(:word :symbol))
         (cql-fail token "Unexpected or unsupported expression at ~A" (cql-describe token)))
        (t (cql-fail token "Expected an expression, found ~A" (cql-describe token)))))))

(defun cql-parse-term ()
  "Parse a primary expression, its property path and an optional query."
  (let* ((start (cql-peek)) (node (cql-parse-primary)))
    (loop while (cql-accept ".") do
      (let ((token (cql-next)))
        (unless (member (cql-token-kind token) '(:word :identifier))
          (cql-fail token "Expected a property name, found ~A" (cql-describe token)))
        (when (cql-at-p "(")
          (cql-fail token "Unsupported function ~A" (cql-describe token)))
        (setf node (cql-new-node :property token (cql-token-text token) node))))
    ;; CQL allows an alias after a retrieve or a parenthesized expression.
    (when (and (cql-name-p (cql-peek))
               (eq (cql-token-kind start) :symbol)
               (member (cql-token-text start) '("[" "(") :test #'string=))
      (let ((alias (cql-expect-name "an alias")))
        (cql-check-operator)
        (unless (cql-accept "where")
          (cql-fail (cql-peek) "Expected 'where' after alias ~A, found ~A"
                    (cql-describe alias) (cql-describe (cql-peek))))
        (setf node (cql-new-node :query alias (cql-token-text alias)
                                 node (cql-parse-expression)))
        (cql-check-operator)))
    node))

(defun cql-parse-null-test (operand)
  "Parse the rest of 'is null' or 'is not null'."
  (let* ((token (cql-expect "is")) (negated (cql-accept "not")) (value (cql-peek)))
    (unless (cql-accept "null")
      (cql-fail value "Only 'is null' and 'is not null' are supported, found ~A"
                (cql-describe value)))
    (cql-close (cql-new-node (if negated :is-not-null :is-null) token nil operand) value)))

(defun cql-parse-expression (&optional (level 0))
  (let ((*cql-depth* (1+ *cql-depth*)))
    (when (> *cql-depth* +cql-max-depth+)
      (cql-fail (cql-peek) "Expression has more than ~D nested levels" +cql-max-depth+))
    (let ((left (cql-parse-term)))
      (loop
        (let* ((token (cql-peek))
               (operator (and (member (cql-token-kind token) '(:word :symbol))
                              (assoc (cql-token-text token) +cql-operators+ :test #'string=))))
          (cond ((and operator (>= (second operator) level))
                 (cql-next)
                 ;; Operators of one level associate to the left.
                 (setf left (cql-new-node (third operator) token nil left
                                          (cql-parse-expression (1+ (second operator))))))
                ((and (cql-at-p "as") (>= +cql-as-level+ level))
                 (cql-next)
                 (let ((model (cql-expect-name "a FHIR type such as FHIR.Quantity")))
                   (cql-expect ".")
                   (let ((type (cql-next)))
                     (unless (member (cql-token-kind type) '(:word :identifier))
                       (cql-fail type "Expected a type name, found ~A" (cql-describe type)))
                     (setf left (cql-close (cql-new-node :as token (list model type) left)
                                           type)))))
                ((and (cql-at-p "is") (>= +cql-as-level+ level))
                 (setf left (cql-parse-null-test left)))
                (t (cql-check-operator)
                   (return left))))))))

(defun cql-declare-name (library token)
  "Declarations of every kind share one set of names."
  (let* ((name (cql-token-text token))
         (names (cql-library-names library))
         (first (gethash name names)))
    (when first
      (cql-fail token "Name ~A is already ~:[reserved~;~:*declared at ~A~]"
                (cql-describe token)
                (and (cql-token-p first)
                     (format nil "~D:~D" (cql-token-line first) (cql-token-column first)))))
    (setf (gethash name names) token)
    name))

(defun cql-expect-version ()
  (cql-expect "version")
  (let ((token (cql-peek)))
    (unless (string= (cql-expect-text "version '4.0.1'") +fhir-version+)
      (cql-fail token "Unsupported version ~A, expected '~A'"
                (cql-describe token) +fhir-version+))))

(defun cql-parse-using (library start)
  (let ((model (cql-expect-name "a data model name")))
    (unless (string= (cql-token-text model) "FHIR")
      (cql-fail model "Unsupported data model ~A, expected FHIR" (cql-describe model)))
    (when (cql-library-using library)
      (cql-fail start "The FHIR model is already declared"))
    (cql-expect-version)
    (when (cql-at-p "called")
      (cql-fail (cql-peek) "A local name for the FHIR model is not supported"))
    (cql-declare-name library model)
    (setf (cql-library-using library) t)))

(defun cql-parse-include (library start)
  (let ((name (cql-expect-name "a library name")))
    (unless (string= (cql-token-text name) "FHIRHelpers")
      (cql-fail name "Unsupported library ~A. Only FHIRHelpers is available" (cql-describe name)))
    (when (cql-library-include library)
      (cql-fail start "FHIRHelpers is already included"))
    (cql-expect-version)
    (setf (cql-library-include library)
          (cql-declare-name library (if (cql-accept "called")
                                        (cql-expect-name "a local library name")
                                        name)))))

(defun cql-parse-codesystem (library)
  (let ((name (cql-expect-name "a code system name")))
    (cql-expect ":")
    (let ((uri (cql-expect-text "a code system URI")))
      (when (cql-at-p "version")
        (cql-fail (cql-peek) "Code system versions are not supported"))
      (push (list (cql-declare-name library name) uri) (cql-library-systems library)))))

(defun cql-parse-define (library start)
  (when (>= (length (cql-library-definitions library)) +cql-max-definitions+)
    (cql-fail start "Library has more than ~D definitions" +cql-max-definitions+))
  (when (or (cql-at-p "function") (cql-at-p "fluent"))
    (cql-fail (cql-peek) "Function definitions are not supported"))
  (let ((name (cql-expect-name "a definition name")))
    (cql-declare-name library name)
    (cql-expect ":")
    (push (make-cql-definition :name (cql-token-text name) :token name
                               :node (cql-parse-expression))
          (cql-library-definitions library))))

(defun cql-parse-library ()
  (let ((library (make-cql-library)) (statements nil))
    ;; Patient is the definition that ELM adds for the context.
    (dolist (name '("System" "Patient"))
      (setf (gethash name (cql-library-names library)) t))
    (cql-expect "library")
    (setf (cql-library-name library) (cql-token-text (cql-expect-name "a library name")))
    (when (cql-accept "version")
      (setf (cql-library-version library) (cql-expect-text "a library version")))
    (loop until (eq (cql-token-kind (cql-peek)) :end) do
      (let ((start (cql-next)))
        (flet ((is (text)
                 (and (eq (cql-token-kind start) :word) (string= (cql-token-text start) text)))
               (early ()
                 (when statements
                   (cql-fail start "Put ~A before the context and the definitions"
                             (cql-describe start)))))
          (cond
            ((is "using") (early) (cql-parse-using library start))
            ((is "include") (early) (cql-parse-include library start))
            ((is "codesystem") (early) (cql-parse-codesystem library))
            ((is "context")
             (let ((name (cql-expect-name "Patient")))
               (unless (string= (cql-token-text name) "Patient")
                 (cql-fail name "Unsupported context ~A, expected Patient" (cql-describe name)))
               (unless (cql-library-using library)
                 (cql-fail start "Declare using FHIR version '~A' before the context" +fhir-version+))
               (when (cql-library-context library)
                 (cql-fail start "The Patient context is already declared"))
               (setf statements t (cql-library-context library) t)))
            ((is "define")
             (unless (cql-library-context library)
               (cql-fail start "Declare context Patient before the definitions"))
             (cql-parse-define library start))
            ((some #'is '("valueset" "code" "concept" "parameter" "public" "private"))
             (cql-fail start "Unsupported declaration ~A" (cql-describe start)))
            (t (cql-fail start "Expected a declaration, found ~A" (cql-describe start)))))))
    (unless (cql-library-definitions library)
      (cql-fail (cql-peek) "Library has no definitions"))
    (setf (cql-library-definitions library) (nreverse (cql-library-definitions library))
          (cql-library-systems library) (nreverse (cql-library-systems library)))
    library))

;;; Compiler

(defvar *cql-library*)
(defvar *cql-size* 0 "Expanded nodes in the definition being compiled.")

(defun cql-object (&rest fields)
  (let ((object (make-hash-table :test #'equal)))
    (loop for (key value) on fields by #'cddr
          do (setf (gethash key object) value))
    object))

(defun cql-literal (type value)
  (cql-object "type" "Literal" "valueType" (format nil "{urn:hl7-org:elm-types:r1}~A" type)
              "value" value))

(defun cql-unary (type operand)
  (cql-object "type" type "operand" operand))

(defun cql-binary (type left right)
  (cql-object "type" type "operand" (vector left right)))

(defun cql-locate (elm node)
  "Add the source range of NODE. Both ends are inclusive, as in CQFramework."
  (let* ((first (cql-node-first node)) (last (cql-node-last node))
         (start (format nil "~D:~D" (cql-token-line first) (cql-token-column first)))
         (end (format nil "~D:~D" (cql-token-line last) (cql-token-end-column last))))
    (setf (gethash "locator" elm)
          (if (string= start end) start (format nil "~A-~A" start end)))
    elm))

(defun cql-left (node) (first (cql-node-children node)))
(defun cql-right (node) (second (cql-node-children node)))
(defun cql-kind-p (node &rest kinds) (member (cql-node-kind node) kinds))

(defun cql-type-name (type)
  (case type
    (:boolean "Boolean") (:integer "Integer") (:string "String") (:decimal "Decimal")
    (:null "null") (:datetime "DateTime") (:interval "Interval<DateTime>") (:list "a list of resources")
    (t "an unconverted FHIR element")))

(defun cql-count-nodes (node amount)
  (when (> (incf *cql-size* amount) +cql-max-expanded-nodes+)
    (cql-fail node "Definition has more than ~D nodes after expanding references"
              +cql-max-expanded-nodes+)))

(defun cql-datetime (node)
  "Return the ELM of a UTC literal with milliseconds and its instant."
  (let* ((text (cql-node-value node)) (length (length text)))
    (unless (and (or (and (= length 24) (char= (char text 23) #\Z))
                     (and (= length 29) (or (string= "+00:00" text :start2 23)
                                            (string= "-00:00" text :start2 23))))
                 (loop for expected across "dddd-dd-ddTdd:dd:dd.ddd"
                       for actual across text
                       always (if (char= expected #\d)
                                  (cql-digit-p actual)
                                  (char= expected actual))))
      (cql-fail node "Expected a UTC DateTime with milliseconds, such as @2026-01-01T00:00:00.000Z"))
    (let ((parts (loop for (start end) in '((0 4) (5 7) (8 10) (11 13) (14 16) (17 19) (20 23))
                       collect (parse-integer text :start start :end end))))
      (values
       (apply #'cql-object
              "type" "DateTime" "timezoneOffset" (cql-literal "Decimal" "0.0")
              (loop for name in '("year" "month" "day" "hour" "minute" "second" "millisecond")
                    for part in parts
                    collect name
                    collect (cql-literal "Integer" (format nil "~D" part))))
       (handler-case (apply #'instant-ms parts)
         (error () (cql-fail node "Invalid date or time, or year before 1900")))))))

(defun cql-interval (node)
  (let ((low (cql-left node)) (high (cql-right node)))
    (dolist (bound (list low high))
      (unless (cql-kind-p bound :datetime)
        (cql-fail bound "Interval bounds must be DateTime literals")))
    (multiple-value-bind (low-elm low-instant) (cql-datetime low)
      (multiple-value-bind (high-elm high-instant) (cql-datetime high)
        (when (> low-instant high-instant)
          (cql-fail node "Interval starts after it ends"))
        (cql-object "type" "Interval" "lowClosed" 'yason:true "highClosed" 'yason:true
                    "low" low-elm "high" high-elm)))))

;; (source type, property, result type)
(defparameter +cql-properties+
  '((:observation "effective" :effective) (:observation "value" :value)
    (:fhir-datetime "value" :datetime)
    (:quantity "value" :fhir-decimal) (:quantity "system" :fhir-uri) (:quantity "code" :fhir-code)
    (:fhir-decimal "value" :decimal) (:fhir-uri "value" :string) (:fhir-code "value" :string)))

(defun cql-element (node alias)
  "Compile a property path that starts at ALIAS. Return its ELM and type."
  (cql-count-nodes node 1)
  (case (cql-node-kind node)
    (:name
     (unless (equal (cql-node-value node) alias)
       (cql-fail node "Expected a property of alias ~A, found ~A"
                 (cql-quote alias) (cql-quote (cql-node-value node))))
     (values nil :observation))
    (:property
     (multiple-value-bind (source type) (cql-element (cql-left node) alias)
       (let* ((name (cql-node-value node))
              (entry (find-if (lambda (entry) (and (eq (first entry) type)
                                                   (string= (second entry) name)))
                              +cql-properties+)))
         (cond (entry)
               ((member type '(:effective :value))
                (cql-fail node "Cast ~A before reading ~A, as in (~A.~A as FHIR.~A).value"
                          (if (eq type :value) "value" "effective") (cql-quote name) alias
                          (if (eq type :value) "value" "effective")
                          (if (eq type :value) "Quantity" "dateTime")))
               (t (cql-fail node "Unknown or unsupported property ~A" (cql-quote name))))
         (values (if source
                     (cql-object "type" "Property" "path" name "source" source)
                     (cql-object "type" "Property" "path" name "scope" alias))
                 (third entry)))))
    (:as
     (multiple-value-bind (operand type) (cql-element (cql-left node) alias)
       (destructuring-bind (model target) (cql-node-value node)
         (unless (string= (cql-token-text model) "FHIR")
           (cql-fail model "Unknown data model ~A" (cql-describe model)))
         (let* ((name (cql-token-text target))
                (result (cond ((and (eq type :effective) (string= name "dateTime")) :fhir-datetime)
                              ((and (eq type :value) (string= name "Quantity")) :quantity)
                              (t (cql-fail target "Unsupported cast to FHIR type ~A"
                                           (cql-quote name))))))
           (values (cql-object "type" "As" "strict" 'yason:false "operand" operand
                               "asTypeSpecifier"
                               (cql-object "type" "NamedTypeSpecifier"
                                           "name" (format nil "{~A}~A" +fhir-uri+ name)))
                   result)))))
    (t (cql-fail node "Expected a property of alias ~A" (cql-quote alias)))))

(defun cql-expect-type (node actual expected)
  (unless (eq actual expected)
    (cql-fail node "Expected ~A, found ~A" (cql-type-name expected) (cql-type-name actual))))

(defun cql-integer (node)
  (unless (cql-kind-p node :integer)
    (cql-fail node "Expected a nonnegative Integer literal"))
  (let ((text (string-left-trim "0" (cql-node-value node))))
    ;; Check the length first. Parsing a huge number takes quadratic time.
    (when (or (> (length text) 10)
              (and (plusp (length text)) (> (parse-integer text) 2147483647)))
      (cql-fail node "Integer is greater than 2147483647"))
    (cql-literal "Integer" (if (zerop (length text)) "0" text))))

(defun cql-decimal (node)
  "Decimal literals keep their text. CQL converts an Integer implicitly."
  (unless (cql-kind-p node :decimal :integer)
    (cql-fail node "Expected a nonnegative Decimal literal"))
  (let ((text (if (cql-kind-p node :integer)
                  (progn (cql-integer node) (format nil "~A.0" (cql-node-value node)))
                  (cql-node-value node))))
    (handler-case (decimal-value text)
      (error () (cql-fail node "Decimal literals support up to 14 digits, with up to 8 after the point")))
    (cql-literal "Decimal" text)))

(defun cql-filter (node alias)
  "Compile a Boolean condition on one Observation."
  (cql-count-nodes node 1)
  (let ((left (cql-left node)) (right (cql-right node)))
    (flet ((element (expected)
             (multiple-value-bind (elm type) (cql-element left alias)
               (cql-expect-type left type expected)
               elm)))
      (case (cql-node-kind node)
        (:and (cql-binary "And" (cql-filter left alias) (cql-filter right alias)))
        (:in
         (unless (cql-kind-p right :interval)
           (cql-fail right "Expected Interval[start, end]"))
         (cql-binary "In" (element :datetime) (cql-interval right)))
        (:equal
         (unless (cql-kind-p right :string)
           (cql-fail right "Expected a String literal"))
         (when (zerop (length (cql-node-value right)))
           (cql-fail right "Comparison with an empty string is not supported"))
         (cql-binary "Equal" (element :string) (cql-literal "String" (cql-node-value right))))
        (:at-least
         (cql-binary "GreaterOrEqual" (element :decimal) (cql-decimal right)))
        (t (cql-fail node "Expected a date, quantity or 'and' condition on alias ~A"
                     (cql-quote alias)))))))

(defun cql-retrieve (node coded)
  "Compile a retrieve. CODED requires a code filter. Return ELM and resource type."
  (cql-count-nodes node 1)
  (unless (cql-kind-p node :retrieve)
    (cql-fail node "Expected a retrieve such as [Observation: Code '...' from LOINC]"))
  (destructuring-bind (resource code system display) (cql-node-value node)
    (let ((type (cql-token-text resource)))
      (unless (member type '("Observation" "Condition") :test #'string=)
        (cql-fail resource "Unsupported resource type ~A, expected Observation or Condition"
                  (cql-describe resource)))
      (when (and coded (not code))
        (cql-fail node "Add a code filter to [~A]~:[~;, or use Count([Observation]) >= 1~]"
                  type (string= type "Observation")))
      (let ((elm (cql-object "type" "Retrieve" "dataType" (format nil "{~A}~A" +fhir-uri+ type)
                             "templateId" (format nil "~A/StructureDefinition/~A" +fhir-uri+ type)
                             "include" #() "codeFilter" #() "dateFilter" #() "otherFilter" #())))
        (when code
          (unless (assoc (cql-token-text system) (cql-library-systems *cql-library*)
                         :test #'string=)
            (cql-fail system "Unknown code system ~A" (cql-describe system)))
          (let ((selector (cql-object "type" "Code" "code" code
                                      "system" (cql-object "name" (cql-token-text system)))))
            (when display (setf (gethash "display" selector) display))
            (setf (gethash "codeProperty" elm) "code"
                  (gethash "codeComparator" elm) "~"
                  (gethash "codes" elm) (cql-object "type" "ToList" "operand" selector))))
        (values (cql-locate elm node) type)))))

(defun cql-source (node coded)
  "Compile the list operand of exists or Count. Return ELM and resource type."
  (if (not (cql-kind-p node :query))
      (cql-retrieve node coded)
      (let ((alias (cql-node-value node)))
        (cql-count-nodes node 1)
        (multiple-value-bind (source type) (cql-retrieve (cql-left node) t)
          (unless (string= type "Observation")
            (cql-fail node "Only Observation supports where"))
          (values (cql-locate
                   (cql-object "type" "Query"
                               "source" (vector (cql-object "alias" alias "expression" source))
                               "let" #() "relationship" #()
                               "where" (cql-filter (cql-right node) alias))
                   node)
                  type)))))

(defun cql-reference (node)
  (let* ((name (cql-node-value node))
         (definition (find name (cql-library-definitions *cql-library*)
                           :key #'cql-definition-name :test #'string=)))
    (unless definition
      (cql-fail node (if (gethash name (cql-library-names *cql-library*))
                         "~A is not an expression definition"
                         "Unknown name ~A")
                (cql-quote name)))
    (when (eq (cql-definition-state definition) :active)
      (cql-fail node "Circular reference to ~A" (cql-quote name)))
    (cql-compile-definition definition)
    (cql-count-nodes node (cql-definition-size definition))
    (values (cql-object "type" "ExpressionRef" "name" name) (cql-definition-type definition))))

(defun cql-operand (node elm actual expected)
  "Give ELM the type an operator expects. CQL converts an untyped null implicitly."
  (cond ((eq actual :null)
         (cql-count-nodes node 1)
         (cql-object "type" "As" "operand" elm
                     "asType" (format nil "{urn:hl7-org:elm-types:r1}~A" (cql-type-name expected))))
        (t (cql-expect-type node actual expected)
           elm)))

(defun cql-boolean-operand (node)
  (multiple-value-bind (elm type) (cql-expression node)
    (cql-operand node elm type :boolean)))

(defun cql-negate (node elm)
  "Negate ELM for != and is not null, as CQFramework does. Both share the locator of NODE."
  (cql-count-nodes node 1)
  (cql-unary "Not" (cql-locate elm node)))

(defun cql-comparison (node)
  (let ((left (cql-left node)) (right (cql-right node)))
    (multiple-value-bind (left-elm left-type) (cql-expression left)
      (multiple-value-bind (right-elm right-type) (cql-expression right)
        (when (and (eq left-type :null) (eq right-type :null))
          (cql-fail node "Comparison of null with null is ambiguous. Use is null"))
        (let* ((type (cond ((not (cql-kind-p node :equal :not-equal)) :integer)
                           ((eq left-type :null) right-type)
                           (t left-type)))
               (elm (cql-binary (ecase (cql-node-kind node)
                                  ((:equal :not-equal) "Equal")
                                  (:less "Less") (:at-most "LessOrEqual")
                                  (:greater "Greater") (:at-least "GreaterOrEqual"))
                                (cql-operand left left-elm left-type type)
                                (cql-operand right right-elm right-type type))))
          (if (cql-kind-p node :not-equal) (cql-negate node elm) elm))))))

(defun cql-patient-node (node)
  "Compile a patient-level expression without its locator. Return ELM and type."
  (let ((left (cql-left node)) (right (cql-right node)))
    (ecase (cql-node-kind node)
      (:null (values (cql-object "type" "Null") :null))
      (:boolean (values (cql-literal "Boolean" (cql-node-value node)) :boolean))
      (:integer (values (cql-integer node) :integer))
      (:name (cql-reference node))
      (:and (values (cql-binary "And" (cql-boolean-operand left) (cql-boolean-operand right))
                    :boolean))
      (:or (values (cql-binary "Or" (cql-boolean-operand left) (cql-boolean-operand right))
                   :boolean))
      (:not (values (cql-unary "Not" (cql-boolean-operand left)) :boolean))
      ((:is-null :is-not-null)
       (let ((elm (cql-unary "IsNull" (values (cql-expression left)))))
         (values (if (cql-kind-p node :is-null) elm (cql-negate node elm)) :boolean)))
      ((:equal :not-equal :less :at-most :greater :at-least)
       (values (cql-comparison node) :boolean))
      (:exists (values (cql-unary "Exists" (values (cql-source left t))) :boolean))
      (:count
       (multiple-value-bind (source type) (cql-source left nil)
         (unless (string= type "Observation")
           (cql-fail left "Only Observation counts are supported"))
         (values (cql-object "type" "Count" "source" source) :integer)))
      ((:retrieve :query)
       (cql-fail node "A list of resources is not a supported result. Use exists or Count"))
      ((:property :as) (cql-fail node "Properties are supported only in a where clause"))
      (:in (cql-fail node "Interval conditions are supported only in a where clause"))
      ((:string :decimal :datetime :interval)
       (cql-fail node "Unsupported patient-level expression. Use an Integer literal, true, false, null, exists, Count or a definition name")))))

(defun cql-expression (node)
  "Compile a patient-level expression with its locator. Return ELM and type."
  ;; Each literal belongs to one counted operator, reference or definition.
  (unless (cql-kind-p node :null :boolean :integer)
    (cql-count-nodes node 1))
  (multiple-value-bind (elm type) (cql-patient-node node)
    (values (cql-locate elm node) type)))

(defun cql-compile-definition (definition)
  (when (eq (cql-definition-state definition) :new)
    (setf (cql-definition-state definition) :active)
    (let ((*cql-size* 0))
      (multiple-value-bind (elm type) (cql-expression (cql-definition-node definition))
        (setf (cql-definition-elm definition) elm
              (cql-definition-type definition) type
              (cql-definition-size definition) *cql-size*
              (cql-definition-state definition) :done)))))

(defun cql-section (definitions)
  (cql-object "def" (coerce definitions 'vector)))

(defun cql-library-elm (library)
  (let* ((*cql-library* library)
         (identifier (cql-object "id" (cql-library-name library)))
         (patient (cql-object "type" "Retrieve" "dataType" (format nil "{~A}Patient" +fhir-uri+)
                              "templateId" (format nil "~A/StructureDefinition/Patient" +fhir-uri+)
                              "include" #() "codeFilter" #() "dateFilter" #() "otherFilter" #()))
         (elm (cql-object
               "annotation" (vector (cql-object "type" "CqlToElmInfo"
                                                "translatorVersion" "CQLbase"
                                                "translatorOptions" ""
                                                "signatureLevel" "None"))
               "identifier" identifier
               "schemaIdentifier" (cql-object "id" "urn:hl7-org:elm" "version" "r1")
               "usings" (cql-section
                         (list (cql-object "localIdentifier" "System"
                                           "uri" "urn:hl7-org:elm-types:r1")
                               (cql-object "localIdentifier" "FHIR" "uri" +fhir-uri+
                                           "version" +fhir-version+)))
               "contexts" (cql-section (list (cql-object "name" "Patient"))))))
    (when (cql-library-version library)
      (setf (gethash "version" identifier) (cql-library-version library)))
    (when (cql-library-include library)
      (setf (gethash "includes" elm)
            (cql-section (list (cql-object "localIdentifier" (cql-library-include library)
                                           "path" "FHIRHelpers" "version" +fhir-version+)))))
    (when (cql-library-systems library)
      (setf (gethash "codeSystems" elm)
            (cql-section (loop for (name uri) in (cql-library-systems library)
                               collect (cql-object "name" name "id" uri "accessLevel" "Public")))))
    (mapc #'cql-compile-definition (cql-library-definitions library))
    (setf (gethash "statements" elm)
          (cql-section
           (cons (cql-object "name" "Patient" "context" "Patient"
                             "expression" (cql-object "type" "SingletonFrom" "operand" patient))
                 (loop for definition in (cql-library-definitions library)
                       collect (cql-object "name" (cql-definition-name definition)
                                           "context" "Patient" "accessLevel" "Public"
                                           "expression" (cql-definition-elm definition))))))
    (cql-object "library" elm)))

(defun compile-indexed-cql (source)
  "Translate a CQL library in the string SOURCE to an ELM document.
The result suits RESOLVE-PLAN and YASON:ENCODE. Signal CQL-ERROR for source that
is invalid, too large or outside the supported subset."
  (unless (stringp source)
    (cql-fail-at 1 1 "CQL source must be a string"))
  (when (> (length source) +cql-max-characters+)
    (cql-fail-at 1 1 "Source has more than ~D characters" +cql-max-characters+))
  (let ((*cql-tokens* (cql-tokenize source)) (*cql-position* 0) (*cql-depth* 0))
    (cql-library-elm (cql-parse-library))))
