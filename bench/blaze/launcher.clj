;; Blaze 1.14.0 has no setting for the listen address and binds every interface.
;; Replace its HTTP server component before startup so that both the FHIR and the
;; metrics port listen on loopback only. Everything else is the official jar.
(require 'blaze.core 'blaze.server
         '[integrant.core :as ig]
         '[ring.adapter.jetty :as jetty])

(defmethod ig/init-key :blaze/server
  [_ {:keys [port handler version async? min-threads max-threads]
      :or {async? false min-threads 8 max-threads 50}}]
  (jetty/run-jetty
   (#'blaze.server/wrap-server handler (str "Blaze/" version))
   {:host "127.0.0.1"
    :port port
    :async? async?
    :async-timeout 3610000
    :join? false
    :send-server-version? false
    :min-threads min-threads
    :max-threads max-threads}))

(blaze.core/-main)
