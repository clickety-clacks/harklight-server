defmodule AttentionServer.ApiVersions.TestChange do
  @moduledoc false
  # A test-only API version, compiled into the test build only (mix.exs,
  # config/test.exs). Its translations touch only marked data, so every other
  # test sees the API unchanged:
  #
  # - an older path, GET /v2/api-version-test/me, serves /v2/me;
  # - a request member `api_version_test_token` is read as `token`;
  # - an item titled "api-version-test" gains `"api_version_test": "older"`;
  # - a push whose alert title is "api-version-test" gets an older body.
  #
  # When the test creates the public ETS table named after this module, each
  # request body it translates is recorded there as {:request, operation, body}.

  @behaviour AttentionServer.ApiVersions.Change

  @marker "api-version-test"

  @impl true
  def version, do: "2099-01-01"

  @impl true
  def summary, do: "Test-only change exercising every translation hook."

  @impl true
  def older_routes,
    do: [{"GET", ["api-version-test", "me"], {AttentionServer.ClientAPI.Reads, :get_me}}]

  @impl true
  def older_request(operation, body) do
    if :ets.whereis(__MODULE__) != :undefined,
      do: :ets.insert(__MODULE__, {:request, operation, body})

    case body do
      %{"api_version_test_token" => token} ->
        body |> Map.delete("api_version_test_token") |> Map.put("token", token)

      _ ->
        body
    end
  end

  @impl true
  def older(:item, %{"message" => %{"title" => @marker}} = item), do: Map.put(item, "api_version_test", "older")

  def older(:push, %{alert: %{"title" => @marker} = alert} = claim),
    do: %{claim | alert: Map.put(alert, "body", "shaped for an older build")}

  def older(_kind, resource), do: resource
end
