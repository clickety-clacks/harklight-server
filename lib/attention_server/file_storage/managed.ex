defmodule AttentionServer.FileStorage.Managed do
  @moduledoc """
  Retained upload locations. New ordinary and shared uploads opt in; unmarked legacy
  records always use their original local path. Backend credentials remain in
  operator configuration, never in retained metadata.
  """
  alias AttentionServer.{FileStorage, Store}

  def select(upload, instance) do
    backend = Application.get_env(:attention_server, :file_storage_write_backend)

    if Application.get_env(:attention_server, :message_files, false) and is_binary(backend) do
      Map.put(upload, :storage, %{"backend" => backend, "key" => prefix(instance) <> upload.id})
    else
      upload
    end
  end

  def source(_directory, %{storage: %{} = location}), do: {:remote, location}
  def source(directory, upload), do: Path.join(directory, upload.id)

  def publish(location, source) do
    with {:ok, backend} <- backend(location),
         :ok <- FileStorage.put_file(backend, location["key"], source) do
      {:ok, {:remote, location}}
    end
  end

  def available?(location), do: match?({:ok, _}, backend(location))

  def with_file(%{path: {:remote, location}} = metadata, use_file) do
    dir =
      Path.join(
        System.tmp_dir!(),
        "harklight-file-" <> Base.url_encode64(:crypto.strong_rand_bytes(18), padding: false)
      )

    path = Path.join(dir, "payload")

    with :ok <- File.mkdir(dir) do
      try do
        with :ok <- File.chmod(dir, 0o700),
             {:ok, adapter} <- backend(location),
             :ok <- FileStorage.fetch_file(adapter, location["key"], path),
             :ok <- Store.verify_upload(path, metadata) do
          use_file.(%{metadata | path: path})
        else
          _ -> {:error, :storage_unavailable}
        end
      after
        File.rm_rf(dir)
      end
    else
      _ -> {:error, :storage_unavailable}
    end
  end

  def with_file(metadata, use_file), do: use_file.(metadata)

  def delete_uncommitted(files) do
    Enum.each(files, fn
      {%{id: id}, {:remote, location}} ->
        # Never delete a reused locator belonging to another retained upload.
        if String.ends_with?(location["key"], "/" <> id) do
          result = with {:ok, adapter} <- backend(location),
            do: FileStorage.delete(adapter, location["key"])
          AttentionServer.Diagnostics.result(:upload_cleanup, :uncommitted_remote_delete, result, :unavailable)
        end
      _ -> :ok
    end)
    :ok
  end

  # An older copy retains the same instance ID. Absence from its snapshot is
  # not deletion authority for remote bytes, so there is no destructive sweep.

  defp prefix(instance), do: "harklight/" <> instance <> "/uploads/"

  defp backend(%{"backend" => id}) do
    case Application.get_env(:attention_server, :file_storage_backends, %{})[id] do
      {adapter, config} -> {:ok, {adapter, config}}
      _ -> {:error, :storage_unavailable}
    end
  end
end
