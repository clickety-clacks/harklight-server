defmodule AttentionServer.Repository.Postgres.Profiles do
  @moduledoc false

  alias AttentionServer.ClientAPI.PeopleProfiles
  alias AttentionServer.Repository.Postgres.Attributes

  def decode(profile, nil) when profile == %{},
    do: {:ok, PeopleProfiles.default_profile(nil)}

  def decode(profile, hosted) when profile == %{} do
    case Attributes.decode(hosted) do
      {:ok, %{label: label}} -> {:ok, PeopleProfiles.default_profile(label)}
      _ -> {:error, :storage_unavailable}
    end
  end

  def decode(profile, _hosted) do
    with {:ok, profile} when is_map(profile) <- Attributes.decode(profile),
         true <- PeopleProfiles.valid?(profile) do
      {:ok, profile}
    else
      _ -> {:error, :storage_unavailable}
    end
  end
end
