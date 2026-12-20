defmodule AttentionServer.FileStorage.S3 do
  @moduledoc """
  One S3-compatible byte adapter, using ExAws for signing, credentials and HTTP.
  `new/1` accepts bucket, optional endpoint/region/path_style, plus ExAws request
  options (including explicit credentials or its normal credential providers).
  No credentials or provider response bodies are returned to the file API.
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
          Keyword.merge(options, scheme: uri.scheme <> "://", host: uri.host, port: uri.port)
      end

    {__MODULE__, %{bucket: Keyword.fetch!(opts, :bucket), options: options}}
  end

  @impl true
  def put_file(%{bucket: bucket, options: options}, key, source) do
    with {:ok, stat} <- File.stat(source) do
      operation =
        if stat.size == 0 do
          ExAws.S3.put_object(bucket, key, "")
        else
          source |> ExAws.S3.Upload.stream_file() |> ExAws.S3.upload(bucket, key)
        end

      request(operation, options)
    else
      _ -> {:error, :storage_unavailable}
    end
  end

  @impl true
  def fetch_file(%{bucket: bucket, options: options}, key, destination) do
    case request(ExAws.S3.download_file(bucket, key, destination), options) do
      :ok ->
        :ok

      error ->
        File.rm(destination)
        error
    end
  end

  @impl true
  def delete(%{bucket: bucket, options: options}, key),
    do: request(ExAws.S3.delete_object(bucket, key), options)

  defp request(operation, options) do
    case ExAws.request(operation, options) do
      {:ok, _} -> :ok
      _ -> {:error, :storage_unavailable}
    end
  rescue
    _ -> {:error, :storage_unavailable}
  catch
    :exit, _ -> {:error, :storage_unavailable}
  end
end
