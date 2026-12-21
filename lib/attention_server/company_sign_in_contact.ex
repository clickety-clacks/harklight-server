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

  def self_hosted(db) do
    case AttentionServer.CompanySetup.read(db) do
      {:ok, settings} ->
        display(%{"name" => settings["contact_name"], "email" => settings["contact_email"]})

      _ ->
        nil
    end
  end
end
