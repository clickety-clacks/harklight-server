defmodule AttentionServer.Clock do
  @moduledoc """
  The Server's wall clock for product time: rankings, deadlines, Chat windows,
  grace periods, retention and every recorded `at_ms`.

  The test start-up setting `ATTENTION_SERVER_TEST_CLOCK_OFFSET_MS` (config
  `:test_clock_offset_ms`) moves this clock by a fixed number of milliseconds so
  end-to-end tests can run a packaged Server at a later or earlier time. Unset,
  the offset is 0 and this is the system clock. Monotonic durations, TLS and the
  APNs provider token stay on real time.
  """

  @doc "The current product time in milliseconds since the Unix epoch."
  def now_ms, do: System.system_time(:millisecond) + offset_ms()

  @doc "The configured test offset in milliseconds, 0 when unset."
  def offset_ms, do: Application.get_env(:attention_server, :test_clock_offset_ms, 0)
end

# docs-rail test
