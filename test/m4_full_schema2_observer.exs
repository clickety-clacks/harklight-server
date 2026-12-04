defmodule M4FullSchema2Observer do
  alias AttentionServer.{CompatibilityScenarios, JSON}
  alias AttentionServer.ClientAPI.Router

  def run(fixture, manifest, opts) do
    false = Map.has_key?(fixture, :response_filter)
    fixture = Map.put(fixture, :transport, fn conn, _ -> Router.call(conn, opts) end)
    before = :crypto.hash(:sha256, :erlang.term_to_binary(manifest))
    strict = capture(fn -> CompatibilityScenarios.verify(nil, fixture, manifest) end)
    observations = Enum.map(manifest["observations"], fn row ->
      capture(fn ->
        conn = request(fixture, opts, String.to_existing_atom(row["role"]), :get, row["path"], "", row["headers"])
        compare(row["role"] <> " " <> row["path"], row["body"], conn)
      end)
    end)
    baseline = capture(fn ->
      {items, pages} = pages(fixture, opts, "/v2/inbox?limit=1", [], [], 0)
      %{expected: manifest["baseline_final"]["items"], actual: items,
        differences: CompatibilityScenarios.differences(manifest["baseline_final"]["items"], items), pages: pages}
    end)
    catchup = capture(fn ->
      conn = request(fixture, opts, :phone, :get, "/v2/changes?after=0&limit=1000", "",
        [{"last-event-id", to_string(manifest["saved_cursor"])}])
      compare("Last-Event-ID catchup", manifest["catchup"], conn)
    end)
    replay = for {name, retry} <- [{"send", manifest["send_retry"]}, {"receipt", manifest["retry"]}], into: %{} do
      {name, capture(fn ->
        conn = request(fixture, opts, :agent, :post, retry["path"], JSON.encode!(retry["body"]),
          [{"content-type", "application/json"}, {"idempotency-key", retry["key"]}])
        actual = decode(conn)
        expected = retry["response"]
        %{status: conn.status, expected: expected, actual: actual,
          full_differences: CompatibilityScenarios.differences(expected, actual),
          nested_differences: CompatibilityScenarios.differences(Map.delete(expected, "rev"), Map.delete(actual, "rev")),
          expected_rev: expected["rev"], actual_rev: actual["rev"],
          rev_nonregression: is_integer(actual["rev"]) and actual["rev"] >= expected["rev"],
          replayed: Plug.Conn.get_resp_header(conn, "idempotent-replayed")}
      end)}
    end
    attachment = capture(fn ->
      file = manifest["attachment"]
      conn = request(fixture, opts, :tablet, :get, "/v2/files/" <> file["file_id"], "", [])
      %{status: conn.status, bytes_equal: conn.resp_body == file["bytes"],
        expected_sha256: Base.encode16(:crypto.hash(:sha256, file["bytes"]), case: :lower),
        actual_sha256: Base.encode16(:crypto.hash(:sha256, conn.resp_body), case: :lower)}
    end)
    true = before == :crypto.hash(:sha256, :erlang.term_to_binary(manifest))
    report = %{source_commit: "8e9ff7982a6244ada2fb0711e547795f98a8a21d", strict: strict,
      bulk_seen_preparation: Process.get(:m4_bulk_seen_preparation),
      observations: observations, baseline: baseline, catchup: catchup, replay: replay,
      attachment: attachment, manifest_unchanged: true, activation: false}
    path = System.fetch_env!("M4_FULL_SCHEMA2_REPORT")
    File.write!(path, JSON.encode!(report_json(report)))
    File.chmod!(path, 0o600)
    IO.puts("M4 strict verifier outcome: " <> strict.outcome)
  end

  # Only diagnostic metadata is normalized for JSON; response bodies and the
  # original manifest remain untouched during every comparison.
  defp report_json(value) when is_map(value),
    do: Map.new(value, fn {key, item} -> {to_string(key), report_json(item)} end)
  defp report_json(value) when is_list(value), do: Enum.map(value, &report_json/1)
  defp report_json(value) when is_boolean(value) or is_nil(value), do: value
  defp report_json(value) when is_atom(value), do: %{"elixir_atom" => Atom.to_string(value)}
  defp report_json(value), do: value

  defp capture(fun) do
    try do
      %{outcome: "returned", result: fun.()}
    rescue
      error -> %{outcome: "failed", exception: inspect(error.__struct__), message: Exception.message(error),
        stack: Exception.format_stacktrace(__STACKTRACE__)}
    catch
      kind, reason -> %{outcome: "failed", kind: inspect(kind), reason: inspect(reason)}
    end
  end
  defp request(fixture, opts, role, method, path, body, headers) do
    conn = Plug.Test.conn(method, path, body)
    conn = Enum.reduce(headers, conn, fn pair, acc ->
      {key, value} = if is_tuple(pair), do: pair, else: List.to_tuple(pair)
      Plug.Conn.put_req_header(acc, key, value)
    end)
    conn |> Plug.Test.put_peer_data(%{address: {127,0,0,1}, port: 1, ssl_cert: Map.fetch!(fixture.ders, role)})
      |> Router.call(opts)
  end
  defp decode(conn) do
    {:ok, body} = JSON.decode_line(conn.resp_body <> "\n")
    body
  end
  defp compare(label, expected, conn) do
    actual = decode(conn)
    %{label: label, status: conn.status, expected: expected, actual: actual,
      differences: CompatibilityScenarios.differences(expected, actual)}
  end
  defp pages(fixture, opts, path, items, pages, n) when n < 20 do
    conn = request(fixture, opts, :phone, :get, path, "", [])
    200 = conn.status
    body = decode(conn)
    items = items ++ body["items"]
    pages = pages ++ [body]
    case body["next_page"] do
      nil -> {items, pages}
      next -> pages(fixture, opts, "/v2/inbox?limit=1&page=" <> URI.encode_www_form(next), items, pages, n+1)
    end
  end
  defp pages(_, _, _, _, _, _), do: raise("pagination did not terminate")
end
