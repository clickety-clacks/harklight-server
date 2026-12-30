defmodule AttentionServer.ClientAPI.Projection do
  @moduledoc false

  require Logger

  alias AttentionServer.Diagnostics
  alias AttentionServer.ClientAPI.Errors

  defstruct [:key, :cause, :exception, stacktrace: []]

  # Convert the fault where the resource key is known. Catch only its tagged
  # result at route/step boundaries, leaving mutation and store errors alone.
  def run(key, render) do
    render.()
  rescue
    exception -> throw(from_exception(key, exception, __STACKTRACE__))
  end

  def from_exception(key, exception, stacktrace) do
    %__MODULE__{
      key: key,
      cause: Diagnostics.cause_class(exception),
      exception: exception.__struct__,
      stacktrace: Enum.map(stacktrace, &without_arguments/1)
    }
  end

  # Exception messages and stack arguments can contain response data. Retain
  # the exception module and source locations without retaining those values.
  defp without_arguments({module, function, args, location}) when is_list(args),
    do: {module, function, length(args), location}

  defp without_arguments({fun, args, location}) when is_list(args),
    do: {fun, length(args), location}

  defp without_arguments(frame), do: frame

  def capture(render) do
    render.()
  catch
    %__MODULE__{} = fault -> {:error, fault}
  end

  def log(conn, %__MODULE__{key: key, cause: cause} = fault) do
    Logger.error(
      "event=harklight_projection_failure request_id=#{Errors.request_id(conn)} " <>
        "resource=#{safe_key(key)} cause=#{cause}" <> exception_details(fault)
    )

    conn
  end

  defp exception_details(%__MODULE__{exception: nil}), do: ""

  defp exception_details(%__MODULE__{exception: exception, stacktrace: stacktrace}) do
    stack = inspect(Exception.format_stacktrace(stacktrace), printable_limit: :infinity)
    " exception=#{inspect(exception)} stacktrace=#{stack}"
  end

  def resource(%{entry_id: id}), do: {:entry, id}
  def resource(%{item_id: id}), do: {:item, id}
  def resource(%{file_id: _}), do: :file
  def resource(_), do: :response

  def change_key(%{"entry_id" => id}), do: {:entry, id}
  def change_key(%{"item_id" => id}), do: {:item, id}
  def change_key(_), do: :change

  def response_key(%{"entry" => entry}), do: change_key(entry)
  def response_key(%{"item" => item}), do: change_key(item)
  def response_key(%{"message" => %{"item_id" => _} = message}), do: change_key(message)
  def response_key(%{"settings" => _}), do: :settings
  def response_key(_body), do: :response

  defp safe_key({kind, id}) when kind in [:item, :entry] and is_binary(id) do
    if byte_size(id) <= 32 and Regex.match?(~r/\A[ie][0-9]+\z/, id),
      do: "#{kind}:#{id}",
      else: Atom.to_string(kind)
  end

  defp safe_key({kind, _id}) when kind in [:item, :entry], do: Atom.to_string(kind)
  defp safe_key(kind) when is_atom(kind), do: Atom.to_string(kind)

  if Mix.env() == :test do
    def probe(key) do
      case Application.get_env(:attention_server, :client_api_projection_fault) do
        nil -> :ok
        probe -> probe.(key)
      end
    end
  else
    def probe(_key), do: :ok
  end
end
