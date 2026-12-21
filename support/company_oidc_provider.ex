defmodule AttentionServer.CompanySetupTest.Provider do
  import Plug.Conn
  alias AttentionServer.JSON
  def init(opts), do: opts

  def call(conn, store) do
    conn = fetch_query_params(conn)
    provider = Agent.get(store, & &1)

    case conn.request_path do
      "/.well-known/openid-configuration" ->
        json(conn, %{
          "issuer" => provider.issuer,
          "authorization_endpoint" => provider.issuer <> "/authorize",
          "token_endpoint" => provider.issuer <> "/token",
          "jwks_uri" => provider.issuer <> "/keys",
          "scopes_supported" => ["openid"],
          "response_types_supported" => ["code"],
          "subject_types_supported" => ["public"],
          "id_token_signing_alg_values_supported" => ["RS256"],
          "token_endpoint_auth_methods_supported" =>
            if(provider.public, do: ["none"], else: ["client_secret_basic"]),
          "code_challenge_methods_supported" => ["S256"]
        })

      "/keys" ->
        {_, key} = JOSE.JWK.to_public_map(provider.key)
        json(conn, %{"keys" => [key]})

      "/authorize" ->
        code = AttentionServer.BrowserAuth.new_secret()
        Agent.update(store, &put_in(&1, [:codes, code], conn.query_params))

        location =
          conn.query_params["redirect_uri"] <>
            "?" <> URI.encode_query(%{"code" => code, "state" => conn.query_params["state"]})

        conn |> put_resp_header("location", location) |> send_resp(303, "")

      "/token" ->
        if gate = Map.get(provider, :token_gate) do
          send(gate, {:provider_token, self()})
          receive do: (:continue_token -> :ok)
        end

        {:ok, body, conn} = read_body(conn)
        fields = URI.decode_query(body)
        query = provider.codes[fields["code"]]

        authenticated =
          if provider.public do
            get_req_header(conn, "authorization") == [] and
              fields["client_id"] == "fixture-client" and
              not Map.has_key?(fields, "client_secret")
          else
            get_req_header(conn, "authorization") == [
              "Basic " <> Base.encode64("fixture-client:invented-secret")
            ]
          end

        if authenticated and query do
          claims = %{
            "iss" => provider.issuer,
            "sub" => Map.get(provider, :subject, "invented-admin"),
            "email" => "same@example.test",
            "aud" => "fixture-client",
            "iat" => System.os_time(:second),
            "exp" => System.os_time(:second) + 300,
            "nonce" => if(provider.refuse, do: "different-fixture-nonce", else: query["nonce"])
          }

          {_, token} =
            provider.key |> JOSE.JWT.sign(%{"alg" => "RS256"}, claims) |> JOSE.JWS.compact()

          json(conn, %{
            "access_token" => "invented-access",
            "token_type" => "Bearer",
            "id_token" => token
          })
        else
          conn
          |> put_resp_content_type("application/json")
          |> send_resp(400, JSON.encode!(%{"error" => "invalid_client"}))
        end

      _ ->
        send_resp(conn, 404, "")
    end
  end

  defp json(conn, value),
    do: conn |> put_resp_content_type("application/json") |> send_resp(200, JSON.encode!(value))
end
