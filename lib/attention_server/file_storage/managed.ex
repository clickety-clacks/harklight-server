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

  # Only at store open, before accepting requests. Never reconcile concurrently
  # with publication: new bytes precede their durable metadata commit.
  def reconcile(store) do
    if Application.get_env(:attention_server, :message_files, false) and
         Application.get_env(:attention_server, :file_storage_backends, %{}) != %{} do
      reconcile_enabled(store)
    else
      :ok
    end
  end

  defp reconcile_enabled(store) do
    prefix = prefix(store.engine.relay_instance_id)

    retained =
      store.engine.uploads
      |> Enum.flat_map(fn
        {_id, %{storage: location}} -> [location["key"]]
        _ -> []
      end)
      |> MapSet.new()

    Application.get_env(:attention_server, :file_storage_backends, %{})
    |> Enum.reduce_while(:ok, fn {_id, {adapter, config} = backend}, :ok ->
      with {:ok, keys} <- adapter.list_keys(config, prefix) do
        Enum.reduce_while(keys, :ok, fn key, :ok ->
          if MapSet.member?(retained, key) do
            {:cont, :ok}
          else
            case FileStorage.delete(backend, key) do
              :ok -> {:cont, :ok}
              error -> {:halt, error}
            end
          end
        end)
        |> case do
          :ok -> {:cont, :ok}
          error -> {:halt, error}
        end
      else
        error -> {:halt, error}
      end
    end)
  end

  defp prefix(instance), do: "harklight/" <> instance <> "/uploads/"

  defp backend(%{"backend" => id}) do
    case Application.get_env(:attention_server, :file_storage_backends, %{})[id] do
      {adapter, config} -> {:ok, {adapter, config}}
      _ -> {:error, :storage_unavailable}
    end
  end
end
