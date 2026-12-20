defmodule AttentionServer.ClientAPI.BrowserAccounts do
  @moduledoc """
  `GET /v2/browser-accounts`: the Hosted accounts signed in in this browser
  (docs/client-api-v2.md §4).

  It reads every Harklight cookie rather than one principal, so it also answers
  when the newest sign-in has signed out. It also gives the newest sign-in its
  own per-person cookie, which keeps that account signed in when another one
  signs in.
  """

  import Plug.Conn

  alias AttentionServer.{BrowserAuth, Relay}
  alias AttentionServer.ClientAPI.{Errors, SharedCapability}

  def read(conn, relay) do
    conn = put_resp_header(conn, "cache-control", "no-store")
    {newest, named} = BrowserAuth.all_cookies(conn)

    with {:ok, capability} <- SharedCapability.parse(conn),
         {:ok, %{accounts: accounts, copy: copy}} <-
           Relay.browser_accounts(
             relay,
             newest && BrowserAuth.hash(newest),
             for({person, value} <- named, do: {person, BrowserAuth.hash(value)}),
             capability
           ) do
      conn
      |> keep_signed_in(copy, newest)
      |> Errors.send_json(200, %{"accounts" => accounts})
    else
      {:error, token, field} -> Errors.send_error(conn, token, field: field)
      {:error, :disabled} -> Errors.send_error(conn, "not_found")
      _ -> Errors.send_error(conn, "retry_later")
    end
  catch
    :exit, _ -> Errors.send_error(conn, "retry_later")
  end

  defp keep_signed_in(conn, nil, _cookie), do: conn

  defp keep_signed_in(conn, person, cookie),
    do: BrowserAuth.put_cookie(conn, cookie, true, BrowserAuth.account_cookie(person))
end
