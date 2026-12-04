defmodule AttentionServer.Repository.Postgres.RuntimeRole do
  @moduledoc false

  alias AttentionServer.Repository.Postgres.Transaction

  @permissions """
  WITH app_schema AS (
    SELECT oid, nspowner FROM pg_namespace WHERE nspname = 'harklight'
  ),
  relations AS (
    SELECT c.oid, c.relowner, c.relkind,
           c.relname IN ('schema_migrations', 'import_state', 'server_identity', 'serve_publication') AS lifecycle
    FROM pg_class c JOIN app_schema s ON c.relnamespace = s.oid
    WHERE c.relkind IN ('r', 'p', 'v', 'm', 'S')
  )
  SELECT
    role.rolcanlogin
      AND NOT (role.rolsuper OR role.rolcreatedb OR role.rolcreaterole OR role.rolreplication
         OR role.rolbypassrls)
      AND (NOT $1::boolean OR (session_user = role.rolname AND current_user = role.rolname))
      AND NOT EXISTS (SELECT 1 FROM pg_auth_members WHERE member = role.oid)
      AND NOT has_database_privilege(role.oid, current_database(), 'CREATE')
      AND NOT has_schema_privilege(role.oid, s.oid, 'CREATE')
      AND NOT has_schema_privilege(role.oid, 'public', 'CREATE')
      AND NOT pg_has_role(role.oid, s.nspowner, 'USAGE')
      AND NOT EXISTS (
        SELECT 1 FROM relations r
        WHERE pg_has_role(role.oid, r.relowner, 'USAGE')
          OR (r.relkind IN ('r', 'p') AND (
            has_table_privilege(role.oid, r.oid, 'TRUNCATE, REFERENCES, TRIGGER')
            OR (r.lifecycle AND (
              has_table_privilege(role.oid, r.oid, 'INSERT, UPDATE, DELETE')
              OR has_any_column_privilege(role.oid, r.oid, 'INSERT, UPDATE')
            ))
          ))
      ) AS bounded,
    has_schema_privilege(role.oid, s.oid, 'USAGE')
      AND NOT EXISTS (
        SELECT 1 FROM relations r
        CROSS JOIN LATERAL unnest(
          CASE
            WHEN r.relkind = 'S' THEN ARRAY['USAGE', 'SELECT', 'UPDATE']
            WHEN r.lifecycle OR r.relkind IN ('v', 'm') THEN ARRAY['SELECT']
            ELSE ARRAY['SELECT', 'INSERT', 'UPDATE', 'DELETE']
          END
        ) AS required(privilege)
        WHERE NOT CASE
          WHEN r.relkind = 'S' THEN has_sequence_privilege(role.oid, r.oid, required.privilege)
          ELSE has_table_privilege(role.oid, r.oid, required.privilege)
        END
      ) AS sufficient
  FROM pg_roles role CROSS JOIN app_schema s
  WHERE role.rolname = 'harklight'
  """

  def verify(query \\ &Transaction.query/2), do: verify_permissions(query, true)

  def verify_grants, do: verify_permissions(&Transaction.query/2, false)

  def verify_migrator do
    case Transaction.query(
           """
           SELECT current_user = 'harklight_migrator' AND session_user = current_user
              AND schema.nspowner = login.oid AND db.datdba = login.oid
              AND NOT (login.rolsuper OR login.rolcreaterole OR login.rolreplication OR login.rolbypassrls)
           FROM pg_roles login CROSS JOIN pg_namespace schema CROSS JOIN pg_database db
           WHERE login.rolname = current_user AND schema.nspname = 'harklight'
             AND db.datname = current_database()
           """,
           []
         ) do
      {:ok, %{rows: [[true]]}} -> :ok
      _ -> {:error, :migration_role_boundary_required}
    end
  end

  defp verify_permissions(query, require_login?) do
    case query.(@permissions, [require_login?]) do
      {:ok, %{rows: [[true, true]]}} -> :ok
      {:ok, %{rows: [[false, _]]}} -> {:error, :postgres_runtime_role_too_privileged}
      {:ok, %{rows: [[true, false]]}} -> {:error, :postgres_runtime_role_missing_grants}
      _ -> {:error, :postgres_runtime_role_unavailable}
    end
  end
end
