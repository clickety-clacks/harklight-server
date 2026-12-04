defmodule AttentionServer.BrowserOrigin do
  @moduledoc """
  The exact origin browser requests must come from: the configured public
  origin when the server sits behind a front end (`:expected_origin`),
  otherwise this listener's own `https` host and port. Used by the dashboard's
  form, join and sign-in checks and by the client API's write-origin check.
  """

  @spec expected(Plug.Conn.t(), map()) :: String.t()
  def expected(_conn, %{expected_origin: origin}) when is_binary(origin), do: origin

  def expected(conn, _opts) do
    if conn.port == 443,
      do: "https://" <> conn.host,
      else: "https://" <> conn.host <> ":" <> Integer.to_string(conn.port)
  end

  @doc "Whether the request carries exactly one `Origin` header equal to `expected/2`."
  @spec exact?(Plug.Conn.t(), map()) :: boolean()
  def exact?(conn, opts), do: Plug.Conn.get_req_header(conn, "origin") == [expected(conn, opts)]

  def normalize(nil), do: nil

  def normalize(url) when is_binary(url) do
    case URI.parse(url) do
      %URI{scheme: "https", host: host, port: port, userinfo: nil, query: nil, fragment: nil} =
          uri
      when is_binary(host) and is_integer(port) and port in 1..65_535 and
             uri.path in [nil, "", "/"] ->
        if Regex.match?(~r/\A[a-zA-Z0-9][a-zA-Z0-9.-]{0,252}\z/, host) do
          if port == 443, do: "https://#{host}", else: "https://#{host}:#{port}"
        else
          :invalid
        end

      _ ->
        :invalid
    end
  end

  def normalize(_), do: :invalid
end
