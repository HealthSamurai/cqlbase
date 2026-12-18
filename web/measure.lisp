(in-package #:playground)

;; Shared, read-only plans. Each session owns a durable store and an open live
;; handle. Keeping the handle open avoids rebinding the nine helper libraries
;; and rebuilding the materializations on every click.
(defparameter *group-names*
  '("Initial Population" "Denominator" "Denominator Exclusions" "Numerator"))
(defstruct measure queries source procedure patient evidence)
(defstruct study root live patients history (revision (live-nonce)))
(defstruct score population denominator excluded screened states raw)
(defstruct study-change generation patient operation deltas before after millis)

(defun measure-file (name)
  (merge-pathnames name (merge-pathnames "cms130/" *data-dir*)))

(defun evidence-plans (set)
  ;; Each name resolves through the original measure or one of its includes.
  ;; The final retrieve also shows procedures outside the measurement window.
  (append
   (loop for (name library) in
           '(("Qualifying Encounters" "AdultOutpatientEncounters")
             ("Has Hospice Services" "Hospice")
             ("Malignant Neoplasm")
             ("Total Colectomy Performed")
             ("Is Age 66 or Older with Advanced Illness and Frailty" "AdvancedIllnessandFrailty")
             ("Is Age 66 or Older Living Long Term in a Nursing Home" "AdvancedIllnessandFrailty")
             ("Has Palliative Care in the Measurement Period" "PalliativeCare")
             ("Fecal Occult Blood Test Performed")
             ("Stool DNA with FIT Test Performed")
             ("Flexible Sigmoidoscopy Performed")
             ("CT Colonography Performed")
             ("Colonoscopy Performed"))
         collect (cons name (engine:prepare-definition set name :library library)))
   (list (cons "Procedure history" (engine:prepare-cql
                                  "library History version '1'
using FHIR version '4.0.1'
context Patient
define Procedures: [Procedure]" "Procedures")))))

(defun load-measure ()
  (when (probe-file (measure-file ""))
    (let* ((file (measure-file "measure.cql"))
           (set (engine:prepare-library file :libraries (directory (measure-file "libraries/*.json"))
                                             :value-sets (list (measure-file "valuesets.json"))))
           (template (uiop:read-file-string (measure-file "procedure.json")))
           (patient (engine::resource-patient (engine::parse-document template))))
      (assert patient)
      (setf *measure*
            (make-measure :evidence (evidence-plans set)
                          :queries (loop for name in *group-names* collect (engine:prepare-definition set name))
                          :source (uiop:read-file-string file) :procedure template :patient patient)))))

(defmethod close-session-data ((study study))
  (engine:close-live-database (study-live study)))

(defun build-study (directory)
  (let* ((root (merge-pathnames (format nil "~A/" (live-nonce)) directory))
         (live nil) (ready nil))
    (unwind-protect
         (progn
           (engine:create-store root (list (measure-file "input.ndjson")))
           (setf live (engine:open-live-database root :durable t))
           (loop for name in *group-names* for query in (measure-queries *measure*)
                 do (engine:materialize-query live name query))
           (let* ((rows (engine:view-result live (first *group-names*)))
                  (ids (sort (loop for key being the hash-keys of rows collect key) #'string<)))
             (assert (member (measure-patient *measure*) ids :test #'equal))
             (setf ready (make-study :root root :live live :patients ids))))
      (unless ready
        (when live (engine:close-live-database live))
        (uiop:delete-directory-tree root :validate t :if-does-not-exist :ignore)))))

(defun reset-study (session)
  (let ((old (live-session-data session)))
    (setf (live-session-data session) (build-study (live-session-directory session)))
    (close-session-data old)
    (uiop:delete-directory-tree (study-root old) :validate t)))

(defun study-score (study)
  ;; Score the four raw CQL groups in order. Only true counts as membership.
  ;; A true raw Numerator on an excluded patient must not improve the rate.
  (let ((raw (loop for name in *group-names* collect (engine:view-result (study-live study) name)))
        (states (make-hash-table :test 'equal))
        (population 0) (denominator 0) (excluded 0) (screened 0))
    (flet ((yes (rows id)
             (multiple-value-bind (value present) (gethash id rows)
               (assert present)
               (eq value t))))
      (destructuring-bind (initial denom exclusions numerator) raw
        (dolist (id (study-patients study))
          (let* ((inside (yes initial id)) (included (and inside (yes denom id))))
            (when inside (incf population))
            (when included (incf denominator))
            (setf (gethash id states)
                  (cond ((not included) :outside)
                        ((yes exclusions id) (incf excluded) :excluded)
                        ((yes numerator id) (incf screened) :screened)
                        (t :gap)))))))
    (make-score :population population :denominator denominator :excluded excluded
                :screened screened :states states :raw raw)))

(defun score-eligible (score) (- (score-denominator score) (score-excluded score)))

(defun case-number (study id)
  (1+ (position id (study-patients study) :test #'equal)))

(defun procedure-id (study id)
  (if (equal id (measure-patient *measure*)) "demo-colonoscopy"
      (format nil "demo-colonoscopy-~D" (case-number study id))))

(defun procedure-key (study id)
  (concatenate 'string "Procedure/" (procedure-id study id)))

(defun proposed-procedure (study id)
  ;; Only the selected, known synthetic patient and a reserved key can vary.
  (let ((resource (engine::parse-document (measure-procedure *measure*))))
    (setf (gethash "id" resource) (procedure-id study id)
          (gethash "reference" (engine::j resource "subject")) (concatenate 'string "Patient/" id))
    (with-output-to-string (out) (yason:encode resource out))))

(defun stored-procedure (study id)
  ;; Read back through a separate reader to display the committed FHIR record.
  (engine:with-store (db (study-root study))
    (values (engine:get-resource db (procedure-key study id)) (engine:database-generation db))))

(defun study-evidence (study id)
  ;; The session lock excludes all writers to this private handle. Point reads
  ;; reuse its patient index and stay outside the measured commit interval.
  (let ((reader (engine::current-reader (study-live study))))
    (loop for (name . query) in (measure-evidence *measure*)
          for result = (engine:execute-query reader query :patient id)
          when (or (eq t result) (and (vectorp result) (plusp (length result))))
            collect (cons name
                          (unless (eq t result)
                            (loop for resource across result
                                  for key = (format nil "~A/~A" (engine::j resource "resourceType")
                                                    (engine::j resource "id"))
                                  collect (cons key (engine:get-resource reader key))))))))

(defun monotonic-nanos ()
  (multiple-value-bind (seconds ns) (sb-unix::clock-gettime 1) ; Linux CLOCK_MONOTONIC
    (+ (* seconds 1000000000) ns)))

(defun change-screening (study id insert-p)
  (let* ((before (study-score study))
         (batch (list (if insert-p (engine:insert-resource (proposed-procedure study id))
                          (engine:delete-resource (procedure-key study id)))))
         (start (monotonic-nanos)))
    (multiple-value-bind (size deltas patients) (engine:apply-batch (study-live study) batch)
      (let ((elapsed (/ (- (monotonic-nanos) start) 1000000)))
        (setf (study-revision study) (live-nonce))
        (assert (and (= size 1) (equal (list id) patients)))
        (multiple-value-bind (json generation) (stored-procedure study id)
          (assert (eq (not (null json)) insert-p))
          (push (make-study-change :generation generation :patient id :operation (if insert-p "Added" "Removed")
                                   :deltas deltas :millis elapsed
                                   :before (score-screened before) :after (score-screened (study-score study)))
                (study-history study)))))))
