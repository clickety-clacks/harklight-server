defmodule AttentionServer.ApiVersions do
  @moduledoc """
  The client API's dated versions, and the gate that applies them.

  This is the only list of versions in the Server. A client build declares the
  version it speaks in the `Harklight-Api-Version` request header, or in the
  `api_version` query parameter where a header cannot be set (a browser's
  `EventSource`). The header wins when both are present. The router resolves
  the version once per request (`resolve/1`); the version is kept on the
  connection and read only by this module and `api_versions/`.

  One rule, with no error cases: the Server uses the newest version it has
  that is not later than the date the client sent. No value, an unreadable
  value or a date before the baseline means the baseline. A date later than
  every version means the newest.

  The core speaks only the newest API. For a client on an older version:

  - `routes/2` gives the route table as that version knows it;
  - `request/2` rewrites a request body into the current shape, oldest change
    first;
  - `reply/2` and `reply_event/3` rewrite a reply into the client's shape,
    newest change first, at every place a reply leaves the Server;
  - `push/2` rewrites a push claim, using the version stored on its push
    binding.

  See docs/api-versions.md for the naming rule and the changelog, and
  `AttentionServer.ApiVersions.Change` for how a change is written.
  """

  import Plug.Conn

  alias AttentionServer.ApiVersions.{Connections, Walker}
  alias AttentionServer.ClientAPI.ProgressKind

  @baseline "2026-12-09"

  # Oldest first. One module per breaking change. The test build appends a
  # test-only change (config/test.exs) so its translations run end to end.
  @changes [
             AttentionServer.ApiVersions.UnknownContentPlaceholder,
             AttentionServer.ApiVersions.ChoiceGroups,
             AttentionServer.ApiVersions.SeenAcknowledgedSplit,
             AttentionServer.ApiVersions.UrlShow,
             AttentionServer.ApiVersions.ThreadShow
           ] ++ Application.compile_env(:attention_server, :api_version_test_changes, [])

  @header "harklight-api-version"
  @query "api_version"

  for change <- @changes, do: Code.ensure_compiled!(change)

  @versions [@baseline | Enum.map(@changes, & &1.version())]
  @route_changes Enum.filter(@changes, &function_exported?(&1, :older_routes, 0))
  @request_changes Enum.filter(@changes, &function_exported?(&1, :older_request, 2))
  @reply_changes Enum.filter(@changes, &function_exported?(&1, :older, 2))

  unless Enum.all?(@versions, &match?({:ok, _}, Date.from_iso8601(&1))) and
           @versions == Enum.uniq(Enum.sort(@versions)) do
    raise CompileError,
      description:
        "API versions must be distinct YYYY-MM-DD dates, oldest first: #{inspect(@versions)}"
  end

  @doc "The version a client that declares nothing speaks."
  def baseline, do: @baseline

  @doc "Every supported version, oldest first."
  def versions, do: @versions

  @doc "The oldest supported version."
  def oldest, do: hd(@versions)

  @doc "The newest version."
  def newest, do: List.last(@versions)

  @doc "The registered changes, oldest first."
  def changes, do: @changes

  @doc """
  Resolve the request's version once: remember it on the connection and set
  the `Harklight-Api-Version` reply header to the version applied.
  """
  def resolve(conn) do
    declared = declared(conn)
    version = applied(declared)

    conn
    |> put_private(:harklight_api_version, version)
    |> put_private(:harklight_api_declared, declared)
    |> put_resp_header(@header, version)
  end

  @doc "The version applied to this request: the baseline when none was resolved."
  def version(conn), do: Map.get(conn.private, :harklight_api_version, @baseline)

  @doc """
  The date this request declared, when it declared a readable date at or after
  the baseline; `nil` otherwise. A date later than the newest version is kept as
  sent, so a Server that gains that version later applies it.
  """
  def declared(%Plug.Conn{private: %{harklight_api_declared: declared}}), do: declared

  def declared(conn) do
    case get_req_header(conn, @header) do
      [value | _] -> date(value)
      [] -> conn |> query_value() |> date()
    end
  end

  @doc "The version applied for a declared date (`nil` means none declared)."
  def applied(nil), do: @baseline

  def applied(declared) when is_binary(declared) do
    case date(declared) do
      nil -> @baseline
      date -> @versions |> Enum.filter(&(&1 <= date)) |> List.last()
    end
  end

  def applied(_declared), do: @baseline

  @doc """
  The route table for each version, from the current compiled routes. Routes
  are `{method, segments, module, handler, opts}`; a version's own older routes
  come first, so they take precedence.
  """
  def route_tables(routes) do
    Map.new(@versions, fn version ->
      older =
        @route_changes
        |> newer_than(version)
        |> Enum.flat_map(fn change -> Enum.map(change.older_routes(), &compile_route/1) end)

      {version, older ++ routes}
    end)
  end

  @doc "The route table this request's version knows."
  def routes(conn, tables), do: Map.get(tables, version(conn), Map.fetch!(tables, newest()))

  @doc "Remember the matched route's `{module, handler}` for `request/2`."
  def put_operation(conn, {:ok, module, handler, _params, _opts}),
    do: put_private(conn, :harklight_api_operation, {module, handler})

  def put_operation(conn, _route), do: conn

  @doc "Rewrite a request body into the current shape, oldest change first."
  def request(conn, body) do
    operation = Map.get(conn.private, :harklight_api_operation)

    @request_changes
    |> newer_than(version(conn))
    |> Enum.reduce(body, & &1.older_request(operation, &2))
  end

  @doc """
  Rewrite a reply into this request's shape: the Progress projector, then every
  change newer than the request's version, newest first. `GET /v2/me` gains
  `api`. Call it exactly once on each reply, at the place it leaves the Server.
  """
  def reply(conn, payload) do
    me? = me?(payload)
    payload = ProgressKind.render(conn, payload)

    payload =
      conn
      |> version()
      |> translations()
      |> Enum.reduce(payload, &Walker.walk(&2, &1))

    if me?,
      do:
        Map.put(payload, "api", %{
          "version" => version(conn),
          "oldest" => oldest(),
          "newest" => newest()
        }),
      else: payload
  end

  @doc "Rewrite one ephemeral feed event into this request's shape, or return nil to omit it."
  def reply_event(conn, event, data) do
    translated =
      conn
      |> version()
      |> translations()
      |> Enum.reduce(%{"event" => event, "data" => data}, &Walker.event(&2, &1))

    case translated do
      nil -> nil
      %{"event" => event, "data" => data} -> {event, data}
    end
  end

  @doc """
  Rewrite a push claim for the version stored on its push binding (`nil` means
  the device declared none).
  """
  def push(declared, claim) do
    declared
    |> applied()
    |> translations()
    |> Enum.reduce(claim, & &1.older(:push, &2))
  end

  @doc """
  Record that an app device or browser session used the API, with the version
  it declared (nil when it declared none). See
  `AttentionServer.ApiVersions.Connections`.
  """
  def note_connection(conn, relay, principal) do
    person_feed? =
      Map.get(conn.private, :harklight_api_operation) ==
        {AttentionServer.ClientAPI.Feed, :changes}

    Connections.note(relay, principal, declared(conn), person_feed?)
  end

  @doc "Whether `version` is at or after `change`'s version."
  def supports?(version, change) when is_binary(version), do: version >= change.version()

  # Of `changes`, those newer than `version`, oldest first.
  defp newer_than(changes, version), do: Enum.filter(changes, &(&1.version() > version))

  # Changes that translate replies and are newer than `version`, newest first.
  defp translations(version), do: @reply_changes |> newer_than(version) |> Enum.reverse()

  defp me?(%{"server" => _, "principal" => _, "features" => _}), do: true
  defp me?(_payload), do: false

  defp compile_route({method, pattern, {module, handler}}),
    do: {method, pattern, module, handler, []}

  defp compile_route({method, pattern, {module, handler}, opts}),
    do: {method, pattern, module, handler, opts}

  defp query_value(conn) do
    conn.query_string
    |> URI.query_decoder()
    |> Enum.find_value(fn
      {@query, value} -> value
      _ -> nil
    end)
  rescue
    _ -> nil
  end

  defp date(value) when is_binary(value) do
    value = String.trim(value)

    with <<_::binary-size(10)>> <- value,
         {:ok, date} <- Date.from_iso8601(value),
         iso = Date.to_iso8601(date),
         true <- iso >= @baseline do
      iso
    else
      _ -> nil
    end
  end

  defp date(_value), do: nil
end
