defmodule AttentionServer.PostgresServer.HandoffTest do
  use ExUnit.Case, async: true

  alias AttentionServer.JSON
  alias AttentionServer.PostgresServer.Handoff

  @commit String.duplicate("a", 40)
  @archive String.duplicate("b", 64)
  @invocation String.duplicate("c", 32)

  setup do
    root = Path.join(System.tmp_dir!(), "postgres-serve-#{System.unique_integer([:positive])}")
    File.mkdir!(root)
    File.chmod!(root, 0o700)
    on_exit(fn -> File.rm_rf!(root) end)

    identity = Path.join(root, "serve-identity.json")
    candidate = %{"source_commit" => @commit, "version" => "0.2.40", "archive_sha256" => @archive}
    publication = %{"serve_mode" => "isolated", "import_id" => "fixture"}

    cutoff = %{
      "contract_version" => 1,
      "possibly_served" => true,
      "publication" => publication,
      "candidate" => candidate
    }

    File.write!(identity, JSON.encode!(cutoff))
    File.chmod!(identity, 0o600)
    build = Path.join(root, "BUILD_INFO")
    File.write!(build, "source_commit=#{@commit}\nversion=0.2.40\n")
    ready = Path.join(root, "ready.json")

    env = %{
      "ATTENTION_SERVER_POSTGRES_SERVE_MODE" => "isolated",
      "ATTENTION_SERVER_POSTGRES_IDENTITY_FILE" => identity,
      "ATTENTION_SERVER_POSTGRES_READY_FILE" => ready,
      "INVOCATION_ID" => @invocation
    }

    %{env: env, build: build, ready: ready, identity: identity, cutoff: cutoff}
  end

  test "checks mode, durable cutoff and actual package before returning an acknowledgement plan",
       ctx do
    assert {:ok, _} = Handoff.load(ctx.env, ctx.build)
    env = Map.delete(ctx.env, "ATTENTION_SERVER_POSTGRES_SERVE_MODE")
    assert {:error, :postgres_isolated_mode_required} = Handoff.load(env, ctx.build)
    env = Map.delete(ctx.env, "INVOCATION_ID")
    File.write!(ctx.ready, "stale")
    assert {:error, :postgres_ready_file_unavailable} = Handoff.load(env, ctx.build)
    refute File.exists?(ctx.ready)

    File.write!(ctx.build, "source_commit=#{@commit}\nversion=0.2.39\n")
    File.write!(ctx.ready, "stale")
    assert {:error, :postgres_candidate_build_mismatch} = Handoff.load(ctx.env, ctx.build)
    refute File.exists?(ctx.ready)

    File.write!(ctx.identity, JSON.encode!(%{ctx.cutoff | "possibly_served" => false}))
    File.write!(ctx.ready, "stale")
    assert {:error, :postgres_cutoff_missing_or_invalid} = Handoff.load(ctx.env, ctx.build)
    refute File.exists?(ctx.ready)
  end

  test "invalidates the stale response and publishes a private receipt for this invocation",
       ctx do
    File.write!(ctx.ready, "stale")
    assert {:ok, plan} = Handoff.load(ctx.env, ctx.build)
    refute File.exists?(ctx.ready)

    start_supervised!({Handoff, plan})
    assert {:ok, receipt} = JSON.decode_line(File.read!(ctx.ready))

    assert receipt == %{
             "contract_version" => 1,
             "backend" => "postgres",
             "pid" => String.to_integer(System.pid()),
             "invocation_id" => @invocation,
             "publication" => ctx.cutoff["publication"],
             "candidate" => ctx.cutoff["candidate"]
           }

    assert Bitwise.band(File.stat!(ctx.ready).mode, 0o777) == 0o600
    assert :ok = stop_supervised(Handoff)
    refute File.exists?(ctx.ready)
    assert {:ok, original} = JSON.decode_line(File.read!(ctx.identity) <> "\n")
    assert original == ctx.cutoff
  end
end
