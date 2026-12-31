defmodule AttentionServer.MixProject do
  use Mix.Project

  def project do
    [
      app: :attention_server,
      description: "Harklight Server",
      version: "0.2.106",
      elixir: "~> 1.19",
      elixirc_paths: elixirc_paths(Mix.env()),
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      releases: [attention_server: [include_erts: true, include_executables_for: [:unix]]]
    ]
  end

  # Run "mix help compile.app" to learn about applications.
  def application do
    [
      extra_applications: [:logger, :crypto, :public_key, :ssl],
      mod: {AttentionServer.Application, []}
    ]
  end

  # The test build compiles a test-only API version change into the registry.
  defp elixirc_paths(:test), do: ["lib", "support/compiled"]
  defp elixirc_paths(_env), do: ["lib"]

  # Run "mix help deps" to learn about dependencies.
  defp deps do
    [
      {:exqlite, "0.39.0"},
      {:ex_aws, "~> 2.8"},
      {:ex_aws_s3, "~> 2.6"},
      {:req, "~> 0.6.1"},
      {:sweet_xml, "~> 0.7"},
      {:ecto_sql, "~> 3.14.0"},
      {:postgrex, "~> 0.22.0"},
      {:mint, "~> 1.11.0"},
      {:web_push, "0.1.0"},
      {:plug, "~> 1.20.0"},
      {:bandit, "~> 1.14.1"},
      {:wax_, "~> 0.7.0"},
      {:oidcc, "~> 3.9.2"}
    ]
  end
end
