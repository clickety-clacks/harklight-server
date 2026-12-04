defmodule AttentionServer.PostgresServer.Handoff do
  @moduledoc false

  use GenServer
  import Bitwise, only: [band: 2]

  alias AttentionServer.JSON

  def load(env, build_info) do
    identity_path = env["ATTENTION_SERVER_POSTGRES_IDENTITY_FILE"]

    with {:ok, owner} <- service_owner(),
         {:ok, ready_file} <- acknowledgement_path(env, identity_path, owner),
         :ok <- invalidate(ready_file),
         {:ok, invocation} <- invocation(env, ready_file),
         "isolated" <- env["ATTENTION_SERVER_POSTGRES_SERVE_MODE"],
         {:ok, identity} <- identity(identity_path, owner),
         :ok <- verify_build(build_info, identity.candidate) do
      {:ok, Map.merge(identity, %{ready_file: ready_file, invocation: invocation})}
    else
      {:error, _} = error -> error
      _ -> {:error, :postgres_isolated_mode_required}
    end
  end

  defp invalidate(nil), do: :ok

  defp invalidate(path) do
    case remove_ready(path) do
      :ok -> :ok
      {:error, _} -> {:error, :postgres_ready_file_unavailable}
    end
  end

  defp remove_ready(path) do
    case File.rm(path) do
      :ok -> sync_directory(Path.dirname(path))
      {:error, :enoent} -> :ok
      error -> error
    end
  end

  def start_link(plan), do: GenServer.start_link(__MODULE__, plan)

  @impl true
  def init(%{ready_file: nil}), do: :ignore

  def init(plan) do
    Process.flag(:trap_exit, true)

    bytes =
      JSON.encode!(%{
        "contract_version" => 1,
        "backend" => "postgres",
        "pid" => String.to_integer(System.pid()),
        "invocation_id" => plan.invocation,
        "publication" => plan.publication,
        "candidate" => plan.candidate
      }) <> "\n"

    case publish(plan.ready_file, bytes) do
      :ok -> {:ok, {plan.ready_file, bytes}}
      {:error, _} -> {:stop, :postgres_ready_file_unavailable}
    end
  end

  @impl true
  def terminate(_reason, {path, bytes}) do
    if File.read(path) == {:ok, bytes}, do: remove_ready(path)
    :ok
  end

  defp identity("/" <> _ = path, owner) do
    path = Path.expand(path)

    with :ok <- private_path(Path.dirname(path), :directory, 0o700, owner),
         :ok <- private_path(path, :regular, 0o600, owner),
         {:ok, bytes} <- File.read(path),
         {:ok,
          %{
            "contract_version" => 1,
            "possibly_served" => true,
            "publication" => %{"serve_mode" => "isolated"} = publication,
            "candidate" =>
              %{"source_commit" => commit, "version" => version, "archive_sha256" => archive} =
                candidate
          } = document} <- JSON.decode_line(bytes <> "\n"),
         true <- map_size(document) == 4 and map_size(candidate) == 3,
         true <- hex?(commit, 40) and hex?(archive, 64) and is_binary(version) and version != "" do
      {:ok, %{path: path, publication: publication, candidate: candidate}}
    else
      _ -> {:error, :postgres_cutoff_missing_or_invalid}
    end
  end

  defp identity(_, _), do: {:error, :postgres_cutoff_missing_or_invalid}

  defp verify_build(path, %{"source_commit" => commit, "version" => version}) do
    case File.read(path) do
      {:ok, bytes} ->
        fields = String.split(bytes, "\n")

        if Enum.filter(fields, &String.starts_with?(&1, "source_commit=")) == [
             "source_commit=" <> commit
           ] and
             Enum.filter(fields, &String.starts_with?(&1, "version=")) == ["version=" <> version],
           do: :ok,
           else: {:error, :postgres_candidate_build_mismatch}

      _ ->
        {:error, :postgres_candidate_build_unavailable}
    end
  end

  defp acknowledgement_path(env, identity_path, owner) do
    case env["ATTENTION_SERVER_POSTGRES_READY_FILE"] do
      nil ->
        {:ok, nil}

      "/" <> _ = path ->
        path = Path.expand(path)

        with true <- path != expanded_path(identity_path),
             :ok <- private_path(Path.dirname(path), :directory, 0o700, owner) do
          {:ok, path}
        else
          _ -> {:error, :postgres_ready_file_unavailable}
        end

      _ ->
        {:error, :postgres_ready_file_unavailable}
    end
  end

  defp expanded_path(path) when is_binary(path), do: Path.expand(path)
  defp expanded_path(_), do: nil

  defp invocation(_env, nil), do: {:ok, nil}

  defp invocation(env, _path) do
    id = env["INVOCATION_ID"]
    if hex?(id, 32), do: {:ok, id}, else: {:error, :postgres_ready_file_unavailable}
  end

  defp publish(path, bytes) do
    temporary = path <> ".new-" <> Integer.to_string(System.unique_integer([:positive]))

    with {:ok, io} <- File.open(temporary, [:write, :exclusive, :binary]) do
      result =
        try do
          with :ok <- File.chmod(temporary, 0o600),
               :ok <- IO.binwrite(io, bytes),
               :ok <- :file.sync(io) do
            :ok
          end
        after
          File.close(io)
        end

      case result do
        :ok ->
          case File.rename(temporary, path) do
            :ok ->
              case sync_directory(Path.dirname(path)) do
                :ok -> :ok
                error -> discard(path, error)
              end

            error ->
              discard(temporary, error)
          end

        error ->
          discard(temporary, error)
      end
    end
  end

  defp sync_directory(path) do
    with {:ok, directory} <- :file.open(String.to_charlist(path), [:read, :raw, :directory]) do
      try do
        :file.sync(directory)
      after
        :file.close(directory)
      end
    end
  end

  defp discard(path, error) do
    _ = File.rm(path)
    error
  end

  defp private_path(path, type, mode, {uid, gid}) do
    case File.lstat(path) do
      {:ok, %{type: ^type, uid: ^uid, gid: ^gid, mode: found}} when band(found, 0o7777) == mode ->
        :ok

      _ ->
        {:error, :postgres_private_file_required}
    end
  end

  defp service_owner do
    with {uid, 0} <- System.cmd("id", ["-u"], stderr_to_stdout: true),
         {gid, 0} <- System.cmd("id", ["-g"], stderr_to_stdout: true),
         {uid, ""} <- Integer.parse(String.trim(uid)),
         {gid, ""} <- Integer.parse(String.trim(gid)) do
      {:ok, {uid, gid}}
    else
      _ -> {:error, :postgres_service_identity_unavailable}
    end
  rescue
    ErlangError -> {:error, :postgres_service_identity_unavailable}
  end

  defp hex?(value, size) when is_binary(value) and byte_size(value) == size,
    do: Regex.match?(~r/\A[0-9a-f]+\z/, value)

  defp hex?(_, _), do: false
end
