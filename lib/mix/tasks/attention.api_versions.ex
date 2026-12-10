defmodule Mix.Tasks.Attention.ApiVersions do
  @moduledoc """
  Regenerate the changelog in `docs/api-versions.md` from each registered
  version change's `summary/0`.

      mix attention.api_versions

  Run it in the same change that adds a version.
  """

  use Mix.Task
  @shortdoc "Regenerate the API version changelog in docs/api-versions.md"

  @path "docs/api-versions.md"
  @start "<!-- changelog:start -->"
  @finish "<!-- changelog:end -->"

  @impl true
  def run(_args) do
    Mix.Task.run("compile")
    alias AttentionServer.ApiVersions

    entries =
      ApiVersions.changes()
      |> Enum.reverse()
      |> Enum.map(&"- **`#{&1.version()}`**: #{&1.summary()}")

    changelog =
      Enum.join(entries ++ ["- **`#{ApiVersions.baseline()}`** (baseline): the API as every Server before versioning serves it (0.2.50 and earlier)."], "\n")

    doc = File.read!(@path)
    [before, rest] = String.split(doc, @start, parts: 2)
    [_old, after_block] = String.split(rest, @finish, parts: 2)
    File.write!(@path, before <> @start <> "\n" <> changelog <> "\n" <> @finish <> after_block)
    Mix.shell().info("Updated #{@path}")
  end
end
