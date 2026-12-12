defmodule AttentionServer.BrowserPush.Transport do
  @moduledoc false
  alias AttentionServer.{JSON, PushHTTP}

  def configure(nil), do: :ok

  # Deployment configuration: the private key is read from its file here, never
  # carried in application config. It must belong to the configured public key.
  def configure(%{public_key: public, private_key_path: path, subject: subject}) do
    with {:ok, bytes} <- File.read(path),
         private = String.trim(bytes),
         {:ok, scalar} <- Base.url_decode64(private, padding: false),
         {:ok, expected} <- Base.url_decode64(public, padding: false),
         {^expected, _} <- :crypto.generate_key(:ecdh, :prime256v1, scalar) do
      Application.put_env(:web_push, :vapid,
        public_key: public,
        private_key: private,
        subject: subject
      )

      :ok
    else
      _ -> {:error, :invalid_browser_push}
    end
  rescue
    _ -> {:error, :invalid_browser_push}
  end

  def configure(%{public_key: _}), do: :ok

  def enabled?(%{send: send}) when is_function(send, 2), do: true
  def enabled?(%{private_key_path: _, provider_origins: [_ | _]}), do: true
  def enabled?(_), do: false

  def send(config, subscription, payload) do
    case config do
      %{send: send} when is_function(send, 2) ->
        send.(subscription, payload)

      %{provider_origins: origins} ->
        if WebPush.Vapid.audience_for(subscription["endpoint"]) in origins do
          request = prepare(subscription, payload)
          http(request, Map.get(config, :cacerts))
        else
          {:error, :provider_origin_not_allowed}
        end
    end
  rescue
    _ -> {:error, :browser_push_unavailable}
  catch
    _, _ -> {:error, :browser_push_unavailable}
  end

  # Crypto and VAPID come from the pinned library. Never use its logging sender.
  def prepare(subscription, payload) do
    endpoint = subscription["endpoint"]

    %{
      url: endpoint,
      headers: [
        {"content-encoding", "aes128gcm"},
        {"content-type", "application/octet-stream"},
        {"ttl", "86400"},
        {"authorization", WebPush.Vapid.authorization_header(endpoint)}
      ],
      body:
        WebPush.Encryption.encrypt(
          JSON.encode!(payload),
          subscription["keys"]["p256dh"],
          subscription["keys"]["auth"]
        )
    }
  end

  defp http(%{url: url, headers: headers, body: body}, cacerts) do
    uri = URI.parse(url)
    path = (uri.path || "/") <> if(uri.query, do: "?" <> uri.query, else: "")

    with {:ok, conn} <-
           Mint.HTTP.connect(:https, uri.host, uri.port,
             mode: :passive,
             timeout: 10_000,
             transport_opts:
               [supported_groups: AttentionServer.TLS.groups()] ++
                 if(cacerts, do: [cacerts: cacerts], else: [])
           ) do
      try do
        with {:ok, conn, ref} <- Mint.HTTP.request(conn, "POST", path, headers, body),
             {:ok, _conn, status, _headers, _body} <- PushHTTP.receive_response(conn, ref, 20_000) do
          case status do
            n when n in [200, 201, 202, 204] -> :ok
            n when n in [404, 410] -> {:error, :gone}
            _ -> {:error, :provider_refused}
          end
        else
          _ -> {:error, :transport_unavailable}
        end
      after
        Mint.HTTP.close(conn)
      end
    else
      _ -> {:error, :transport_unavailable}
    end
  end
end
