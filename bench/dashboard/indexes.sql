-- Match the two predicates in Aidbox's _explain=plan for Patient?_has:Observation:subject:code.
CREATE INDEX observation_patient_code_idx ON observation USING gin
  (knife_extract_text(resource, '[["subject", {"resourceType": "Patient"}, "id"]]'), resource jsonb_path_ops);
-- The disposable DB only. Reconnect Aidbox so the bound JSON path can use the expression index.
ALTER DATABASE aidbox SET enable_material = off;
ALTER DATABASE aidbox SET plan_cache_mode = force_custom_plan;
ANALYZE observation;
ANALYZE patient;
