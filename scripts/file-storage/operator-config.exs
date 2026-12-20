import Config

config :attention_server,
  file_storage_backends: %{
    "fixture" =>
      AttentionServer.FileStorage.S3.new(
        bucket: System.get_env("FILE_FIXTURE_BUCKET", "runtime-config-fixture"),
        endpoint: System.fetch_env!("FILE_FIXTURE_ENDPOINT"),
        region: "us-east-1",
        options: [access_key_id: "fixture", secret_access_key: "fixture"]
      )
  },
  file_storage_write_backend: "fixture"
