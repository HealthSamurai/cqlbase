(in-package #:cqlbase)

(defun test-event-fields ()
  ;; Exercise the calendar and zone rules from a nonzero offset in a posting.
  (let* ((midnight (* 1000 (encode-universal-time 0 0 0 1 3 2024 0)))
         (filter (list :during midnight (+ midnight 999))))
    (flet ((during (timestamp)
             (event-test filter (format nil "AA~Cr~C~A~C{}" #\Tab #\Tab timestamp #\Tab))))
      (dolist (stamp '("2024-03-01T00:00:00Z" "2024-03-01T00:00:00.999Z"
                       "2024-02-29T23:00:00.1-01:00" "2024-03-01T05:30:00.01+05:30"
                       "2024-02-29T10:00:00-14:00" "2024-03-01T14:00:00+14:00"))
        (assert (eq t (during stamp)) () "Expected an inclusive match for ~A" stamp))
      (assert (null (during "2024-02-29T23:59:59.999Z")))
      (assert (null (during "2024-03-01T00:00:01Z")))
      (assert (eq :null (during "")))
      (dolist (stamp '("1900-02-29T00:00:00Z" "2100-02-29T00:00:00Z" "2024-04-31T00:00:00Z"
                       "2024-03-01T00:00:00.0000Z" "2024-03-01T00:00:00+14:01"
                       "2024-03-01T00:00:00-01:60" "2024-03-01T00:00:00+00"
                       "2024-03-01T00:0x:00Z" "2024-03-01T00:00:00.Z" "unsupported"))
        (assert (handler-case (progn (during stamp) nil) (error () t)) () "Accepted ~A" stamp)))
    (assert (= (+ midnight 100) (parse-instant "2024-03-01T00:00:00.1Z")))
    (assert (= (+ midnight 10) (parse-instant "2024-03-01T00:00:00.01Z")))
    (assert (= (+ midnight 1) (parse-instant "2024-03-01T00:00:00.001Z"))))
  ;; Compare with the previous exact predicate at and on either side of the cut.
  (dolist (cut '(0 1 10 90 1/10 101/10 99999999999999 9007199254740993))
    (dolist (x '(-0.1d0 -0d0 0 0.1d0 0.9999999999999999d0 1d0 1.0000000000000002d0
                 9.999999999999998d0 10 10d0 10.1d0 89.99999999999999d0 90d0
                 99999999999999d0 9007199254740992d0 9007199254740993))
      (assert (eql (>= (rationalize x) cut) (quantity-at-least-p x cut)))))
  (flet ((check (json)
           (event-test '(:and (:equal "code" "µg") (:at-least 1/10))
                       (format nil "A~Cevent~C~C~A" #\Tab #\Tab #\Tab json))))
    (assert (eq t (check "{\"value\":0.1,\"code\":\"\\u00b5g\"}")))
    (assert (eq t (check "{\"code\":\"µg\",\"value\":1e-1}")))
    (assert (eq :null (check "{\"code\":null,\"value\":1}")))
    (assert (handler-case (progn (check "{\"code\":\"µg\",\"code\":\"mg\"}") nil)
              (error (condition) (search "Invalid quantity JSON" (princ-to-string condition))))))
  ;; Reuse the same input buffer as a posting scan. These equal-length JSON
  ;; objects collide in the cache, but fall on different sides of the cutoff.
  (let ((cache (make-array +quantity-cache-size+ :initial-element nil))
        (block (make-array 1024 :element-type '(unsigned-byte 8))))
    (flet ((check (json &optional (filter '(:at-least 1100)))
             (let ((row (sb-ext:string-to-octets
                         (format nil "P~Ce~C~C~A" #\Tab #\Tab #\Tab json)
                         :external-format :utf-8)))
               (replace block row)
               (event-test-at filter block 1 (length row) cache))))
      (assert (null (check "{\"value\":1000}")))
      (assert (eq t (check "{\"value\":1121}")))
      (assert (eq t (check "{\"value\":1121}")))
      (assert (null (check "{\"value\":1121}" '(:at-least 1200))))
      (assert (null (check "{\"value\":1000}")))
      (assert (eq :null (check "{\"value\":null}")))
      (assert (eq t (check (format nil "{\"unit\":\"~A\",\"value\":1121}"
                                   (make-string 300 :initial-element #\x)))))
      (assert (handler-case (progn (check "{\"value\":1121,\"value\":1000}") nil)
                (error (c) (search "Invalid quantity JSON" (princ-to-string c)))))
      (assert (handler-case (progn (check "{\"comparator\":\"<\",\"value\":1121}") nil)
                (error (c) (search "unqualified numeric" (princ-to-string c)))))))
  t)
