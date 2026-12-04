defmodule AttentionServer.Migration.VerifyMaterial do
  @moduledoc false
  import Bitwise
  alias AttentionServer.JSON
  alias AttentionServer.Migration.{Bundle, ImportMaterial, ImportPipeline, ImportReceipt, MaterialIdentity, Source}

  # Unlike ImportMaterial.run, validation never repairs a missing file, changes
  # a mode, claims a directory or publishes a completion marker.
  def run(bundle, %{id: id, source: digest, schema: schema}, destination) do
    with {:ok, manifest, summary} <- Bundle.verify(bundle),
         true <- digest == Base.decode16!(summary.sha256, case: :lower),
         :ok <- MaterialIdentity.validate(bundle, manifest),
         files = Enum.map(Enum.sort(manifest.material), fn {"material/" <> path, info} ->
           %{"path" => path, "size" => info.size, "sha256" => info.sha256}
         end),
         bytes = JSON.encode!(ImportMaterial.inventory(id, summary.sha256, schema, files)),
         {:ok, owner} <- service_owner(),
         :ok <- private_mode(destination, :directory, 0o700, owner),
         :ok <- marker(destination, "OWNER.json", bytes, owner),
         :ok <- marker(destination, "COMPLETE.json", bytes, owner),
         {:ok, actual} <- tree(destination, "", MapSet.new(), owner),
         true <- actual == expected_tree(files),
         :ok <- each(files, fn file -> content(Path.join([destination, "files", file["path"]]), file) end),
         {:ok, ^manifest, ^summary} <- Bundle.verify(bundle) do
      {:ok, %{"root" => Path.expand(Path.join(destination, "files")),
        "manifest_sha256" => Base.encode16(:crypto.hash(:sha256, bytes), case: :lower),
        "files" => files}}
    else
      false -> {:error, :material_source_or_inventory_mismatch}
      {:error, _} = error -> error
      _ -> {:error, :material_verification_failed}
    end
  end

  def installed(bundle, manifest, identity, receipt, validation_sha, installed_receipt) do
    with {:ok, owner} <- service_owner(),
         :ok <- private_mode(installed_receipt, :regular, 0o600, owner),
         {:ok, bytes} <- File.read(installed_receipt),
         {:ok, %{"files" => files} = document} when is_list(files) <- JSON.decode_line(bytes <> "\n"),
         {:ok, material} <- run(bundle, identity, ImportPipeline.material_root(receipt)),
         expected =
           identity
           |> ImportReceipt.document()
           |> Map.put("validation_sha256", validation_sha)
           |> Map.put("material_manifest_sha256", material["manifest_sha256"]),
         ^expected <- Map.delete(document, "files"),
         {:ok, bindings} <- installed_bindings(manifest, material["files"], files, owner),
         {:ok, manifest_digest} <- Base.decode16(material["manifest_sha256"], case: :lower) do
      {:ok, {manifest_digest, bindings}}
    else
      {:error, _} = error -> error
      _ -> {:error, :installed_material_mismatch}
    end
  end

  defp installed_bindings(manifest, inventory, files, owner) do
    provenance = manifest.material_provenance["files"]

    expected =
      Enum.map(inventory, fn %{"path" => path} = entry ->
        destination = get_in(provenance, ["material/" <> path, "path"])
        {destination, entry}
      end)

    destinations = Enum.map(expected, &elem(&1, 0))

    public =
      Enum.map(expected, fn {destination, %{"path" => path}} ->
        %{"path" => path, "destination" => destination}
      end)

    valid_destinations? =
      Enum.all?(destinations, &match?("/" <> _, &1)) and
        length(Enum.uniq(destinations)) == length(destinations)

    if valid_destinations? and Enum.sort(files) == Enum.sort(public) do
      Enum.reduce_while(expected, {:ok, [], MapSet.new()}, fn {destination, entry},
                                                            {:ok, bindings, seen} ->
        with {:ok, stat} <- private_stat(destination, :regular, 0o600, owner),
             identity = {stat.major_device, stat.minor_device, stat.inode},
             false <- MapSet.member?(seen, identity),
             :ok <- content(destination, entry),
             {:ok, digest} <- Base.decode16(entry["sha256"], case: :lower) do
          binding = {entry["path"], destination, entry["size"], digest}
          {:cont, {:ok, [binding | bindings], MapSet.put(seen, identity)}}
        else
          {:error, _} = error -> {:halt, error}
          _ -> {:halt, {:error, :installed_material_mismatch}}
        end
      end)
      |> case do
        {:ok, bindings, _seen} -> {:ok, Enum.sort(bindings)}
        error -> error
      end
    else
      {:error, :installed_material_mismatch}
    end
  end

  defp marker(root, name, expected, owner) do
    path = Path.join(root, name)
    with :ok <- private_mode(path, :regular, 0o600, owner),
         {:ok, ^expected} <- File.read(path) do
      :ok
    else
      {:error, _} = error -> error
      _ -> {:error, :material_identity_mismatch}
    end
  end

  defp expected_tree(files) do
    Enum.reduce(files, MapSet.new(["OWNER.json", "COMPLETE.json", "files"]), fn file, acc ->
      path = Path.join("files", file["path"])
      parents(path, MapSet.put(acc, path))
    end)
  end
  defp parents("files", acc), do: acc
  defp parents(path, acc) do
    parent = Path.dirname(path)
    parents(parent, MapSet.put(acc, parent))
  end

  defp tree(root, relative, found, owner) do
    with {:ok, names} <- File.ls(Path.join(root, relative)) do
      Enum.reduce_while(names, {:ok, found}, fn name, {:ok, acc} ->
        relative_path = Path.join(relative, name)
        path = Path.join(root, relative_path)
        result = case File.lstat(path) do
          {:ok, %{type: :directory}} ->
            with :ok <- private_mode(path, :directory, 0o700, owner),
              do: tree(root, relative_path, MapSet.put(acc, relative_path), owner)
          {:ok, %{type: :regular}} ->
            with :ok <- private_mode(path, :regular, 0o600, owner),
              do: {:ok, MapSet.put(acc, relative_path)}
          _ -> {:error, :material_permissions_mismatch}
        end
        case result do
          {:ok, _} -> {:cont, result}
          error -> {:halt, error}
        end
      end)
    end
  end

  defp content(path, %{"size" => size, "sha256" => digest}) do
    case Source.file_observation(path) do
      {:ok, %{size: ^size, sha256: ^digest}} -> :ok
      {:error, _} = error -> error
      _ -> {:error, :material_content_mismatch}
    end
  end
  defp private_mode(path, type, mode, owner) do
    with {:ok, _} <- private_stat(path, type, mode, owner), do: :ok
  end

  defp private_stat(path, type, mode, {uid, gid}) do
    case File.lstat(path) do
      {:ok, stat} when stat.type == type ->
        cond do
          stat.uid != uid or stat.gid != gid -> {:error, :material_ownership_mismatch}
          (stat.mode &&& 0o777) != mode -> {:error, :material_permissions_mismatch}
          true -> {:ok, stat}
        end
      _ -> {:error, :material_permissions_mismatch}
    end
  end
  # The command runs as the intended service account. Read effective IDs from
  # the OS, not environment labels or the ownership of a potentially wrong stage.
  defp service_owner do
    with {uid_text, 0} <- System.cmd("id", ["-u"], stderr_to_stdout: true),
         {gid_text, 0} <- System.cmd("id", ["-g"], stderr_to_stdout: true),
         {uid, ""} when uid >= 0 <- Integer.parse(String.trim(uid_text)),
         {gid, ""} when gid >= 0 <- Integer.parse(String.trim(gid_text)) do
      {:ok, {uid, gid}}
    else
      _ -> {:error, :material_service_owner_unavailable}
    end
  rescue
    ErlangError -> {:error, :material_service_owner_unavailable}
  end

  defp each(rows, fun), do: Enum.reduce_while(rows, :ok, fn row, :ok ->
    case fun.(row) do
      :ok -> {:cont, :ok}
      error -> {:halt, error}
    end
  end)
end
