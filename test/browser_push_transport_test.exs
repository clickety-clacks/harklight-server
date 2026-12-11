defmodule AttentionServer.BrowserPushTransportTest do
  use ExUnit.Case, async: false
  alias AttentionServer.{BrowserPush.Transport, JSON}

  setup do
    prior = Application.get_env(:web_push, :vapid)

    on_exit(fn ->
      if prior,
        do: Application.put_env(:web_push, :vapid, prior),
        else: Application.delete_env(:web_push, :vapid)
    end)

    # Public deterministic test scalars only; no fixture or provider identity.
    private = <<0::248, 1>>
    {public, _} = :crypto.generate_key(:ecdh, :prime256v1, private)

    Application.put_env(:web_push, :vapid,
      public_key: b64(public),
      private_key: b64(private),
      subject: "mailto:fixture@example.test"
    )

    receiver_private = <<0::248, 2>>
    {receiver_public, _} = :crypto.generate_key(:ecdh, :prime256v1, receiver_private)
    auth = :binary.copy(<<3>>, 16)

    sub = %{
      "endpoint" => "https://push.example.test/send/opaque",
      "keys" => %{"p256dh" => b64(receiver_public), "auth" => b64(auth)}
    }

    %{
      public: public,
      receiver_public: receiver_public,
      private: receiver_private,
      auth: auth,
      subscription: sub
    }
  end

  defp b64(v), do: Base.url_encode64(v, padding: false)
  defp unb64(v), do: Base.url_decode64!(v, padding: false)
  defp hmac(key, value), do: :crypto.mac(:hmac, :sha256, key, value)

  test "pinned primitive output decrypts and authenticates with explicit disposable TTL", c do
    payload = %{"intent_id" => "opaque-intent"}

    request = Transport.prepare(c.subscription, payload)
    assert request.url == c.subscription["endpoint"]
    assert {"ttl", "0"} in request.headers
    assert {"content-encoding", "aes128gcm"} in request.headers
    assert {"content-type", "application/octet-stream"} in request.headers

    <<salt::binary-size(16), 4096::32, 65, ephemeral::binary-size(65), encrypted::binary>> =
      request.body

    size = byte_size(encrypted) - 16
    <<ciphertext::binary-size(size), tag::binary-size(16)>> = encrypted
    shared = :crypto.compute_key(:ecdh, ephemeral, c.private, :prime256v1)

    ikm =
      hmac(
        hmac(c.auth, shared),
        "WebPush: info" <> <<0>> <> c.receiver_public <> ephemeral <> <<1>>
      )

    prk = hmac(salt, ikm)
    cek = binary_part(hmac(prk, "Content-Encoding: aes128gcm" <> <<0, 1>>), 0, 16)
    nonce = binary_part(hmac(prk, "Content-Encoding: nonce" <> <<0, 1>>), 0, 12)

    decrypted =
      :crypto.crypto_one_time_aead(:aes_128_gcm, cek, nonce, ciphertext, <<>>, tag, false)

    assert {:ok, %{"intent_id" => "opaque-intent"} = decoded} =
             JSON.decode_line(binary_part(decrypted, 0, byte_size(decrypted) - 1) <> "\n")

    assert Map.keys(decoded) == ["intent_id"]

    assert :crypto.crypto_one_time_aead(:aes_128_gcm, cek, nonce, ciphertext, <<>>, tag, false) ==
             JSON.encode!(payload) <> <<2>>

    {_, authorization} = List.keyfind(request.headers, "authorization", 0)
    ["vapid t=" <> jwt, "k=" <> public] = String.split(authorization, ", ")
    assert public == b64(c.public)
    [header, claims, signature] = String.split(jwt, ".")

    assert {:ok, %{"aud" => "https://push.example.test", "sub" => "mailto:fixture@example.test"}} =
             JSON.decode_line(unb64(claims) <> "\n")

    <<r::256, s::256>> = unb64(signature)
    der = :public_key.der_encode(:"ECDSA-Sig-Value", {:"ECDSA-Sig-Value", r, s})
    assert :crypto.verify(:ecdsa, :sha256, header <> "." <> claims, der, [c.public, :secp256r1])
    refute request.body =~ "opaque-intent"
    refute Process.whereis(AttentionServer.BrowserPushFinch)
  end

  test "fixture provider errors never expose endpoint, keys or bodies", c do
    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert {:error, :fixture_destination_not_elected} =
                 Transport.send(
                   %{ttl: 0, provider_origins: ["https://another.example.test"]},
                   c.subscription,
                   %{"intent_id" => "private"}
                 )

        assert {:error, :browser_push_unavailable} =
                 Transport.send(
                   %{send: fn _, _ -> raise "provider secret body" end},
                   c.subscription,
                   %{}
                 )
      end)

    refute log =~ "provider secret body"
    refute log =~ c.subscription["endpoint"]
    refute log =~ c.subscription["keys"]["auth"]
  end
end
