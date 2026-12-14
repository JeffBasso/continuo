-- The nightly canary row, run as drill. Its note is the pod's name (env POD), read with \getenv so
-- no shell or Flux substitution touches it.
\set ON_ERROR_STOP on
\getenv note POD
INSERT INTO kit_drill.canary (note) VALUES (:'note') RETURNING 'canary ' || id || ' at ' || written_at;
