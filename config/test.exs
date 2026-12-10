import Config

# Every keyed commit in tests proves the per-address verdict equals the
# whole-state verdict.
config :attention_server, keyed_validation: :both

# A test-only API version change (support/compiled/api_version_test_change.ex),
# registered after the real ones, so tests exercise every translation hook.
config :attention_server, api_version_test_changes: [AttentionServer.ApiVersions.TestChange]
