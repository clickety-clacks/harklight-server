defmodule AttentionServer.FileStorage.S3 do
  @moduledoc """
  One S3-compatible byte adapter, using ExAws for signing, credentials and HTTP.
  `new/1` accepts bucket, optional endpoint/region/path_style, SDK request options
  and upload_options/download_options for SDK task concurrency and timeouts.
  Transfers run in monitored, unlinked workers: an SDK task failure cannot kill
  the connection that owns the operation.
  """
  @behaviour AttentionServer.FileStorage

  def new(opts) do
    options = Keyword.get(opts, :options, [])
    options = Keyword.put_new(options, :json_codec, Jason)
    options = Keyword.put_new(options, :http_client, ExAws.Request.Req)
    options = Keyword.put(options, :virtual_host, not Keyword.get(opts, :path_style, true))

    options =
      case Keyword.fetch(opts, :region) do
        {:ok, region} -> Keyword.put(options, :region, region)
        :error -> options
      end

    options =
      case Keyword.get(opts, :endpoint) do
        nil ->
          options

        endpoint ->
          uri = URI.parse(endpoint)

          Keyword.merge(options,
            scheme: uri.scheme <> "://",
            host: uri.host,
            port: uri.port,
            base_path: uri.path
          )
      end

    {__MODULE__,
     %{
       bucket: Keyword.fetch!(opts, :bucket),
       options: options,
       upload_options: Keyword.get(opts, :upload_options, []),
       download_options: Keyword.get(opts, :download_options, [])
     }}
  end

  @impl true
  def put_file(config, key, source) do
    with {:ok, %{size: size}} <- File.stat(source) do
      if size == 0 do
        isolated(fn -> request(ExAws.S3.put_object(config.bucket, key, ""), config.options) end)
      else
        multipart(config, key, source)
      end
    else
      _ -> {:error, :storage_unavailable}
    end
  end

  defp multipart(config, key, source) do
    # Keep the upload ID outside the task tree so every known failed transfer
    # can be aborted even when an SDK child task exits its entire worker.
    case isolated(fn ->
           raw(ExAws.S3.initiate_multipart_upload(config.bucket, key), config.options)
         end) do
      {:ok, %{body: %{upload_id: id}}} ->
        result = isolated(fn -> upload_parts(config, key, source, id) end)

        if result != :ok do
          isolated(fn ->
            request(ExAws.S3.abort_multipart_upload(config.bucket, key, id), config.options)
          end)
        end

        result

      _ ->
        {:error, :storage_unavailable}
    end
  end

  defp upload_parts(config, key, source, id) do
    sdk_config = ExAws.Config.new(:s3, config.options)

    op = %ExAws.S3.Upload{
      bucket: config.bucket,
      path: key,
      upload_id: id,
      src: nil,
      opts: config.upload_options
    }

    task_options = [
      max_concurrency: Keyword.get(config.upload_options, :max_concurrency, 4),
      timeout: Keyword.get(config.upload_options, :timeout, 30_000)
    ]

    parts =
      source
      |> ExAws.S3.Upload.stream_file()
      |> Stream.with_index(1)
      |> Task.async_stream(
        fn part -> ExAws.S3.Upload.upload_chunk(part, op, sdk_config) end,
        task_options
      )
      |> Enum.reduce_while({:ok, []}, fn
        {:ok, {n, etag}}, {:ok, parts} when is_integer(n) -> {:cont, {:ok, [{n, etag} | parts]}}
        _, _ -> {:halt, {:error, :storage_unavailable}}
      end)

    case parts do
      {:ok, uploaded} ->
        case ExAws.S3.Upload.complete(uploaded, op, sdk_config) do
          {:ok, %{body: %{etag: etag}}} when is_binary(etag) and etag != "" -> :ok
          _ -> {:error, :storage_unavailable}
        end

      error ->
        error
    end
  end

  @impl true
  def fetch_file(config, key, destination) do
    result =
      isolated(fn ->
        download_checked(config, key, destination)
      end)

    if result != :ok, do: File.rm(destination)
    result
  end

  defp download_checked(config, key, destination) do
    # The SDK's high-level downloader uses delayed_write and ignores close
    # errors. Keep its range/chunk operations, but own and check the file I/O.
    with {:ok, file} <- File.open(destination, [:write, :binary]) do
      written =
        try do
          op = ExAws.S3.download_file(config.bucket, key, destination, config.download_options)
          sdk_config = ExAws.Config.new(:s3, config.options)

          op
          |> ExAws.S3.Download.build_chunk_stream(sdk_config)
          |> Task.async_stream(fn range -> ExAws.S3.Download.get_chunk(op, range, sdk_config) end,
            max_concurrency: Keyword.get(config.download_options, :max_concurrency, 8),
            timeout: Keyword.get(config.download_options, :timeout, 60_000)
          )
          |> Enum.reduce_while(:ok, fn
            {:ok, {offset, bytes}}, :ok ->
              case :file.pwrite(file, offset, bytes) do
                :ok -> {:cont, :ok}
                _ -> {:halt, {:error, :storage_unavailable}}
              end

            _, _ ->
              {:halt, {:error, :storage_unavailable}}
          end)
        rescue
          _ -> {:error, :storage_unavailable}
        catch
          :exit, _ -> {:error, :storage_unavailable}
        end

      closed = File.close(file)
      if written == :ok and closed == :ok, do: :ok, else: {:error, :storage_unavailable}
    else
      _ -> {:error, :storage_unavailable}
    end
  end

  @impl true
  def delete(config, key),
    do: isolated(fn -> request(ExAws.S3.delete_object(config.bucket, key), config.options) end)

  def list_keys(config, prefix) do
    isolated(fn ->
      keys = ExAws.S3.list_objects_v2(config.bucket, prefix: prefix)
        |> ExAws.stream!(config.options)
        |> Enum.map(& &1.key)
      {:ok, keys}
    end)
  end

  defp isolated(fun) do
    caller = self()
    tag = make_ref()
    {pid, monitor} = spawn_monitor(fn -> send(caller, {tag, fun.()}) end)

    receive do
      {^tag, result} ->
        Process.demonitor(monitor, [:flush])
        result

      {:DOWN, ^monitor, :process, ^pid, _} ->
        {:error, :storage_unavailable}
    end
  end

  defp request(operation, options) do
    case raw(operation, options) do
      {:ok, _} -> :ok
      _ -> {:error, :storage_unavailable}
    end
  end

  defp raw(operation, options) do
    ExAws.request(operation, options)
  rescue
    _ -> {:error, :storage_unavailable}
  catch
    :exit, _ -> {:error, :storage_unavailable}
  end
end
