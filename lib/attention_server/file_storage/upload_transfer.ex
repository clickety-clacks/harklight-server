defmodule AttentionServer.FileStorage.UploadTransfer do
  @moduledoc false
  alias AttentionServer.{Diagnostics, FileStorage}
  alias AttentionServer.ClientAPI.SharedAttachments

  # The write never reached metadata admission, so this connection alone owns
  # the fresh location. A failed multipart abort is handled by the SDK adapter.
  def abort_before_commit(%{storage: location} = upload),
    do: FileStorage.Managed.delete_uncommitted([{upload, {:remote, location}}])

  def abort_before_commit(_upload), do: :ok

  # Only the exact refusing PID can confirm the non-commit. A replacement writer
  # or an uncertain store result retains bytes, including on the local backend.
  def finish({:not_committed, refusing_writer, reply}, writer, upload, published, directory)
      when refusing_writer == writer and is_pid(writer) do
    case GenServer.call(
           writer,
           {:client_api, SharedAttachments, {:uncommitted, [upload.id]}},
           :infinity
         ) do
      {:ok, ids} ->
        if upload.id in ids, do: remove(upload, published, directory)

      _ ->
        :ok
    end

    reply
  catch
    :exit, _ -> reply
  end

  def finish({:not_committed, _other_writer, reply}, _writer, _upload, _published, _directory),
    do: reply

  def finish(reply, _writer, _upload, _published, _directory), do: reply

  defp remove(%{id: id}, path, directory) when is_binary(path) do
    if path == Path.join(directory, id) do
      result =
        case File.rm(path) do
          {:error, :enoent} -> :ok
          result -> result
        end

      Diagnostics.result(:upload_cleanup, :uncommitted_local_delete, result, :unavailable)
    end

    :ok
  end

  defp remove(upload, {:remote, _} = source, _directory),
    do: FileStorage.Managed.delete_uncommitted([{upload, source}])
end
