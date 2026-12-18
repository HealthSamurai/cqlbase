-- These expression indexes support the coding predicate and individual Patient lookups.
CREATE INDEX observation_coding_idx ON observation USING gin ((resource->'code') jsonb_path_ops);
CREATE INDEX observation_subject_idx ON observation ((resource #>> '{subject,id}'));
ANALYZE observation;
ANALYZE patient;
