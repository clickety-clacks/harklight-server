defmodule AttentionServer.BrowserPush.Transport do
  @moduledoc false
  alias AttentionServer.{JSON, PushHTTP}

  def configure(nil), do: :ok

  def configure(%{vapid_file: path, public_key: public, ttl: 0}) do
    with {:ok, bytes} <- File.read(path),
         {:ok, %{"public_key" => ^public, "private_key" => private, "subject" => subject}} <-
           JSON.decode_line(bytes <> "\n") do
      Application.put_env(:web_push, :vapid,
        public_key: public,
        private_key: private,
        subject: subject
      )

      :ok
    else
      _ -> {:error, :invalid_browser_push_fixture}
    end
  end

  def configure(%{public_key: _}), do: :ok

  def enabled?(%{send: send}) when is_function(send, 2), do: true
  def enabled?(%{vapid_file: _, ttl: 0, provider_origins: [_ | _]}), do: true
  def enabled?(_), do: false

  def send(config, subscription, payload) do
    case config do
      %{send: send} when is_function(send, 2) ->
        send.(subscription, payload)

      %{ttl: 0, provider_origins: origins} ->
        if WebPush.Vapid.audience_for(subscription["endpoint"]) in origins do
          request = prepare(subscription, payload)
          http(request)
        else
          {:error, :fixture_destination_not_elected}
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
        {"ttl", "0"},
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

  defp http(%{url: url, headers: headers, body: body}) do
    uri = URI.parse(url)
    path = (uri.path || "/") <> if(uri.query, do: "?" <> uri.query, else: "")

    with {:ok, conn} <-
           Mint.HTTP.connect(:https, uri.host, uri.port,
             mode: :passive,
             timeout: 10_000,
             transport_opts: [supported_groups: AttentionServer.TLS.groups()]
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
