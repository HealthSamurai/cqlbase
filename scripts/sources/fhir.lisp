;;;; Spool the resources of paginated FHIR R4 searches as NDJSON, one file per type.
;;;;
;;;; sbcl --script scripts/sources/fhir.lisp OUTPUT BASE_URL [--page-size N] [--types A,B]

(require :asdf)
(require :sb-posix)
;; A first import may compile dependencies. Keep stdout for the CLI's JSON.
(let ((*standard-output* *error-output*))
  (asdf:load-system :yason))
;; Only the strict JSON reader is needed. Compiling all of src/ would take seconds.
(dolist (file '("package" "json"))
  (load (merge-pathnames (format nil "../../src/~A.lisp" file) *load-truename*)))

(in-package #:cqlbase)

(defparameter *credential* "CQLBASE_FHIR_AUTHORIZATION")
(defparameter *max-page-octets* (* 64 1024 1024))
(defparameter *timeout* 60 "Seconds to connect, and seconds without any data.")

(define-condition source-error (error)
  ((message :initarg :message :reader source-error-message))
  (:report (lambda (cause stream) (write-string (source-error-message cause) stream)))
  (:documentation "An expected failure. Never quote source content or credentials."))

(defun source-error (control &rest arguments)
  (error 'source-error :message (apply #'format nil control arguments)))

;;; URLs

(defstruct url scheme host port (path "") query)

(defun origin (url)
  (list (url-scheme url) (url-host url) (url-port url)))

(defun url-text (url)
  "Build the request from checked parts, so curl cannot read another host in it."
  (format nil "~A://~:[~A~;[~A]~]:~D~A~@[?~A~]" (url-scheme url)
          (find #\: (url-host url)) (url-host url) (url-port url) (url-path url) (url-query url)))

(defun graphic-ascii-p (char) (char< #\Space char (code-char 127)))

(defun split-at (char text)
  "Return TEXT before the first CHAR, and the rest after it or NIL."
  (let ((at (position char text)))
    (if at (values (subseq text 0 at) (subseq text (1+ at))) text)))

(defun link-scheme (text)
  "The lowercase scheme of an absolute URL, or NIL for a relative reference."
  (let ((colon (position #\: text)))
    (and colon (plusp colon) (alpha-char-p (char text 0))
         (every (lambda (c) (or (alphanumericp c) (find c "+.-"))) (subseq text 0 colon))
         (string-downcase (subseq text 0 colon)))))

(defun parse-url (text)
  "Split an http(s) URL without user information."
  (unless (and (plusp (length text)) (every #'graphic-ascii-p text) (not (find #\\ text)))
    (source-error "the URL contains unsupported characters"))
  (flet ((unusable () (source-error "expected an http or https URL")))
    (let* ((scheme (link-scheme text))
           (default (cond ((equal scheme "http") 80) ((equal scheme "https") 443) (t (unusable))))
           (rest (split-at #\# (subseq text (1+ (length scheme))))))
      (unless (uiop:string-prefix-p "//" rest) (source-error "the URL has no host"))
      (let* ((end (or (position-if (lambda (c) (find c "/?")) rest :start 2) (length rest)))
             (authority (subseq rest 2 end))
             (user (position #\@ authority :from-end t))
             (address (subseq authority (if user (1+ user) 0)))
             (bracket (and (uiop:string-prefix-p "[" address)
                           (or (position #\] address) (unusable))))
             (colon (position #\: address :start (or bracket 0)))
             (host (if bracket (subseq address 1 bracket) (subseq address 0 colon)))
             (port (and colon (< (1+ colon) (length address)) (subseq address (1+ colon)))))
        (when (or (and bracket (/= (1+ bracket) (or colon (length address))))
                  (and port (not (and (every #'digit-char-p port)
                                      (<= 1 (parse-integer port) 65535)))))
          (unusable))
        (when (zerop (length host)) (source-error "the URL has no host"))
        (when user
          (source-error "the URL contains user information. Pass credentials in ~A" *credential*))
        ;; curl decodes percent escapes in a host. Refuse anything but plain names.
        (unless (every (lambda (c) (if bracket
                                       (or (digit-char-p c 16) (find c ":."))
                                       (or (alphanumericp c) (find c "-._"))))
                       host)
          (unusable))
        (multiple-value-bind (path query) (split-at #\? (subseq rest end))
          (make-url :scheme scheme :host (string-downcase host)
                    :port (if port (parse-integer port) default)
                    :path path :query (and (plusp (length query)) query)))))))

(defun loopback-p (host)
  (let ((parts (uiop:split-string host :separator ".")))
    (or (equal host "localhost")
        (and (find #\: host)
             ;; Accept the spellings of ::1, such as 0:0:0:0:0:0:0:1.
             (every (lambda (c) (find c "0:1")) host)
             (char= #\1 (char host (1- (length host))))
             (= 1 (count #\1 host))
             (or (search "::" host) (= 7 (count #\: host))))
        (and (= 4 (length parts)) (equal "127" (first parts))
             (every (lambda (part)
                      (and (<= 1 (length part) 3) (every #'digit-char-p part)
                           (<= (parse-integer part) 255)
                           ;; A leading zero can mean octal to the resolver.
                           (or (= 1 (length part)) (char/= #\0 (char part 0)))))
                    parts)))))

(defun merge-path (base path)
  "Resolve a nonempty PATH against the BASE path, removing dot segments."
  (let ((segments (uiop:split-string path :separator "/")) (result nil))
    (unless (char= #\/ (char path 0))
      (setf segments (append (butlast (uiop:split-string base :separator "/")) segments)))
    (dolist (segment segments)
      (cond ((equal segment "..") (pop result))
            ((equal segment "."))
            (t (push segment result))))
    (when (member (car (last segments)) '("." "..") :test #'equal) (push "" result))
    (let ((joined (format nil "~{~A~^/~}" (reverse result))))
      (if (uiop:string-prefix-p "/" joined) joined (concatenate 'string "/" joined)))))

(defun resolve-link (current link)
  (if (or (link-scheme link) (uiop:string-prefix-p "//" link))
      (parse-url (if (link-scheme link)
                     link
                     (concatenate 'string (url-scheme current) ":" link)))
      (let ((next (copy-url current)))
        (unless (and (every #'graphic-ascii-p link) (not (find #\\ link)))
          (source-error "the URL contains unsupported characters"))
        (multiple-value-bind (path query) (split-at #\? (split-at #\# link))
          (when (plusp (length path))
            (setf (url-path next) (merge-path (url-path current) path) (url-query next) nil))
          (when (plusp (length query)) (setf (url-query next) query)))
        next)))

(defun follow (current link)
  "Resolve a page link. It must stay on the origin of CURRENT."
  (let ((next (handler-case (resolve-link current link)
                (source-error ()
                  (source-error "the next link is not a usable http or https URL")))))
    (unless (equal (origin next) (origin current))
      (source-error "refusing a next link to a different origin. ~
                     Check the base URL configured on the server"))
    next))

;;; HTTP through libcurl. It runs in this process, so the credential never
;;; appears in the arguments or environment of another one.

(defconstant +curl-ok+ 0)
(defconstant +curl-partial-file+ 18)
(defconstant +curl-timed-out+ 28)

(defvar *status* nil "The status of the response being received.")
(defvar *in-body* nil)
(defvar *compressed* nil)
(defvar *chunks* nil)
(defvar *received* 0)

(handler-case (sb-alien:load-shared-object "libcurl.so.4")
  (error ()
    (format *error-output* "cqlbase: import-fhir needs the system library libcurl.so.4~%")
    (sb-ext:exit :code 1 :abort t)))

(sb-alien:define-alien-routine "curl_easy_init" sb-sys:system-area-pointer)
(sb-alien:define-alien-routine "curl_easy_perform" sb-alien:int (curl sb-sys:system-area-pointer))
(sb-alien:define-alien-routine "curl_easy_strerror" sb-alien:c-string (code sb-alien:int))
(sb-alien:define-alien-routine "curl_slist_append" sb-sys:system-area-pointer
  (list sb-sys:system-area-pointer) (text sb-alien:c-string))

(defun set-option (curl option value)
  "Set an integer, string or pointer option. curl copies strings."
  (macrolet ((set-as (type)
               `(sb-alien:alien-funcall
                 (sb-alien:extern-alien "curl_easy_setopt"
                                        (function sb-alien:int sb-sys:system-area-pointer
                                                  sb-alien:int ,type))
                 curl option value)))
    (unless (= +curl-ok+ (etypecase value
                           (integer (set-as sb-alien:long))
                           (string (set-as sb-alien:c-string))
                           (sb-sys:system-area-pointer (set-as sb-sys:system-area-pointer))))
      (source-error "libcurl does not support option ~D" option))))

(defun copy-octets (data size)
  (declare (type sb-sys:system-area-pointer data) (type (unsigned-byte 32) size)
           (optimize (speed 2)))
  (let ((octets (make-array size :element-type '(unsigned-byte 8))))
    (dotimes (i size octets)
      (setf (aref octets i) (sb-sys:sap-ref-8 data i)))))

(defun receive-header (line)
  "Return false to stop before the body of a response that will be refused."
  (cond (*in-body* t)                   ; a trailer
        ((uiop:string-prefix-p "HTTP/" line)
         (let ((space (position #\Space line)))
           (setf *compressed* nil
                 *status* (and space (parse-integer line :start space :junk-allowed t)))
           t))
        ((zerop (length line))
         (or (and *status* (< *status* 200)) ; an interim response
             (progn (setf *in-body* t)
                    (and (eql *status* 200) (not *compressed*)))))
        (t (multiple-value-bind (name value) (split-at #\: line)
             (when (and (string-equal name "Content-Encoding")
                        (not (equal "identity" (string-trim '(#\Space #\Tab) value))))
               (setf *compressed* t)))
           t)))

;; curl stops the transfer when a callback returns another size than it was given.
(sb-alien:define-alien-callable on-header sb-alien:unsigned-long
    ((data sb-sys:system-area-pointer) (unit sb-alien:unsigned-long)
     (count sb-alien:unsigned-long) (context sb-sys:system-area-pointer))
  (declare (ignore context))
  (let ((size (* unit count)))
    (if (receive-header (string-right-trim '(#\Return #\Newline)
                                           (map 'string #'code-char (copy-octets data size))))
        size
        (1+ size))))

(sb-alien:define-alien-callable on-body sb-alien:unsigned-long
    ((data sb-sys:system-area-pointer) (unit sb-alien:unsigned-long)
     (count sb-alien:unsigned-long) (context sb-sys:system-area-pointer))
  (declare (ignore context))
  (let ((size (* unit count)))
    (cond ((> (incf *received* size) *max-page-octets*) (1+ size))
          (t (push (copy-octets data size) *chunks*) size))))

(defun environment (name)
  (let ((value (sb-posix:getenv name)))
    (and value (plusp (length value)) value)))

(defun open-client (base credential)
  "Return a curl handle that can only make plain GET requests, after checking CREDENTIAL."
  (let ((curl (curl-easy-init)) (headers (sb-sys:int-sap 0)))
    (when credential
      (unless (and (plusp (length credential))
                   (every (lambda (c) (or (char= c #\Space) (graphic-ascii-p c))) credential)
                   (notany (lambda (word) (equal word ""))
                           (uiop:split-string credential :separator " ")))
        (source-error "~A must be one Authorization header value" *credential*))
      (unless (or (equal "https" (url-scheme base)) (loopback-p (url-host base)))
        (source-error "refusing to send credentials over plain HTTP. Use https")))
    (when (zerop (sb-sys:sap-int curl)) (source-error "cannot initialize libcurl"))
    (dolist (header (list* "Accept: application/fhir+json" "User-Agent: cqlbase"
                           "Accept-Encoding: identity"
                           (and credential (list (format nil "Authorization: ~A" credential)))))
      (setf headers (curl-slist-append headers header)))
    (loop for (option value) in
          `((10023 ,headers)            ; HTTPHEADER
            (10004 "")                  ; PROXY: none, even from the environment
            (52 0)                      ; FOLLOWLOCATION
            (181 3)                     ; PROTOCOLS: http and https
            (84 2)                      ; HTTP_VERSION: 1.1
            (32 6)                      ; SSLVERSION: at least TLS 1.2
            (64 1) (81 2)               ; SSL_VERIFYPEER and SSL_VERIFYHOST
            (234 1)                     ; PATH_AS_IS
            (99 1)                      ; NOSIGNAL
            (78 ,*timeout*)             ; CONNECTTIMEOUT
            (19 1) (20 ,*timeout*)      ; LOW_SPEED_LIMIT and LOW_SPEED_TIME
            (20079 ,(sb-alien:alien-sap (sb-alien:alien-callable-function 'on-header)))
            (20011 ,(sb-alien:alien-sap (sb-alien:alien-callable-function 'on-body))))
          do (set-option curl option value))
    ;; Private certificate authorities use the variables that OpenSSL defines.
    (let ((file (environment "SSL_CERT_FILE")) (directory (environment "SSL_CERT_DIR")))
      (when file (set-option curl 10065 file))
      (when directory (set-option curl 10097 directory)))
    curl))

(defun get-page (curl url)
  (setf *status* nil *in-body* nil *compressed* nil *chunks* nil *received* 0)
  (set-option curl 10002 url)
  (let ((code (sb-int:with-float-traps-masked (:inexact :invalid :divide-by-zero :overflow)
                (curl-easy-perform curl))))
    ;; The headers decide first. A refused response is stopped before its body.
    (when *in-body*
      (cond ((member *status* '(301 302 303 307 308))
             (source-error "refusing HTTP ~D redirect. Use the final base URL" *status*))
            ((null *status*) (source-error "invalid HTTP response"))
            ((/= 200 *status*)
             (source-error "HTTP ~D~:[~;, expected 200~]~:[~;. Check ~A~]" *status*
                           (< *status* 300) (member *status* '(401 403)) *credential*))
            (*compressed* (source-error "unexpected compressed response"))
            ((> *received* *max-page-octets*)
             (source-error "the page exceeds 64 MiB. Use a smaller --page-size"))))
    (cond ((= code +curl-partial-file+) (source-error "incomplete HTTP response"))
          ((member code '(1 8 52)) (source-error "invalid HTTP response"))
          ((= code +curl-timed-out+) (source-error "request failed (timed out)"))
          ((/= code +curl-ok+) (source-error "request failed (~A)" (curl-easy-strerror code))))
    (let ((page (make-array *received* :element-type '(unsigned-byte 8))) (end *received*))
      (loop while *chunks*
            do (let ((chunk (pop *chunks*)))
                 (decf end (length chunk))
                 (replace page chunk :start1 end)))
      page)))

;;; Bundles

(defun json-problem (cause position text)
  "Describe a PARSE-JSON error at POSITION of the page TEXT without the arguments
of CAUSE, which can quote it."
  (let ((control (second (simple-condition-format-arguments cause))))
    (flet ((at (word)
             (let ((end (+ position (length word))))
               (and (<= end (length text)) (string= word text :start2 position :end2 end)))))
      (cond ((and (stringp control) (uiop:string-prefix-p "duplicate key" control))
             "duplicate key in a JSON object")
            ((or (at "NaN") (at "Infinity")) "NaN and Infinity are not JSON")
            (t (let ((newline (position #\Newline text :end position :from-end t)))
                 (format nil "malformed JSON at line ~D column ~D"
                         (1+ (count #\Newline text :end position))
                         (- position (or newline -1)))))))))

(defun read-json (source span-key text locate)
  "Parse SOURCE, a part of the page TEXT. LOCATE maps its positions to the page."
  (handler-case (parse-json source span-key)
    (simple-error (cause)
      (let ((position (first (simple-condition-format-arguments cause))))
        (source-error "~A" (if (integerp position)
                               (json-problem cause (min (length text)
                                                        (funcall locate (1- position)))
                                             text)
                               "malformed JSON"))))))

(defun decode-page (octets)
  "Decode strict UTF-8 in blocks, so that a large page needs only one copy of the text."
  (declare (type (simple-array (unsigned-byte 8) (*)) octets))
  (flet ((continuation-p (octet) (= #x80 (logand #xC0 octet))))
    (let ((text (make-string (count-if-not #'continuation-p octets))) (filled 0) (start 0))
      (handler-case
          (loop while (< start (length octets)) do
            (let ((end (min (length octets) (+ start 65536))))
              (loop while (and (< start end (length octets)) (continuation-p (aref octets end)))
                    do (decf end))
              (when (= start end) (error "No character starts here"))
              (let ((block (sb-ext:octets-to-string octets :external-format :utf-8
                                                           :start start :end end)))
                (replace text block :start1 filled)
                (incf filled (length block))
                (setf start end))))
        (error () (source-error "malformed JSON")))
      (unless (= filled (length text)) (source-error "malformed JSON"))
      text)))

(defstruct cut
  "An object removed from the page, and the position of the {} in its place."
  start end position)

(defun cut-objects (text)
  "Replace each object in an array of the outermost object by {}. Return the
remaining text and the cuts. The page is valid JSON exactly when the remaining text
and every removed object are, so a large page needs no tree of all its resources."
  (declare (type json-text text) (optimize (speed 2)))
  (let ((cuts nil) (depth 0) (quoted nil) (array nil) (start 0) (copied 0) (position 0)
        (end (length text)))
    (declare (type fixnum depth start copied position end))
    (values
     (coerce
      (with-output-to-string (out)
        (flet ((copy (to)
                 (write-string text out :start copied :end to)
                 (incf position (- to copied))
                 (setf copied to)))
          (loop for i of-type fixnum from 0
                while (< i end)
                for char = (schar text i)
                do (if quoted
                       (case char (#\\ (incf i)) (#\" (setf quoted nil)))
                       (case char
                         (#\" (setf quoted t))
                         ((#\{ #\[)
                          (incf depth)
                          (case depth
                            (2 (setf array (char= char #\[)))
                            (3 (when array
                                 (setf start (if (char= char #\{) i -1))))))
                         ((#\} #\])
                          (when (and (= depth 3) array (>= start 0))
                            (copy start)
                            (write-string "{}" out)
                            (push (make-cut :start start :end (1+ i) :position position) cuts)
                            (incf position 2)
                            (setf copied (1+ i)))
                          (decf depth)))))
          (copy end)))
      'json-text)
     (nreverse cuts))))

(defun require-bundle (condition control &rest arguments)
  (unless condition
    (source-error "malformed search Bundle: ~?" control arguments)))

(defun member-value (object name &optional default)
  (let ((member (json-member object name))) (if member (cdr member) default)))

(defun outcome-p (resource search)
  "True for an informational OperationOutcome. Errors stop the import."
  (when (and (equal "OperationOutcome" (member-value resource "resourceType"))
             (equal "outcome" (member-value search "mode")))
    (let ((issues (member-value resource "issue")))
      (require-bundle (and (simple-vector-p issues) (plusp (length issues))
                           (every #'listp issues))
                      "an OperationOutcome has no issues")
      (unless (every (lambda (issue)
                       (member (member-value issue "severity") '("warning" "information")
                               :test #'equal))
                     issues)
        (source-error "the server reported an error in the search results"))
      t)))

(defun spool-entry (entry source span type output)
  "Write the matching resource at SPAN of SOURCE, or return NIL for an outcome. The
copy keeps the digits of every number and the escapes of every string."
  (require-bundle (and (json-member entry "resource") (listp (member-value entry "resource")))
                  "an entry has no resource")
  (let ((resource (member-value entry "resource")) (search (member-value entry "search")))
    (require-bundle (listp search) "entry.search is not an object")
    (unless (outcome-p resource search)
      (require-bundle (and (equal "match" (member-value search "mode" "match"))
                           (equal type (member-value resource "resourceType")))
                      "an entry is not a matching ~A" type)
      (write-line (compact-json source (car span) (cdr span)) output))))

(defun next-link (link)
  "The URL of a next link, or NIL for another relation."
  (require-bundle (and (stringp (member-value link "relation"))
                       (stringp (member-value link "url")))
                  "a link has no relation or url")
  (and (equal "next" (member-value link "relation")) (member-value link "url")))

(defun read-bundle (text type output)
  "Spool the matches. Return their number, the stated total, the next link and
the number of informational outcomes."
  (multiple-value-bind (shell cuts) (cut-objects text)
    (labels ((locate (position)
               (loop with shift = 0
                     for cut in cuts
                     while (>= position (+ 2 (cut-position cut)))
                     do (setf shift (- (cut-end cut) (cut-position cut) 2))
                     finally (return (+ position shift))))
             (array-span (key)
               (nth-value 1 (read-json shell key text #'locate)))
             (within (cut span)
               (and span (< (car span) (cut-position cut) (cdr span)))))
      (let* ((bundle (read-json shell nil text #'locate))
             (entries (member-value bundle "entry" #())) (links (member-value bundle "link" #()))
             (total (member-value bundle "total" :null))
             (count 0) (outcomes 0) (pages nil))
        (require-bundle (and (listp bundle) (equal "Bundle" (member-value bundle "resourceType")))
                        "the response is not a Bundle")
        (require-bundle (equal "searchset" (member-value bundle "type")) "type is not searchset")
        (require-bundle (simple-vector-p entries) "entry is not an array")
        (require-bundle (simple-vector-p links) "link is not an array")
        ;; Objects were cut, so anything but {} is another type of value.
        (require-bundle (every #'null entries) "an entry has no resource")
        (require-bundle (every #'null links) "a link has no relation or url")
        (require-bundle (or (eq total :null) (typep total '(integer 0 999999999999999999)))
                        "total is not a non-negative integer")
        (let ((entry-span (array-span "entry")) (link-span (array-span "link")))
          (dolist (cut cuts)
            (let ((source (subseq text (cut-start cut) (cut-end cut))))
              (multiple-value-bind (object span)
                  (read-json source "resource" text (lambda (at) (+ at (cut-start cut))))
                (cond ((within cut entry-span)
                       (if (spool-entry object source span type output)
                           (incf count)
                           (incf outcomes)))
                      ((within cut link-span)
                       (let ((url (next-link object))) (when url (push url pages)))))))))
        (require-bundle (<= (length pages) 1) "more than one next link")
        (values count (if (eq total :null) nil total) (first pages) outcomes)))))

;;; Searches

(defun note (control &rest arguments)
  (format *error-output* "~?~%" control arguments))

(defun search-type (curl base type page-size output)
  (let ((url (copy-url base)) (visited (make-hash-table :test 'equal))
        (total nil) (count 0) (outcomes 0))
    (setf (url-path url) (format nil "~A/~A" (url-path base) type)
          (url-query url) (format nil "_count=~D&_sort=_id&_total=accurate" page-size))
    (loop while url do
      (let ((page (1+ (hash-table-count visited))) (text (url-text url)))
        (handler-case
            (progn
              (when (gethash text visited) (source-error "the next links form a loop"))
              (setf (gethash text visited) t)
              (multiple-value-bind (found stated link notes)
                  (read-bundle (decode-page (get-page curl text)) type output)
                (when (and total stated (/= total stated))
                  (source-error "the total changed between pages. ~
                                 Retry while the server is not being updated"))
                (setf total (or total stated)
                      url (and link (follow url link)))
                (incf count found)
                (incf outcomes notes)))
          (source-error (cause)
            (source-error "~A search, page ~D: ~A" type page cause)))))
    (when (and total (/= total count))
      (source-error "~A search: received ~D resources, but the server stated a total of ~D"
                    type count total))
    (note "~A: ~D resources in ~D pages" type count (hash-table-count visited))
    (unless total
      (note "~A: the server gave no total, so completeness is unchecked" type))
    (when (plusp outcomes)
      (note "~A: skipped ~D informational outcomes" type outcomes))))

;;; Command line

(defparameter *usage* "usage: cqlbase import-fhir DB BASE_URL [--page-size N] [--types TYPES]")

(defun refuse-arguments ()
  ;; Never echo the arguments. They may hold a misplaced secret.
  (note "~A~%cqlbase: invalid arguments" *usage*)
  (sb-ext:exit :code 2 :abort t))

(defun type-name-p (name)
  (and (<= 1 (length name) 64) (char<= #\A (char name 0) #\Z)
       (every (lambda (c) (or (char<= #\a c #\z) (char<= #\A c #\Z))) name)))

(defun read-arguments (arguments)
  "Return the output directory, base URL, page size and types."
  (let ((page-size "100") (types "Patient,Observation") (positional nil) (options t))
    (loop while arguments do
      (let ((argument (pop arguments)))
        (if (and options (> (length argument) 1) (char= #\- (char argument 0)))
            (multiple-value-bind (name value) (split-at #\= argument)
              (flet ((value ()
                       (cond (value)
                             ((and arguments (not (uiop:string-prefix-p "-" (first arguments))))
                              (pop arguments))
                             (t (refuse-arguments)))))
                (cond ((equal argument "--") (setf options nil))
                      ((member argument '("-h" "--help") :test #'equal)
                       (format t "~A~%" *usage*)
                       (sb-ext:exit :code 0))
                      ((equal name "--page-size") (setf page-size (value)))
                      ((equal name "--types") (setf types (value)))
                      (t (refuse-arguments)))))
            (push argument positional))))
    (let ((names (uiop:split-string types :separator ",")))
      (unless (and (= 2 (length positional))
                   (plusp (length page-size)) (every (lambda (c) (char<= #\0 c #\9)) page-size)
                   (plusp (parse-integer page-size))
                   (every #'type-name-p names)
                   (= (length names) (length (remove-duplicates names :test #'equal))))
        (refuse-arguments))
      (values (second positional) (first positional) (parse-integer page-size) names))))

(defun import-fhir (arguments)
  (multiple-value-bind (output base page-size types) (read-arguments arguments)
    (let* ((credential (sb-posix:getenv *credential*))
           (url (parse-url base)))
      (sb-posix:unsetenv *credential*)
      (when (or (find #\? base) (find #\# base))
        (source-error "the base URL must not contain a query or fragment"))
      (setf (url-path url) (string-right-trim "/" (url-path url)))
      (let ((curl (open-client url credential)))
        (sb-posix:mkdir output #o700)
        (dolist (type types)
          (with-open-file (file (sb-ext:parse-native-namestring
                                 (format nil "~A/~A.ndjson" output type))
                                :direction :output :if-exists :error :external-format :utf-8)
            (search-type curl url type page-size file)))))))

(defun run-script (arguments)
  ;; SBCL exits with status 0 on SIGTERM. A partial spool must not look complete.
  (sb-sys:enable-interrupt sb-unix:sigterm :default)
  (sb-sys:enable-interrupt sb-unix:sigint :default)
  ;; Report a closed connection or pipe as an error.
  (sb-sys:enable-interrupt sb-unix:sigpipe :ignore)
  (flet ((fail (control &rest arguments)
           (ignore-errors (note "cqlbase: ~?" control arguments)
                          (finish-output *error-output*))
           (sb-ext:exit :code 1 :abort t)))
    ;; A backtrace could quote a URL, a response or the credential.
    (handler-case (progn (import-fhir arguments) (finish-output *error-output*))
      (source-error (cause) (fail "~A" cause))
      (sb-posix:syscall-error (cause)
        (fail "~A" (sb-int:strerror (sb-posix:syscall-errno cause))))
      ((or file-error stream-error) () (fail "cannot write the spooled resources"))
      (storage-condition () (fail "out of memory. Use a smaller --page-size"))
      (serious-condition (cause) (fail "unexpected ~A" (type-of cause))))))

;; Debian's SBCL removes "--script FILE" from the arguments. Others may keep it.
(run-script (if (equal "--script" (second sb-ext:*posix-argv*))
                (cdddr sb-ext:*posix-argv*)
                (rest sb-ext:*posix-argv*)))
