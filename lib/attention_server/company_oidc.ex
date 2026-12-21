defmodule AttentionServer.CompanyOIDC do
  @moduledoc """
  OIDC adapter for the administrator's non-binding company connection test.
  Discovery, authorization and ID-token validation belong to Oidcc. No tokens
  leave this adapter. Setup tests discard identity; member callers receive only
  the validated issuer/subject for an explicitly scoped account decision.
  """

  def authorize(settings, test, callback) do
    with {:ok, context} <- context(settings),
         {:ok, url} <- Oidcc.Authorization.create_redirect_url(context, options(test, callback)) do
      {:ok, IO.iodata_to_binary(url)}
    else
      _ -> {:error, :provider_unavailable}
    end
  rescue
    _ -> {:error, :provider_unavailable}
  end

  # Setup tests intentionally discard the validated identity. Member callers
  # obtain only issuer/subject and decide account authority in their own flow.
  def complete(settings, test, callback, code) do
    with {:ok, _identity} <- authenticate(settings, test, callback, code), do: :ok
  end

  def authenticate(settings, test, callback, code) do
    with {:ok, context} <- context(settings),
         {:ok, %Oidcc.Token{id: %Oidcc.Token.Id{claims: %{"iss" => issuer, "sub" => subject}}}}
         when is_binary(issuer) and is_binary(subject) and subject != "" <-
           Oidcc.Token.retrieve(code, context, options(test, callback)) do
      {:ok, %{issuer: issuer, subject: subject}}
    else
      _ -> {:error, :provider_refused}
    end
  rescue
    _ -> {:error, :provider_refused}
  end

  defp options(test, callback) do
    %{
      redirect_uri: callback,
      scope: ["openid"],
      state: test["state"],
      nonce: test["nonce"],
      pkce_verifier: test["verifier"]
    }
  end

  defp context(settings) do
    with {:ok, {configuration, _}} <-
           Oidcc.ProviderConfiguration.load_configuration(settings["issuer"]),
         {:ok, {keys, _}} <- Oidcc.ProviderConfiguration.load_jwks(configuration.jwks_uri) do
      {:ok,
       Oidcc.ClientContext.from_manual(
         configuration,
         keys,
         settings["client_id"],
         if(settings["client_secret"] == "",
           do: :unauthenticated,
           else: settings["client_secret"]
         )
       )}
    end
  end
end
