-- The restore drill's canary: a table the nightly canary writes one row to and the drill reads out of
-- each restored copy. Run as app, the database's owner; every statement is safe to run again.
\set ON_ERROR_STOP on
CREATE SCHEMA IF NOT EXISTS kit_drill;
CREATE TABLE IF NOT EXISTS kit_drill.canary (
  id bigserial PRIMARY KEY,
  written_at timestamptz NOT NULL DEFAULT now(),
  note text
);
-- drill may connect, add and read canary rows, and nothing else (bigserial needs USAGE on the sequence).
-- CloudNativePG takes CONNECT away from PUBLIC on the databases it bootstraps, so drill needs its own.
GRANT CONNECT ON DATABASE continuo TO drill;
GRANT USAGE ON SCHEMA kit_drill TO drill;
GRANT INSERT, SELECT ON kit_drill.canary TO drill;
GRANT USAGE ON SEQUENCE kit_drill.canary_id_seq TO drill;
SELECT 'postgres-schema: kit_drill.canary ready, ' || count(*) || ' rows' FROM kit_drill.canary;
