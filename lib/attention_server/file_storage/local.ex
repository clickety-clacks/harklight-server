defmodule AttentionServer.FileStorage.Local do
  @moduledoc "Local byte adapter; callers retain control of the existing uploads directory."
  @behaviour AttentionServer.FileStorage

  @impl true
  def put_file(directory, key, source), do: copy(source, Path.join(directory, key))

  @impl true
  def fetch_file(directory, key, destination), do: copy(Path.join(directory, key), destination)

  @impl true
  def delete(directory, key) do
    case File.rm(Path.join(directory, key)) do
      :ok -> :ok
      {:error, :enoent} -> :ok
      _ -> {:error, :storage_unavailable}
    end
  end

  defp copy(source, target) do
    case File.cp(source, target) do
      :ok -> :ok
      _ -> {:error, :storage_unavailable}
    end
  end
end
