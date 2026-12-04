-- Run after 006_conversation_entry_uploads.sql in the explicit migration job.
BEGIN;
SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '60s';
SELECT pg_advisory_xact_lock(1212240455, 1);

DO $$
BEGIN
  IF (SELECT max(version) FROM harklight.schema_migrations) IS DISTINCT FROM 6 THEN
    RAISE EXCEPTION 'serve publication migration requires schema version 6';
  END IF;
END;
$$;

CREATE TABLE harklight.serve_publication (
  singleton boolean PRIMARY KEY DEFAULT true CHECK (singleton),
  contract_version integer NOT NULL CHECK (contract_version = 1),
  import_id text NOT NULL UNIQUE REFERENCES harklight.import_state (import_id),
  schema_version integer NOT NULL CHECK (schema_version = 7),
  serve_validation_sha256 bytea NOT NULL CHECK (octet_length(serve_validation_sha256) = 32),
  installed_material_sha256 bytea NOT NULL CHECK (octet_length(installed_material_sha256) = 32),
  server_identity_sha256 bytea NOT NULL CHECK (octet_length(server_identity_sha256) = 32),
  applicable_accounts bigint NOT NULL CHECK (applicable_accounts >= 0),
  runtime_role text NOT NULL CHECK (runtime_role = 'harklight'),
  serve_mode text NOT NULL CHECK (serve_mode = 'isolated')
);

CREATE FUNCTION harklight.guard_serve_publication() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
  IF TG_OP <> 'INSERT' THEN
    RAISE check_violation USING MESSAGE = 'serve publication is immutable';
  ELSIF NOT EXISTS (
    SELECT 1 FROM harklight.import_state
    WHERE singleton AND import_id = NEW.import_id AND phase = 'validated'
  ) THEN
    RAISE check_violation USING MESSAGE = 'serve publication requires a validated import';
  END IF;
  RETURN NEW;
END;
$$;

CREATE TRIGGER serve_publication_transition
BEFORE INSERT OR UPDATE OR DELETE ON harklight.serve_publication
FOR EACH ROW EXECUTE FUNCTION harklight.guard_serve_publication();

INSERT INTO harklight.schema_migrations (version) VALUES (7);
COMMIT;
