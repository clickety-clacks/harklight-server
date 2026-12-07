defmodule AttentionServer.CLIHelpTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureIO
  alias AttentionServer.CLI

  test "top-level help aliases show the packaged usage" do
    for flag <- ["help", "--help", "-h"] do
      assert capture_io(fn -> assert :ok = CLI.run([flag]) end) ==
               "harklight operator|enroll|owner|device|store ...; see SELF_HOST.md\n"
    end
  end

  test "subcommand usage errors point to the packaged guide" do
    for command <- ~w(operator enroll owner device) do
      assert_raise RuntimeError, ~r/see SELF_HOST\.md$/, fn ->
        CLI.run([command, "--help"])
      end
    end
  end
end
