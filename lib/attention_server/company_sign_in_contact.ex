defmodule AttentionServer.CompanySignInContact do
  @moduledoc false

  # Display metadata only. No provider, team, authentication or recovery data
  # belongs in the enrolled account response.
  def display(fields) when is_map(fields) do
    fields =
      for key <- ~w(name email),
          value = Map.get(fields, key),
          is_binary(value),
          value = String.trim(value),
          value != "",
          into: %{},
          do: {key, value}

    if map_size(fields) > 0, do: fields
  end

  def display(_), do: nil

  def projection(request) do
    case Map.fetch(request, "company_sign_in_contact") do
      :error ->
        {:ok, :unchanged}

      {:ok, nil} ->
        {:ok, {:replace, nil}}

      {:ok, fields} when is_map(fields) ->
        if Enum.all?(~w(name email), fn key ->
             not Map.has_key?(fields, key) or is_binary(fields[key])
           end), do: {:ok, {:replace, display(fields)}}, else: {:error, :invalid_request}

      _ ->
        {:error, :invalid_request}
    end
  end

  def valid_stored?(fields),
    do: is_map(fields) and map_size(fields) > 0 and display(fields) == fields

  def self_hosted(db) do
    case AttentionServer.CompanySetup.read(db) do
      {:ok, settings} ->
        display(%{"name" => settings["contact_name"], "email" => settings["contact_email"]})

      _ ->
        nil
    end
  end
end
