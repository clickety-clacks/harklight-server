import Config
require Logger

# Keep styles withheld from every delivery route until operators verify that
# the installed clients tolerate the top-level choice_styles member.
config :attention_server,
  choice_styles_held: System.get_env("ATTENTION_SERVER_CHOICE_STYLES_HELD", "true") != "false"

config :attention_server,
  account_paused_message: System.get_env("ATTENTION_SERVER_ACCOUNT_PAUSED_MESSAGE")

optional_warning = fn feature, reason ->
  Logger.warning("event=harklight_optional_feature_disabled feature=#{feature} reason=#{reason}")
end

# How long Chat stays open after a message closes, in milliseconds. Meant for
# tests that need a short window; unset keeps the 10-minute default.
case System.get_env("ATTENTION_SERVER_CHAT_WINDOW_MS") do
  nil ->
    :ok

  value ->
    case Integer.parse(value) do
      {ms, ""} ->
        config :attention_server, chat_window_ms: ms

      _ ->
        Logger.warning("event=harklight_chat_window_ms outcome=default reason=invalid")
    end
end

parse_optional_port = fn variable ->
  case System.get_env(variable) do
    nil ->
      :not_set

    value ->
      case Integer.parse(value) do
        {port, ""} when port in 0..65_535 -> {:ok, port}
        _ -> {:error, :invalid}
      end
  end
end

# Test setting, never set in production: moves the Server's product clock
# (AttentionServer.Clock) by this many milliseconds so end-to-end tests can run
# a packaged Server at a later time. Unset keeps the system clock.
case System.get_env("ATTENTION_SERVER_TEST_CLOCK_OFFSET_MS") do
  nil ->
    :ok

  value ->
    case Integer.parse(value) do
      {ms, ""} ->
        config :attention_server, test_clock_offset_ms: ms

      _ ->
        Logger.warning("event=harklight_test_clock_offset_ms outcome=default reason=invalid")
    end
end

# Test setting, never set in production: "<floor_ms>,<spacing_ms>" replaces the
# Progress reminder timings (30 minutes after an update at the earliest, then 24
# hours between reminders) so end-to-end tests can see reminders in seconds.
case System.get_env("ATTENTION_SERVER_TEST_PROGRESS_REMINDER_MS") do
  nil ->
    :ok

  value ->
    case String.split(value, ",") |> Enum.map(&Integer.parse/1) do
      [{floor, ""}, {spacing, ""}] when floor >= 0 and spacing >= 0 ->
        config :attention_server, test_progress_reminder_ms: {floor, spacing}

      _ ->
        Logger.warning("event=harklight_test_progress_reminder_ms outcome=default reason=invalid")
    end
end

parse_optional_bind = fn variable ->
  value = System.get_env(variable, "127.0.0.1")

  case :inet.parse_address(String.to_charlist(value)) do
    {:ok, address} -> {:ok, address}
    _ -> {:error, :invalid}
  end
end

min_ios_app_build =
  case System.get_env("ATTENTION_SERVER_MIN_IOS_APP_BUILD") do
    value when value in [nil, ""] ->
      nil

    value ->
      case Integer.parse(value) do
        {build, ""} when build > 0 ->
          build

        _ ->
          Logger.warning(
            "Invalid ATTENTION_SERVER_MIN_IOS_APP_BUILD; no minimum iOS app build applies"
          )

          nil
      end
  end

config :attention_server, :min_ios_app_build, min_ios_app_build

# Opt-in operator configuration. Tests and an unconfigured application do not
# start a listener or create an account. Bind addresses and ports are explicit.
server_enabled? = System.get_env("ATTENTION_SERVER_ENABLE") == "1"
backend = System.get_env("ATTENTION_SERVER_STORE_BACKEND", "sqlite")

if server_enabled? and backend not in ["sqlite", "postgres"] do
  raise "invalid ATTENTION_SERVER_STORE_BACKEND"
end

if server_enabled? and backend == "postgres" do
  config :attention_server, :postgres_server, true
end

if server_enabled? and backend == "sqlite" do
  bind = fn variable ->
    value = System.get_env(variable, "127.0.0.1")

    case :inet.parse_address(String.to_charlist(value)) do
      {:ok, address} -> address
      _ -> raise "invalid #{variable}"
    end
  end

  sandbox_key_path = System.get_env("ATTENTION_SERVER_APNS_KEY_PATH")
  sandbox_key_id = System.get_env("ATTENTION_SERVER_APNS_KEY_ID")
  production_key_path = System.get_env("ATTENTION_SERVER_APNS_PRODUCTION_KEY_PATH")
  production_key_id = System.get_env("ATTENTION_SERVER_APNS_PRODUCTION_KEY_ID")
  team_id = System.get_env("ATTENTION_SERVER_APNS_TEAM_ID")
  push_relay_url = System.get_env("ATTENTION_SERVER_PUSH_RELAY_URL")

  sandbox_values = [sandbox_key_path, sandbox_key_id]
  production_values = [production_key_path, production_key_id]
  sandbox_set = Enum.count(sandbox_values, &is_binary/1)
  production_set = Enum.count(production_values, &is_binary/1)

  profiles =
    %{"harklight-sandbox" => [key_path: sandbox_key_path, key_id: sandbox_key_id]}
    |> then(fn profiles ->
      if production_set == 2 do
        Map.put(profiles, "harklight-production",
          key_path: production_key_path,
          key_id: production_key_id
        )
      else
        profiles
      end
    end)

  apns =
    cond do
      sandbox_set == 0 and production_set == 0 and is_nil(team_id) ->
        nil

      sandbox_set == 2 and production_set in [0, 2] and is_binary(team_id) ->
        [team_id: team_id, profiles: profiles]

      true ->
        optional_warning.("push_notifications", "incomplete_configuration")
        nil
    end

  apns =
    if apns do
      case System.get_env("ATTENTION_SERVER_APNS_ATTEMPT_TIMEOUT_MS") do
        nil ->
          apns

        value ->
          case Integer.parse(value) do
            {ms, ""} when ms in 1..4_294_967_295 ->
              Keyword.put(apns, :attempt_timeout_ms, ms)

            _ ->
              Logger.warning(
                "event=harklight_apns_attempt_timeout outcome=default reason=invalid"
              )

              apns
          end
      end
    end

  # Test setting, never set in production: sends direct APNs pushes to this
  # https address instead of Apple, trusting the PEM certificates in
  # ATTENTION_SERVER_TEST_APNS_CA_FILE, so tests can capture push payloads.
  apns =
    case {apns, System.get_env("ATTENTION_SERVER_TEST_APNS_URL")} do
      {apns, url} when is_list(apns) and url not in [nil, ""] ->
        uri = URI.parse(url)

        cacerts =
          with path when path not in [nil, ""] <-
                 System.get_env("ATTENTION_SERVER_TEST_APNS_CA_FILE"),
               {:ok, pem} <- File.read(path) do
            for {:Certificate, der, _} <- :public_key.pem_decode(pem), do: der
          else
            _ -> :public_key.cacerts_get()
          end

        if uri.scheme == "https" and is_binary(uri.host) and uri.host != "" do
          Keyword.put(apns, :endpoint, %{
            address: uri.host,
            hostname: uri.host,
            port: uri.port,
            cacerts: cacerts
          })
        else
          Logger.warning("event=harklight_test_apns_url outcome=default reason=invalid")
          apns
        end

      {apns, _url} ->
        apns
    end

  {deployment_mode, deployment_mode_valid?} =
    case System.get_env("ATTENTION_SERVER_DEPLOYMENT_MODE", "self_hosted") do
      "self_hosted" ->
        {:self_hosted, true}

      "saas" ->
        {:saas, true}

      _ ->
        optional_warning.("hosted_account", "invalid_deployment_mode")
        {:invalid, false}
    end

  {upload_cap, upload_cap_valid?} =
    case System.get_env("ATTENTION_SERVER_UPLOAD_CAP_BYTES", "none") do
      "none" ->
        {:none, true}

      value ->
        case Integer.parse(value) do
          {cap, ""} when cap > 0 ->
            {cap, true}

          _ ->
            optional_warning.("hosted_account", "invalid_upload_cap")
            {:none, false}
        end
    end

  enrollment =
    with {:ok, port} <- parse_optional_port.("ATTENTION_SERVER_ENROLL_PORT"),
         {:ok, ip} <- parse_optional_bind.("ATTENTION_SERVER_ENROLL_BIND") do
      {:enabled, port, ip}
    else
      _ ->
        optional_warning.("device_enrollment", "invalid_listener_configuration")
        :disabled
    end

  server_opts = [
    store_path: System.fetch_env!("ATTENTION_SERVER_STORE_PATH"),
    certfile: System.fetch_env!("ATTENTION_SERVER_CERTFILE"),
    keyfile: System.fetch_env!("ATTENTION_SERVER_KEYFILE"),
    cacertfile: System.fetch_env!("ATTENTION_SERVER_CACERTFILE"),
    port: System.fetch_env!("ATTENTION_SERVER_PORT") |> String.to_integer(),
    ip: bind.("ATTENTION_SERVER_BIND"),
    owner_port: System.fetch_env!("ATTENTION_SERVER_OWNER_PORT") |> String.to_integer(),
    owner_ip: bind.("ATTENTION_SERVER_OWNER_BIND"),
    join_name: System.get_env("ATTENTION_SERVER_JOIN_NAME"),
    deployment_mode: deployment_mode,
    shared_messages: deployment_mode_valid? and System.get_env("ATTENTION_SERVER_SHARED_MESSAGES") == "1",
    groups: deployment_mode_valid? and System.get_env("ATTENTION_SERVER_SHARED_MESSAGES") == "1" and
      System.get_env("ATTENTION_SERVER_GROUPS") == "1",
    jev_endpoint: System.get_env("ATTENTION_SERVER_JEV_ENDPOINT"),
    jev_model: System.get_env("ATTENTION_SERVER_JEV_MODEL"),
    jev_score_record_path: System.get_env("ATTENTION_SERVER_JEV_SCORE_RECORD_PATH"),
    feature_flags_path: System.get_env("ATTENTION_SERVER_FEATURE_FLAGS_PATH"),
    upload_cap: upload_cap,
    sign_in_s1: System.get_env("ATTENTION_SERVER_SIGN_IN_S1") == "1",
    hosted_phone_configure: System.get_env("ATTENTION_SERVER_HOSTED_PHONE_CONFIGURE_ENABLED") == "1",
    native_passkeys: System.get_env("ATTENTION_SERVER_NATIVE_PASSKEYS") == "1",
    # Temporary flag (docs/feature-flags.md): Seen, unseen badge, Progress reminders.
    progress_seen: System.get_env("ATTENTION_SERVER_PROGRESS_SEEN", "1") == "1",
    # Temporary flag (docs/feature-flags.md): people, invitations and administrators.
    people: System.get_env("ATTENTION_SERVER_PEOPLE") in [nil, "1"],
    hosted_sign_in_methods:
      (case System.get_env("ATTENTION_SERVER_HOSTED_SIGN_IN_METHODS") do
         nil -> nil
         value -> value |> String.split(",", trim: true) |> Enum.map(&String.trim/1)
       end),
    auth_migration_devices:
      System.get_env("ATTENTION_SERVER_AUTH_MIGRATION_DEVICES", "")
      |> String.split(",", trim: true)
      |> Enum.map(&String.trim/1)
  ]

  server_opts =
    case enrollment do
      {:enabled, port, ip} ->
        Keyword.merge(server_opts, enrollment_enabled: true, enroll_port: port, enroll_ip: ip)

      :disabled ->
        Keyword.put(server_opts, :enrollment_enabled, false)
    end

  server_opts =
    case System.get_env("ATTENTION_SERVER_PUBLIC_BASE_URL") do
      nil -> server_opts
      url -> Keyword.put(server_opts, :public_base_url, url)
    end

  hosted_port = parse_optional_port.("ATTENTION_SERVER_HOSTED_PORT")

  server_opts =
    case {deployment_mode, System.get_env("ATTENTION_SERVER_FIRST_AGENT_SOCKET")} do
      {:saas, "/" <> path} when path != "" ->
        Keyword.put(server_opts, :first_agent_socket, "/" <> path)

      _ ->
        server_opts
    end

  hosted_address_vars = [
    hosted_sign_in_url: "ATTENTION_SERVER_HOSTED_SIGN_IN_URL",
    hosted_sign_out_url: "ATTENTION_SERVER_HOSTED_SIGN_OUT_URL",
    hosted_account_url: "ATTENTION_SERVER_HOSTED_ACCOUNT_URL"
  ]

  hosted_addresses_requested? =
    Enum.any?(hosted_address_vars, fn {_key, variable} ->
      not is_nil(System.get_env(variable))
    end)

  hosted_test_account = System.get_env("ATTENTION_SERVER_HOSTED_TEST_ACCOUNT")

  hosted_settings_requested? =
    hosted_port != :not_set or hosted_addresses_requested? or not is_nil(hosted_test_account)

  hosted_settings_available? =
    deployment_mode_valid? and deployment_mode == :saas and upload_cap_valid? and
      hosted_port != {:error, :invalid}

  server_opts =
    if hosted_settings_requested? and not hosted_settings_available? do
      reason =
        cond do
          not deployment_mode_valid? -> "invalid_deployment_mode"
          deployment_mode != :saas -> "saas_mode_required"
          not upload_cap_valid? -> "invalid_upload_cap"
          hosted_port == {:error, :invalid} -> "invalid_listener_port"
          true -> "invalid_hosted_settings"
        end

      optional_warning.("hosted_account", reason)
      server_opts
    else
      case hosted_port do
        {:ok, port} ->
          server_opts
          |> Keyword.put(:hosted_port, port)
          |> Keyword.put(:hosted_test_account, hosted_test_account)

        :not_set ->
          server_opts

        {:error, :invalid} ->
          server_opts
      end
      |> then(fn opts ->
        if hosted_settings_available? do
          Enum.reduce(hosted_address_vars, opts, fn {key, variable}, acc ->
            case System.get_env(variable) do
              nil -> acc
              url -> Keyword.put(acc, key, url)
            end
          end)
        else
          opts
        end
      end)
    end

  dashboard_port = parse_optional_port.("ATTENTION_SERVER_DASHBOARD_PORT")

  dashboard =
    if not deployment_mode_valid? do
      if dashboard_port != :not_set,
        do: optional_warning.("dashboard", "invalid_deployment_mode")

      nil
    else
      case dashboard_port do
        :not_set ->
          nil

        {:ok, port} ->
          owner_person =
            if deployment_mode == :saas do
              {:ok, nil}
            else
              case System.get_env("ATTENTION_SERVER_DASHBOARD_OWNER_PERSON") do
                value when is_binary(value) and value != "" -> {:ok, value}
                _ -> {:error, :missing_owner}
              end
            end

          skill_path = System.get_env("ATTENTION_SERVER_DASHBOARD_SKILL_PATH")
          # There is no default URL or build. Leave unset while closed; set it
          # only after the Client hold is lifted, the selected external build
          # is eligible and passes the no-crash check, Apple's first external
          # review passes, the tester limit is set and the product owner opens
          # the beta.
          hosted_testflight_url =
            if deployment_mode == :saas do
              System.get_env("ATTENTION_SERVER_HOSTED_TESTFLIGHT_URL")
            end

          with {:ok, ip} <- parse_optional_bind.("ATTENTION_SERVER_DASHBOARD_BIND"),
               {:ok, owner_person} <- owner_person,
               true <- is_binary(skill_path) and skill_path != "" do
            [
              port: port,
              ip: ip,
              owner_person: owner_person,
              setup_secret_sha256: System.get_env("ATTENTION_SERVER_SETUP_SECRET_SHA256"),
              certfile:
                System.get_env("ATTENTION_SERVER_DASHBOARD_CERTFILE") ||
                  Keyword.fetch!(server_opts, :certfile),
              keyfile:
                System.get_env("ATTENTION_SERVER_DASHBOARD_KEYFILE") ||
                  Keyword.fetch!(server_opts, :keyfile),
              skill_path: skill_path,
              skill_path_saas: System.get_env("ATTENTION_SERVER_DASHBOARD_SKILL_PATH_SAAS"),
              hosted_testflight_url: hosted_testflight_url
            ]
          else
            _ ->
              optional_warning.("dashboard", "invalid_or_incomplete_configuration")
              nil
          end

        {:error, :invalid} ->
          optional_warning.("dashboard", "invalid_listener_port")
          nil
      end
    end

  server_opts =
    if dashboard, do: Keyword.put(server_opts, :dashboard, dashboard), else: server_opts

  # Browser and Mac notifications (Web Push). All four settings together turn
  # it on; none leaves it off. See SELF_HOST.md.
  browser_push_values =
    Enum.map(
      [
        "ATTENTION_SERVER_BROWSER_PUSH_VAPID_PUBLIC_KEY",
        "ATTENTION_SERVER_BROWSER_PUSH_VAPID_PRIVATE_KEY_PATH",
        "ATTENTION_SERVER_BROWSER_PUSH_VAPID_SUBJECT",
        "ATTENTION_SERVER_BROWSER_PUSH_PROVIDER_ORIGINS"
      ],
      &System.get_env/1
    )

  browser_push =
    case Enum.map(browser_push_values, &if(&1 == "", do: nil, else: &1)) do
      [nil, nil, nil, nil] ->
        nil

      [public_key, private_key_path, subject, origins]
      when public_key not in [nil, ""] and private_key_path not in [nil, ""] and
             subject not in [nil, ""] and is_binary(origins) ->
        case origins |> String.split(",", trim: true) |> Enum.map(&String.trim/1) do
          [_ | _] = provider_origins ->
            %{
              public_key: public_key,
              private_key_path: private_key_path,
              subject: subject,
              provider_origins: provider_origins
            }

          [] ->
            optional_warning.("browser_push", "incomplete_configuration")
            nil
        end

      _ ->
        optional_warning.("browser_push", "incomplete_configuration")
        nil
    end

  server_opts =
    if browser_push, do: Keyword.put(server_opts, :browser_push, browser_push), else: server_opts

  server_opts =
    if push_relay_url not in [nil, ""],
      do: Keyword.put(server_opts, :push_relay_url, push_relay_url),
      else: server_opts

  config :attention_server,
         :server,
         if(apns, do: Keyword.put(server_opts, :apns, apns), else: server_opts)
end

# Default-off task storage rollout, independent of message-body rendering.
# The external operator Config file
# can retain named backends when changing the selected write backend.
config :attention_server, task_files: System.get_env("ATTENTION_SERVER_TASK_FILES") == "1"
config :attention_server, message_files: System.get_env("ATTENTION_SERVER_MESSAGE_FILES") == "1"
if file_storage_config = System.get_env("ATTENTION_SERVER_FILE_STORAGE_CONFIG") do
  for {app, values} <- Config.Reader.read!(file_storage_config, env: config_env(), target: config_target()) do
    config app, values
  end
end
