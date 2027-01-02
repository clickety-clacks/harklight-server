defmodule AttentionServer.ClientAPI.Reads do
  @moduledoc """
  The client API v2 reads (docs/client-api-v2.md §4): the inbox, one item, an
  item's entries, settings and files.

  Each read runs in one relay call, so the resources and the position (`rev`)
  it reports come from the same serialized state. Read results are plain maps;
  the HTTP layer encodes them and sets `ETag` with `etag/1`.

  Results are `{:ok, body}`, or `{:error, token}` / `{:error, token, field}`
  with a token from the contract's closed error list.

  The `who` argument of each read is the request's principal: a map with
  `kind: :device` and the device `key`, or `kind: :browser` with `person`, the
  owner `key`, `owner_revision` and `session_id` (the router's
  `ClientAPI.Principal`). A bare device key is accepted too.
  """

  @behaviour AttentionServer.ClientAPI.Routes

  import Plug.Conn

  alias AttentionServer.{
    ChangeLog,
    ConversationFiles,
    Engine,
    FeatureFlags,
    ImportanceFeedback,
    JSON,
    LargeData,
    Relay,
    SharedMessages,
    UI1
  }

  alias AttentionServer.ClientAPI.{Context, Errors, PeopleProfiles, Projection, Resources, Search, SharedAttachments, SharedCapability, SharedContinuation, SharedReads}
  alias AttentionServer.ClientAPI.Auth
  alias AttentionServer.Repository.RecipientItems
  alias AttentionServer.Repository.Postgres.{DeviceInbox, DeviceMe, EntryViews, Identities, Settings, SharedAccess, SharedFeed, SharedItems, SharedSummary, Transaction, Uploads}
  alias AttentionServer.Migration.PrepareBulkSeen

  # The client features still behind an operator flag at 0.2 (contract §4).
  @client_features ~w(server_matched_push_routing priority_level_editing message_files)
  @retention_days 30

  @default_limit 50
  @max_limit 200
  @search_kinds [:agent, :device, :browser]

  ## Routes (mounted by ClientAPI.Router)

  @impl true
  def routes do
    [
      {"GET", ["inbox"], :get_inbox},
      {"GET", ["search"], :get_search},
      {"GET", ["items", :item_id], :get_item},
      {"GET", ["items", :item_id, "entries"], :get_entries},
      {"GET", ["items", :item_id, "revisions", :n], :get_revision},
      {"GET", ["settings"], :get_settings},
      {"GET", ["me"], :get_me},
      {"GET", ["files", :file_id], :get_file}
    ]
  end

  @doc false
  def get_inbox(conn, %Context{} = ctx) do
    conn = fetch_query_params(conn)
    params = query(conn, ~w(limit page))

    case SharedCapability.parse(conn) do
      {:ok, %{shared?: false}} ->
        if String.starts_with?(params["page"] || "", "s."),
          do: respond(conn, {:error, :cursor_expired}),
          else: respond(conn, inbox(ctx.relay, ctx.principal, params))

      {:ok, %{shared?: true} = capability} ->
        respond(conn, call(ctx.relay, {:shared_inbox, ctx.principal, params, capability}))

      error ->
        respond(conn, error)
    end
  end

  @doc false
  def get_postgres_inbox(conn, %Context{} = ctx, mode) do
    result =
      postgres_recipient_read(conn, {:certificate, mode}, fn principal, capability ->
        with :ok <- SharedAccess.check(principal.person, capability, ctx.shared_features),
             do: postgres_ordinary_inbox(conn, principal, capability)
      end)

    respond_streamed(conn, result)
  end

  defp postgres_ordinary_inbox(conn, principal, %{shared?: true} = capability) do
    params = conn |> fetch_query_params() |> query(~w(limit page))

    with :ok <- Transaction.require_active(),
         {:ok, limit} <- limit(params) do
      SharedFeed.inbox(principal, capability, limit, params["page"])
    else
      {:error, :postgres_not_active} -> {:error, :unsupported}
      error -> error
    end
  end

  defp postgres_ordinary_inbox(conn, principal, %{shared?: false}) do
    params = conn |> fetch_query_params() |> query(~w(limit page))

    if String.starts_with?(params["page"] || "", "s.") do
      {:error, :cursor_expired}
    else
      with {:ok, limit} <- limit(params),
           {:ok, after_key} <- page(params),
           {:ok, {head, items, counts, next_key}} <-
             DeviceInbox.read(principal, after_key, limit) do
        {:ok, inbox_body(head, items, counts, next_key)}
      end
    end
  end

  defp inbox_body(position, items, counts, next_key) do
    body = %{"rev" => position, "items" => items, "counts" => counts}

    if next_key,
      do: Map.put(body, "next_page", "p" <> Base.url_encode64(next_key, padding: false)),
      else: body
  end

  @doc false
  def get_search(conn, %Context{principal: %{kind: kind} = principal} = ctx)
      when kind in @search_kinds do
    conn = fetch_query_params(conn)
    fields = if kind == :browser, do: ~w(q page), else: ~w(q sender message_id state session memento limit page)
    params = query(conn, fields)

    capability =
      case SharedCapability.parse(conn) do
        {:ok, capability} -> capability
        _ -> %{shared?: false}
      end

    conn
    |> Plug.Conn.put_resp_header("harklight-account-search", "1")
    |> respond(search(ctx.relay, principal, params, capability))
  end

  def get_search(conn, %Context{}), do: Errors.send_error(conn, "not_found")

  defp search(relay, who, params, capability) do
    with {:ok, filters, limit} <- Search.query(params),
         {:ok, principal, current_high, position} <- call(relay, {:search_snapshot, who}),
         binding = Search.binding(principal, filters),
         {:ok, high, before} <- Search.position(params["page"], current_high, binding),
         {:ok, matches} <-
           Search.matches(filters, before, limit, fn sequence ->
             call(relay, {:search_candidates, who, position, sequence, filters})
           end),
         {:ok, items} <- call(relay, {:search_items, who, position, matches}),
         {:ok, shared} <- search_shared_item(relay, who, params["page"], filters, capability) do
      Search.response(position, items, filters, %{limit: limit, high: high, binding: binding, shared: shared})
    end
  end

  # A q that is the person's visible shared item ID finds that item on the
  # first page, as item reads would show it.
  defp search_shared_item(relay, who, nil, filters, %{shared?: true} = capability) do
    case Search.shared_item_id(filters) do
      nil -> {:ok, nil}
      id -> call(relay, {:search_shared_item, who, id, capability})
    end
  end

  defp search_shared_item(_relay, _who, _page, _filters, _capability), do: {:ok, nil}

  @doc false
  def get_item(conn, %Context{} = ctx) do
    SharedReads.respond(conn, ctx, :person, :summary, fn ->
      respond(conn, item(ctx.relay, ctx.principal, ctx.params.item_id))
    end)
  end

  @doc false
  def get_postgres_item(conn, %Context{params: %{item_id: item}} = ctx, auth \\ :web) do
    result =
      postgres_item_read(conn, ctx, auth, fn principal ->
        RecipientItems.item(:postgres, postgres_render_principal(principal), item)
      end)

    respond_streamed(conn, result)
  end

  @doc false
  def get_postgres_shared_item(conn, %Context{params: %{item_id: item}} = ctx, mode) do
    result = postgres_recipient_read(conn, {:certificate, mode}, fn
      %{person: person} = principal, %{shared?: true, groups?: groups?} = capability ->
        with :ok <- SharedAccess.check(person, capability, ctx.shared_features),
             {:ok, _} <- SharedItems.revision_scope(person, item, groups?),
             do: SharedSummary.read(person, item, SharedSummary.viewer(principal))

      _principal, _capability ->
        {:error, :not_found}
    end)

    respond_streamed(conn, result)
  end

  @doc false
  def get_entries(conn, %Context{} = ctx) do
    conn = fetch_query_params(conn)

    params = query(conn, ~w(before limit))

    SharedReads.respond(conn, ctx, :person, {:entries, params}, fn ->
      respond(conn, entries(ctx.relay, ctx.principal, ctx.params.item_id, params))
    end)
  end

  @doc false
  def get_postgres_entries(conn, %Context{params: %{item_id: item}} = ctx, auth) do
    result =
      postgres_item_read(conn, ctx, auth, fn %{person: person} ->
        params = conn |> fetch_query_params() |> query(~w(before limit))

        case EntryViews.page(person, item, params["before"], limit(params)) do
          {:error, {:invalid_field, field}} -> {:error, :invalid_field, field}
          response -> response
        end
      end)

    respond_streamed(conn, result)
  end

  @doc false
  def get_revision(conn, %Context{} = ctx) do
    SharedReads.respond(conn, ctx, :person, {:revision, ctx.params.n}, fn ->
      respond(conn, revision(ctx.relay, ctx.principal, ctx.params.item_id, ctx.params.n))
    end)
  end

  @doc false
  def get_postgres_revision(conn, %Context{} = ctx),
    do: get_postgres_revision(conn, ctx, :browser)

  @doc false
  def get_postgres_revision(conn, %Context{params: %{item_id: item, n: raw_revision}} = ctx, auth) do
    result =
      postgres_item_read(conn, ctx, auth, fn %{person: person} = principal ->
        with {:ok, revision} <- revision_number(raw_revision) do
          RecipientItems.revision(:postgres, person, item, revision, Map.get(postgres_render_principal(principal), :agent?, false))
        end
      end)

    respond_streamed(conn, result)
  end

  defp postgres_item_read(conn, ctx, auth, read) do
    postgres_recipient_read(conn, auth, fn %{person: person} = principal, capability ->
      with :ok <- SharedAccess.check(person, capability, ctx.shared_features), do: read.(principal)
    end)
  end

  defp postgres_recipient_read(conn, auth, read) do
    postgres_recipient_snapshot(conn, auth, fn principal ->
      with {:ok, capability} <- SharedCapability.parse(conn) do
        read.(principal, capability)
      end
      |> case do
        {:error, token, field} -> {:error, {to_string(token), field}}
        result -> result
      end
    end)
  end

  defp postgres_recipient_snapshot(conn, auth, read) do
    Transaction.snapshot(fn ->
      with {:ok, %{kind: kind, person: person} = principal} when kind in [:browser, :device] <-
             postgres_authority(conn, auth),
           :ok <- Settings.check_active(person) do
        read.(principal)
      else
        {:ok, _agent} -> {:error, :not_found}
        {:error, :unavailable} -> {:error, :retry_later}
        error -> error
      end
    end)
  end

  defp postgres_authority(conn, :browser) do
    case Auth.web(conn, Identities, :postgres) do
      {:ok, %{kind: :browser}} = browser -> browser
      {:ok, _native} -> {:error, :not_found}
      error -> error
    end
  end

  defp postgres_authority(conn, :web), do: Auth.web(conn, Identities, :postgres)

  defp postgres_authority(conn, {:certificate, mode}) when mode in [:self_hosted, :saas],
    do: Auth.device(conn, {:postgres, mode})

  defp postgres_render_principal(%{kind: :browser} = principal), do: browser_render_principal(principal)
  defp postgres_render_principal(%{kind: :device, person: person, key: key} = principal) do
    Map.put(principal, :agent?, AttentionServer.Repository.Postgres.Certificates.agent_reader?(person, key))
  end

  @doc false
  def get_settings(conn, %Context{} = ctx),
    do: respond(conn, settings(ctx.relay, ctx.principal), &etag(&1["settings"]))

  @doc false
  def get_postgres_settings(conn, %Context{}) do
    result =
      case AttentionServer.ClientAPI.Auth.web_credential(conn) do
        :browser ->
          with {:ok, cookie} <- Auth.browser_cookie(conn, Identities),
               do: AttentionServer.Repository.Postgres.Settings.browser(cookie)

        {:native, bearer} ->
          case AttentionServer.Repository.Postgres.Settings.native(bearer) do
            {:error, :unauthorized} -> Auth.refused(conn, :native_session_invalid)
            result -> result
          end

        :missing ->
          Auth.missing_web_credential(conn)
      end

    respond(conn, result, &etag(&1["settings"]))
  end

  @doc false
  def get_me(conn, %Context{} = ctx) do
    case SharedCapability.parse(conn) do
      {:ok, %{shared?: true} = capability} ->
        respond(conn, call(ctx.relay, {:me_profile, ctx.principal, capability}))
      {:ok, %{shared?: false}} -> respond(conn, me(ctx.relay, ctx.principal))
      error -> respond(conn, error)
    end
  end

  @doc false
  def get_postgres_me(conn, %Context{} = ctx, mode, flags_path, upload_cap),
    do: postgres_me(conn, ctx, {:certificate, mode}, mode, flags_path, upload_cap)

  @doc false
  def get_postgres_web_me(conn, %Context{} = ctx, mode, flags_path, upload_cap),
    do: postgres_me(conn, ctx, :web, mode, flags_path, upload_cap)

  defp postgres_me(conn, ctx, auth, mode, flags_path, upload_cap) do
    result =
      Transaction.snapshot(fn ->
        with {:ok, %{kind: kind, person: person, key: key} = principal} when kind in [:device, :browser] <-
               postgres_authority(conn, auth),
             {:ok, capability} <- SharedCapability.parse(conn),
             :ok <- SharedAccess.check(person, capability, ctx.shared_features),
             {:ok, view} <- DeviceMe.read(person, key, mode, capability.shared?) do
          {flags, _warned} = FeatureFlags.read(flags_path, true)
          organizations = if ctx.shared_features.shared_messages, do: view.organizations, else: []

          response =
            principal
            |> me_base(view.instance, view.paused?, flags, upload_cap)
            |> put_in(["features", "feedback"], false)
            |> put_in(["features", "intent"], false)
            |> me_postgres_bulk_acknowledge(principal)
            # PostgreSQL recipient writes use the persistent item change stream.
            |> me_progress_dismissal(principal, %{change_log: true})
            |> me_organization_features(organizations, ctx.shared_features.groups)

          response =
            if kind == :device do
              response
              |> Map.put("sender_names", view.sender_names)
              |> with_connection_name(view.connection_name)
            else
              response
            end
          response =
            if view.migration? and kind == :device and is_nil(principal.session_id),
              do: put_in(response, ["features", "auth_migration"], true),
              else: response

          {:ok, if(capability.shared?, do: put_in(response, ["principal", "profile"], view.profile), else: response)}
        else
          {:ok, _agent} -> {:error, :forbidden}
          {:error, :unavailable} -> {:error, :retry_later}
          {:error, token, field} -> {:error, {token, field}}
          {:error, _} = error -> error
        end
      end)

    case result do
      {:error, {token, field}} -> respond(conn, {:error, token, field})
      other -> respond(conn, other)
    end
  end

  @doc false
  def get_file(conn, %Context{} = ctx) do
    case file_result_for_request(conn, ctx) do
      {:ok, file} -> send_download(conn, ctx.principal, file)
      error -> respond(conn, error)
    end
  end

  @doc false
  def get_postgres_file(conn, %Context{params: %{file_id: "fu" <> id}}, mode) do
    result =
      postgres_recipient_snapshot(conn, {:certificate, mode}, fn principal ->
        Uploads.ordinary_download(principal.person, id)
      end)

    case result do
      {:ok, file} -> spool_download(conn, file)
      {:error, token} = error when token in [:unauthorized, :account_paused, :not_found, :retry_later] ->
        respond(conn, error)

      _ -> respond(conn, {:error, :storage_unavailable})
    end
  end

  # Copy after releasing the authority snapshot. Each read still requires a
  # completed upload of the same account, and a missing or changed chunk
  # fails verification before any response headers are sent.
  defp spool_download(conn, file) do
    suffix = Base.url_encode64(:crypto.strong_rand_bytes(16), padding: false)
    directory = Path.join(System.tmp_dir!(), "harklight-upload-response-" <> suffix)
    path = Path.join(directory, "upload")

    case File.mkdir(directory) do
      :ok ->
        try do
          with :ok <- File.chmod(directory, 0o700),
               {:ok, :ok} <-
                 File.open(path, [:write, :binary, :exclusive], &Uploads.copy_download(file, &1)) do
            send_download(conn, %{kind: :device}, Map.put(file, :path, path))
          else
            _ -> respond(conn, {:error, :storage_unavailable})
          end
        after
          _ = File.rm(path)
          _ = File.rmdir(directory)
        end

      {:error, _} ->
        respond(conn, {:error, :storage_unavailable})
    end
  end

  defp send_download(conn, principal, file) do
    tag = file_etag(file)
    conn = read_headers(conn, tag)

    cond do
      not_modified?(conn, tag) ->
        send_resp(conn, 304, "")

      Map.has_key?(file, :path) ->
        conn |> file_headers(principal, file) |> send_file(200, file.path)

      true ->
        conn |> file_headers(principal, file) |> send_resp(200, file.data)
    end
  end

  defp file_result_for_request(conn, %{params: %{file_id: "shared-file_" <> _ = id}} = ctx) do
    case SharedCapability.parse(conn) do
      {:ok, %{shared?: true} = capability} ->
        SharedAttachments.download(ctx.relay, ctx.principal, id, capability)
      {:ok, _} -> {:error, :not_found}
      error -> error
    end
  end

  defp file_result_for_request(_conn, ctx), do: file(ctx.relay, ctx.principal, ctx.params.file_id)

  # Round 18: a browser gets a file exactly as today's browser download, an
  # attachment of application/octet-stream, so the web origin never renders
  # it inline; a device gets the stored type.
  defp file_headers(conn, %{kind: :browser}, file) do
    disposition =
      case file[:name] do
        name when is_binary(name) and name != "" ->
          "attachment; filename*=UTF-8''" <> URI.encode(name, &URI.char_unreserved?/1)

        _ ->
          "attachment"
      end

    conn
    |> put_resp_header("content-type", "application/octet-stream")
    |> put_resp_header("content-disposition", disposition)
  end

  defp file_headers(conn, _device, file),
    do: put_resp_header(conn, "content-type", file.content_type)

  # Only the parameters a read takes; anything else in the query is ignored.
  defp query(conn, names), do: Map.take(conn.query_params, names)

  @doc false
  def streamed_read_headers(conn, digest) do
    tag = etag_digest(digest)
    conn = read_headers(conn, tag)
    if not_modified?(conn, tag), do: {:not_modified, conn}, else: {:send, conn}
  end

  defp respond_streamed(conn, {:ok, body}),
    do: Errors.send_streamed_json(conn, 200, body, &streamed_read_headers/2)

  defp respond_streamed(conn, {:error, {token, field}}) when is_binary(token),
    do: respond(conn, {:error, token, field})

  defp respond_streamed(conn, error), do: respond(conn, error)

  def respond(conn, result, etag_of \\ &etag/1)

  def respond(conn, {:ok, body}, etag_of) do
    body = AttentionServer.ApiVersions.reply(conn, body)
    tag = Projection.run(Projection.response_key(body), fn -> etag_of.(body) end)

    conn = read_headers(conn, tag)

    if not_modified?(conn, tag),
      do: send_resp(conn, 304, ""),
      else: Errors.send_replied_json(conn, 200, body)
  end

  def respond(conn, {:error, %Projection{} = fault}, _etag_of),
    do: Errors.projection_error(conn, fault)

  def respond(conn, {:error, token}, _etag_of),
    do: Errors.send_error(conn, to_string(token))

  def respond(conn, {:error, token, field}, _etag_of),
    do: Errors.send_error(conn, to_string(token), field: field)

  defp read_headers(conn, tag) do
    conn
    |> put_resp_header("etag", tag)
    |> put_resp_header("cache-control", "private, no-cache")
  end

  # If-None-Match uses the weak comparison (RFC 9110 §13.1.2).
  defp not_modified?(conn, tag) do
    conn
    |> get_req_header("if-none-match")
    |> Enum.flat_map(&String.split(&1, ","))
    |> Enum.map(&String.trim/1)
    |> Enum.any?(&(&1 == "*" or &1 == tag or &1 == "W/" <> tag))
  end

  ## Reads, called outside the relay process

  @doc "`GET /v2/inbox`: params `\"limit\"` and `\"page\"`, as given in the query."
  def inbox(relay, key, params \\ %{}), do: call(relay, {:inbox, key, params})

  @doc "`GET /v2/items/{item_id}`."
  def item(relay, key, item_id), do: call(relay, {:item, key, item_id})

  @doc "`GET /v2/items/{item_id}/entries`: params `\"before\"` and `\"limit\"`."
  def entries(relay, key, item_id, params \\ %{}),
    do: call(relay, {:entries, key, item_id, params})

  @doc "`GET /v2/items/{item_id}/revisions/{n}`: one request revision, 1 to current."
  def revision(relay, key, item_id, n), do: call(relay, {:revision, key, item_id, n})

  @doc "`GET /v2/me`: the account's state, client features and limits."
  def me(relay, key), do: call(relay, {:me, key})

  @doc "`GET /v2/settings`."
  def settings(relay, key), do: call(relay, {:settings, key})

  @doc """
  `GET /v2/files/{file_id}`: `{:ok, file}` where `file` has `:size`, `:sha256`,
  `:content_type` and either `:path` (a verified upload) or `:data`.
  """
  def file(relay, key, file_id) do
    case call(relay, {:file, key, file_id}) do
      {:ok, {:upload, upload_id}} ->
        case fetch_upload(relay, key, upload_id) do
          {:ok, %{size: size, sha256: sha256} = upload, path} ->
            # Uploads made through POST /v2/files keep the type they were sent
            # with; older uploads have none.
            content_type = Map.get(upload, :content_type) || "application/octet-stream"

            {:ok,
             file_result(size, sha256,
               path: path,
               content_type: content_type,
               name: Map.get(upload, :name)
             )}

          {:error, :storage_unavailable} ->
            {:error, :storage_unavailable}

          _ ->
            {:error, :not_found}
        end

      {:ok, {:inline, data, sha256, name}} ->
        with {:ok, bytes} <- inline_bytes(data, sha256),
             do: {:ok, file_result(byte_size(bytes), sha256, data: bytes, name: name)}

      error ->
        error
    end
  end

  defp fetch_upload(relay, %{kind: :browser} = who, upload_id),
    do: Relay.browser_fetch_file(relay, who.person, who.key, who.owner_revision, upload_id)

  defp fetch_upload(relay, %{kind: :device, key: key}, upload_id),
    do: Relay.fetch_file(relay, key, upload_id)

  defp fetch_upload(relay, key, upload_id), do: Relay.fetch_file(relay, key, upload_id)

  defp file_result(size, sha256, source),
    do:
      Map.merge(
        %{size: size, sha256: sha256, content_type: "application/octet-stream"},
        Map.new(source)
      )

  @doc """
  The strong `ETag` of a read body. For `GET /v2/settings` it is taken over the
  Settings resource alone, so it is also the `If-Match` value for settings
  writes and does not change when unrelated changes move the position.
  """
  def etag(body) when is_map(body) do
    digest = :crypto.hash(:sha256, JSON.encode!(body))
    etag_digest(digest)
  end

  defp etag_digest(digest), do: ~s("#{Base.url_encode64(digest, padding: false)}")

  @doc "The `ETag` for a file: its quoted sha256."
  def file_etag(%{sha256: sha256}), do: ~s("#{sha256}")

  defp call(relay, request),
    do: GenServer.call(relay, {:client_api, __MODULE__, request}, :infinity)

  ## Inside the relay

  @doc false
  # `GET /v2/me` reads the flags file on each request, so file changes reach
  # the next read without a restart. A missing, unreadable or malformed
  # configured file gives no flags and logs one warning per Relay lifetime.
  def handle_call({:me, key}, from, state) do
    case principal(state.store.engine, key) do
      {:ok, _principal} ->
        {flags, warned} = FeatureFlags.read(state.feature_flags_path, state.feature_flags_warned)
        handle_call({:me, key, flags}, from, %{state | feature_flags_warned: warned})

      error ->
        {:reply, error, state}
    end
  end

  def handle_call({:me_profile, who}, from, state), do: handle_call({:me_profile, who, %{}}, from, state)

  def handle_call({:me_profile, who, capability}, from, state) do
    with {:ok, %{person: person}} <- principal(state.store.engine, who),
         true <- SharedCapability.readable?(state, person, capability) || {:error, :unsupported} do
      case handle_call({:me, who}, from, state) do
        {:reply, {:ok, body}, next} ->
          profile = PeopleProfiles.for_person(next.store.engine, person)
          {:reply, {:ok, put_in(body, ["principal", "profile"], profile)}, next}

        other ->
          other
      end
    else
      error -> {:reply, error, state}
    end
  end

  def handle_call(request, _from, state) do
    reply =
      try do
        Projection.capture(fn -> read(request, state) end)
      catch
        {:client_api_read, token} -> {:error, token}
      end

    {:reply, reply, state}
  end

  defp read({:shared_inbox, who, params, capability}, state) do
    engine = state.store.engine

    with {:ok, %{person: person} = principal} <- principal(engine, who),
         true <- SharedCapability.readable?(state, person, capability) || {:error, :unsupported},
         {:ok, limit} <- limit(params),
         {:ok, position} <- head(state, person),
         {:ok, offset} <- shared_page(state, who, params["page"], limit, position, capability),
         {:ok, count} <- ChangeLog.rank_count(state.store, person),
         {:ok, individual} <- shared_individual_page(state, Map.put(principal, :agent?, false), offset, min(limit, max(count - offset, 0))),
         {:ok, shared} <- shared_person_page(state, person, max(offset - count, 0), limit - length(individual), capability) do
      items = individual ++ shared
      next_offset = offset + min(limit, max(count - offset, 0)) + length(shared)
      total = count + length(SharedMessages.for_person(engine, person, capability))

      body = %{
        "rev" => position,
        "items" => items,
        "counts" => SharedMessages.counts(engine, person, capability, viewed_available?(state)),
        "continuation" =>
          SharedContinuation.issue(engine.agent_cursor_key, who, :person_changes, SharedCapability.scope(capability, %{}), position, state.clock.())
      }

      if next_offset < total do
        scope = SharedCapability.scope(capability, %{offset: next_offset, limit: limit, head: position})
        token = SharedContinuation.issue(engine.agent_cursor_key, who, :person_snapshot, scope, position, state.clock.())
        {:ok, Map.put(body, "next_page", "s.#{next_offset}.#{token}")}
      else
        {:ok, body}
      end
    end
  end

  defp read({:inbox, key, params}, state) do
    engine = state.store.engine

    with {:ok, principal} <- principal(engine, key),
         {:ok, limit} <- limit(params),
         {:ok, after_key} <- page(params),
         {:ok, position} <- head(state, principal.person) do
      person = principal.person
      {shown, more?} = rank_page(state, principal, after_key, limit)

      rows =
        Enum.flat_map(shown, fn {item_id, rank} ->
          case visible_item_key(engine, principal, item_id) do
            {:ok, item_key} -> [{item_key, rank, ChangeLog.item_resource(item_key)}]
            _ -> []
          end
        end)

      case ChangeLog.page_revisions(state.store, person, Enum.map(rows, &elem(&1, 2))) do
        {:ok, revisions} ->
          items =
            Enum.map(rows, fn {key, rank, id} ->
              render_item_at_revision(state.store, Map.put(principal, :agent?, false), key, rank, Map.fetch!(revisions, id),
                viewed_available?(state))
            end)

          next_key = if more?, do: elem(List.last(shown), 1)["key"]
          {:ok, inbox_body(position, items, Resources.counts(engine, person, viewed_available?(state)), next_key)}

        _ ->
          {:error, :storage_unavailable}
      end
    end
  end

  defp read({:search_snapshot, who}, state) do
    engine = state.store.engine

    with {:ok, %{person: person, kind: kind} = principal} when kind in @search_kinds <-
           principal(engine, who),
         :ok <- ChangeLog.ranks_available(state.store, person),
         {:ok, position} <- head(state, person) do
      {:ok, principal, Map.get(engine.persons, person, 0), position}
    end
  end

  defp read({:search_candidates, who, position, sequence, filters}, state) do
    engine = state.store.engine

    with {:ok, %{person: person, kind: kind} = principal} when kind in @search_kinds <-
           principal(engine, who),
         :ok <- search_position(state, person, position) do
      {:ok, Search.candidates(engine, principal, sequence, filters)}
    end
  end

  defp read({:search_shared_item, who, id, capability}, state) do
    engine = state.store.engine

    with {:ok, %{person: person, kind: kind}} when kind in [:device, :browser] <- principal(engine, who),
         true <- SharedCapability.readable?(state, person, capability),
         {:ok, message, recipient} <- SharedMessages.recipient_message(engine, person, id),
         true <- SharedCapability.visible?(message, capability),
         {:ok, rev} <- ChangeLog.rev(state.store, person, ChangeLog.shared_item_resource(message.id)) do
      {:ok, SharedMessages.person_item(engine, person, message, recipient, rev)}
    else
      _ -> {:ok, nil}
    end
  end

  defp read({:search_items, who, position, matches}, state) do
    engine = state.store.engine

    with {:ok, %{person: person, kind: kind} = principal} when kind in @search_kinds <-
           principal(engine, who),
         :ok <- ChangeLog.ranks_available(state.store, person),
         :ok <- search_position(state, person, position),
         {:ok, unmarked} <- unmarked_ranks(state, principal) do
      context = %{engine: engine, store: state.store, view: view(state, person), unmarked: unmarked}

      items =
        Enum.map(matches, fn {seq, key} ->
          with {:ok, id} <- Resources.item_id(engine, key),
               {:ok, rank} <- item_rank(context, person, id) do
            {seq, render_item(state, principal, key, rank)}
          else
            {:error, token} -> throw({:client_api_read, token})
          end
        end)

      {:ok, items}
    end
  end

  defp read({:item, key, item_id}, state) do
    engine = state.store.engine

    with {:ok, principal} <- principal(engine, key),
         {:ok, item_key} <- visible_item_key(engine, principal, item_id),
         :ok <- ChangeLog.ranks_available(state.store, principal.person),
         {:ok, position} <- head(state, principal.person),
         {:ok, unmarked} <- unmarked_ranks(state, principal),
         context = %{engine: engine, store: state.store, view: view(state, principal.person), unmarked: unmarked},
         {:ok, rank} <- item_rank(context, principal.person, item_id) do
      {:ok,
       %{
         "rev" => position,
         "item" => render_item(state, principal, item_key, rank)
       }}
    end
  end

  defp read({:revision, key, item_id, n}, state) do
    engine = state.store.engine

    with {:ok, principal} <- principal(engine, key),
         {:ok, item_key} <- visible_item_key(engine, principal, item_id),
         {:ok, n} <- revision_number(n),
         {:ok, revision} <- Resources.revision(engine, item_key, n),
         {:ok, position} <- head(state, principal.person) do
      {:ok, %{"rev" => position, "revision" => if(Map.get(principal, :agent?, false), do: revision, else: Map.update!(revision, "message", &AttentionServer.Message.for_person/1))}}
    end
  end

  defp read({:entries, key, item_id, params}, state) do
    engine = state.store.engine

    with {:ok, principal} <- principal(engine, key),
         {:ok, item_key} <- visible_item_key(engine, principal, item_id),
         {:ok, limit} <- limit(params),
         {:ok, position} <- head(state, principal.person) do
      all = Resources.entries(engine, item_key, Map.get(state.priority_views, principal.person))

      with {:ok, older_than} <- before(params, all) do
        eligible = if older_than, do: Enum.filter(all, &(&1["position"] < older_than)), else: all
        page = Enum.take(eligible, -limit)

        entries =
          Enum.map(page, fn entry ->
            entry
            |> Resources.stamp(entry_rev(state, principal.person, entry))
            |> Resources.put_at(first_seen(state, principal.person, entry))
            |> then(&Resources.render(:entry, &1, principal))
            |> AttentionServer.ClientAPI.ClientOperation.project(engine, principal)
          end)

        {:ok,
         %{
           "rev" => position,
           "entries" => entries,
           "older" => length(eligible) > limit
         }}
      end
    end
  end

  defp read({:me, key, flags}, state) do
    engine = state.store.engine

    with {:ok, principal} <- principal(engine, key) do
      person = principal.person
      organizations =
        if state.shared_messages,
          do: engine |> SharedMessages.organizations(person) |> Enum.sort(),
          else: []

      response =
        principal
        |> me_base(engine.relay_instance_id, Engine.delivery_stopped?(engine, person), flags, state.upload_cap)
        |> me_bulk_acknowledge(principal)
        |> me_progress_dismissal(principal, state.store)
        |> me_seen(principal, state)
        |> me_progress_seen(state)
        |> me_importance_feedback(principal, state)
        |> me_company_locked(principal, state)
        |> update_in(["features"], &migration_feature(&1, state, key))
        |> me_organization_features(organizations, state.groups and state.store.mode == :keyed)
        |> with_sender_names(engine, principal)
        |> with_connection_name(connection_label(engine, principal))

      {:ok, response}
    end
  end

  defp read({:settings, key}, state) do
    engine = state.store.engine

    with {:ok, principal} <- principal(engine, key),
         {:ok, position} <- head(state, principal.person) do
      settings =
        engine
        |> Resources.settings(principal.person)
        |> Resources.stamp(rev(state, principal.person, "settings"))
        |> then(&Resources.render(:settings, &1, principal))

      {:ok, %{"rev" => position, "settings" => settings}}
    end
  end

  defp read({:file, key, file_id}, state) do
    engine = state.store.engine

    with {:ok, principal} <- principal(engine, key),
         {:ok, source} <- project_file_source(engine, principal.person, file_id) do
      case source do
        {:upload, upload_id} -> {:ok, {:upload, upload_id}}
        {:inline, file} -> inline_file(file)
      end
    end
  end

  defp shared_page(_state, _who, nil, _limit, _head, _capability), do: {:ok, 0}

  defp shared_page(state, who, page, limit, head, capability) do
    with ["s", offset, token] <- String.split(page, ".", parts: 3),
         {offset, ""} when offset >= 0 <- Integer.parse(offset),
         scope = SharedCapability.scope(capability, %{offset: offset, limit: limit, head: head}),
         :ok <-
           SharedContinuation.validate(token, state.store.engine.agent_cursor_key, who,
             :person_snapshot, scope, head, state.clock.()) do
      {:ok, offset}
    else
      _ -> {:error, :cursor_expired}
    end
  end

  defp shared_individual_page(_state, _principal, _offset, 0), do: {:ok, []}

  defp shared_individual_page(state, principal, offset, limit) do
    engine = state.store.engine

    with {:ok, rows, _} <- stored_or_unmarked_page(state, principal, {:offset, offset}, limit) do
      items =
        Enum.flat_map(rows, fn {id, rank} ->
          case visible_item_key(engine, principal, id) do
            {:ok, key} -> [render_item(state, principal, key, rank)]
            _ -> []
          end
        end)

      {:ok, items}
    end
  end

  defp shared_person_page(_state, _person, _offset, 0, _capability), do: {:ok, []}

  defp shared_person_page(state, person, offset, limit, capability) do
    engine = state.store.engine

    rows =
      engine
      |> SharedMessages.for_person(person, capability)
      |> Enum.sort_by(fn {_, recipient} -> recipient.item_id end)
      |> Enum.slice(offset, limit)

    resources = Enum.map(rows, fn {record, _} -> ChangeLog.shared_item_resource(record.id) end)

    with {:ok, revisions} <- ChangeLog.page_revisions(state.store, person, resources) do
      {:ok,
       Enum.map(rows, fn {record, recipient} ->
         rev = Map.fetch!(revisions, ChangeLog.shared_item_resource(record.id))
         SharedMessages.person_item(engine, person, record, recipient, rev)
       end)}
    end
  end

  @doc false
  def shared_available?(state, person) do
    state.shared_messages and
      MapSet.size(SharedMessages.organizations(state.store.engine, person)) > 0
  end

  @doc """
  The person's `counts.unseen` as `GET /v2/inbox` gives it to a client with this
  capability, or `nil` while this Server does not count Seen.
  """
  def unseen(state, person, capability) do
    engine = state.store.engine

    counts =
      if capability.shared? and shared_readable?(state, person),
        do:
          SharedMessages.counts(
            engine,
            person,
            %{capability | groups?: capability.groups? and state.groups},
            viewed_available?(state)
          ),
        else: Resources.counts(engine, person, viewed_available?(state))

    Map.get(counts, "unseen")
  end

  @doc false
  def shared_readable?(state, person) do
    state.shared_messages and
      (shared_available?(state, person) or SharedMessages.retained_history?(state.store.engine, person))
  end

  defp visible_item_key(engine, principal, item_id) do
    case Resources.person_item_key(engine, principal.person, item_id) do
      {:ok, key} -> {:ok, key}
      _ -> {:error, :not_found}
    end
  end

  defp project_file_source(engine, person, file_id) do
    Projection.run(:file, fn ->
      Projection.probe(:file)
      Resources.file_source(engine, person, file_id)
    end)
  end

  defp me_base(principal, instance, paused?, flags, upload_cap) do
    %{
      "server" => %{"id" => instance},
      "principal" => enrollment_ids(principal),
      "account" => %{"state" => if(paused?, do: "paused", else: "active")},
      "min_ios_app_build" => Application.get_env(:attention_server, :min_ios_app_build),
      "features" =>
        @client_features
        |> Map.new(&{&1, Map.get(flags, &1) == true})
        |> Map.put("feedback", true)
        |> Map.put("intent", true)
        |> Map.put("mementos", true)
        |> Map.put("handoff_captions", true)
        |> Map.put("alarm", true)
        |> Map.put("choice_notes", true)
        |> Map.put("reply_session_listening", true)
        |> Map.put("choice_groups", true)
        |> Map.put("progress_plan", true)
        |> Map.put("progress_plan_done_steps", true)
        |> Map.put("progress_plan_current_steps", true)
        |> Map.put("message_html", true)
        |> Map.put("ui1_selections", true)
        |> Map.put("progress_kind", true)
        |> Map.put("progress_blocked", true),
      "limits" => %{
        "upload_cap_bytes_per_file" => if(upload_cap == :none, do: "none", else: upload_cap),
        "inline_decoded_bytes_per_entry" => ConversationFiles.inline_limit(),
        "answer_ui_limits" => UI1.published_limits(),
        "retention_days" => @retention_days
      }
    }
  end

  # Whether this person holds a company-source lock, for an enrolled device. A
  # hosted account keeps its holds on its row, a self-hosted person in People.
  # Billing and administrator holds are never read as company. Left out when the
  # store cannot say.
  defp me_company_locked(response, %{kind: :device, person: person}, state) do
    case company_hold(state, person) do
      held when is_boolean(held) ->
        response = put_in(response, ["account", "company_locked"], held)
        contact = if held, do: company_sign_in_contact(state, person)

        if contact,
          do: put_in(response, ["account", "company_sign_in_contact"], contact),
          else: response

      :unknown ->
        response
    end
  end

  defp me_company_locked(response, _principal, _state), do: response

  defp company_hold(%{store: %{engine: engine}} = state, person) do
    case Engine.hosted_lock_state(engine, person) do
      {:ok, %{locks: locks}} ->
        "company" in locks

      {:error, :unknown_person} ->
        with :self_hosted <- state.deployment_mode,
             %{db: db} when not is_nil(db) <- state.store,
             {:ok, locks} <- AttentionServer.People.locks(db, person) do
          Enum.any?(locks, &(&1.source == "company"))
        else
          _ -> :unknown
        end
    end
  end

  defp company_sign_in_contact(%{store: %{engine: engine}} = state, person) do
    case Engine.hosted_account(engine, person) do
      %{} = account ->
        AttentionServer.CompanySignInContact.display(Map.get(account, "company_sign_in_contact"))

      nil ->
        if state.deployment_mode == :self_hosted and not is_nil(state.store.db),
          do: AttentionServer.CompanySignInContact.self_hosted(state.store.db)
    end
  end

  defp me_bulk_acknowledge(response, %{kind: :device}),
    do: put_in(response, ["features", "bulk_acknowledge"], true)

  defp me_bulk_acknowledge(response, _principal), do: response

  defp me_postgres_bulk_acknowledge(response, %{kind: :device, person: person} = principal) do
    if PrepareBulkSeen.available?(person), do: me_bulk_acknowledge(response, principal), else: response
  end

  defp me_postgres_bulk_acknowledge(response, _principal), do: response

  defp me_progress_dismissal(response, %{kind: kind}, %{change_log: true})
       when kind in [:device, :browser],
       do: put_in(response, ["features", "progress_dismissal"], true)

  defp me_progress_dismissal(response, _principal, _store), do: response

  # Seen: its writes, `Item.seen`, `Counts.unseen` and the unseen push badge
  # (docs/progress-seen.md). The PostgreSQL path does not advertise it.
  defp me_seen(response, %{kind: kind}, state) when kind in [:device, :browser] do
    if viewed_available?(state),
      do: response |> put_in(["features", "seen"], true) |> put_in(["features", "unseen"], true),
      else: response
  end

  defp me_seen(response, _principal, _state), do: response

  @doc """
  Whether this Relay serves Seen: the `progress_seen` flag is on and the store
  keeps the change log its item changes travel through.
  """
  def viewed_available?(state),
    do: Map.get(state, :progress_seen, false) == true and match?(%{change_log: true}, Map.get(state, :store))
  # Temporary progress_seen flag (docs/progress-seen.md, "Discovery"). The
  # PostgreSQL routes do not advertise these.
  defp me_progress_seen(response, %{progress_seen: true}) do
    response = put_in(response, ["features", "progress_reminders"], true)

    if response["features"]["progress_dismissal"] == true,
      do: put_in(response, ["features", "bulk_progress_dismissal"], true),
      else: response
  end

  defp me_progress_seen(response, _state), do: response

  defp me_importance_feedback(response, principal, state) do
    if ImportanceFeedback.offered?(state, principal),
      do: put_in(response, ["features", "importance_feedback"], true),
      else: response
  end

  defp me_organization_features(response, [], _groups?), do: response

  defp me_organization_features(response, organizations, groups?) do
    response =
      response
      |> put_in(["features", "shared_messages"], true)
      |> put_in(["principal", "organization_ids"], organizations)

    if groups?, do: put_in(response, ["features", "groups"], true), else: response
  end

  defp migration_feature(features, state, %{kind: :device, session_id: nil, person: person, key: id}) do
    case state.store do
      %{auth_schema: %{device_certificates_disabled: false}, db: db}
      when state.deployment_mode == :self_hosted ->
        if AttentionServer.DeviceMigration.eligible?(db, person, id),
          do: Map.put(features, "auth_migration", true),
          else: features

      _ ->
        features
    end
  end

  defp migration_feature(features, _state, _principal), do: features

  defp enrollment_ids(%{kind: :device, person: person, key: device}),
    do: %{"person_id" => person, "device_id" => device}

  defp enrollment_ids(%{person: person}), do: %{"person_id" => person}

  # Retired: sender names are free labels and mean nothing to the Server. The
  # member stays only because Agent CLI setup up to 0.2.14 stops when it is
  # empty and picks its connection-test sender from it.
  defp with_sender_names(response, engine, %{kind: :device, person: person, key: key}) do
    names =
      Engine.legacy_sender_names(
        Engine.agent_connection?(engine, person, key),
        Map.get(engine.sender_grants, {person, key}, [])
      )

    Map.put(response, "sender_names", names)
  end

  defp with_sender_names(response, _engine, _principal), do: response

  # A connection's own name: its current Devices label, which is also its
  # `via.label`. Omitted when it has none.
  defp connection_label(engine, %{kind: :device, key: key}),
    do: engine.devices |> Map.get(key, %{}) |> Map.get(:label)

  defp connection_label(_engine, _principal), do: nil

  defp with_connection_name(response, label) when is_binary(label) and label != "",
    do: put_in(response, ["principal", "connection_name"], label)

  defp with_connection_name(response, _label), do: response

  # The bytes are decoded and checked by the caller, outside the relay: large
  # inline data lives in a file, and reading it must neither block the relay
  # nor crash it when the file is missing or damaged.
  defp inline_file(%{"data_base64" => data, "sha256" => sha256} = file)
       when is_binary(data) or is_struct(data, LargeData.Ref),
       do: {:ok, {:inline, data, sha256, file["name"]}}

  defp inline_file(_file), do: {:error, :not_found}

  defp inline_bytes(data, sha256) do
    encoded =
      case data do
        %LargeData.Ref{} = ref -> LargeData.read!(ref)
        data -> data
      end

    with {:ok, bytes} <- Base.decode64(encoded),
         ^sha256 <- Base.encode16(:crypto.hash(:sha256, bytes), case: :lower) do
      {:ok, bytes}
    else
      _ -> {:error, :storage_unavailable}
    end
  rescue
    ArgumentError -> {:error, :storage_unavailable}
  end

  defp render_item(state, principal, item_key, rank) do
    revision = rev(state, principal.person, ChangeLog.item_resource(item_key))
    render_item_at_revision(state.store, principal, item_key, rank, revision, viewed_available?(state))
  end

  defp render_item_at_revision(store, principal, item_key, rank, revision, viewed?) do
    store.engine
    |> Resources.item(item_key, rank, viewed?)
    |> Resources.stamp(revision)
    |> then(&Resources.render(:item, &1, principal))
    |> ImportanceFeedback.visible_item(store, principal)
  end

  @doc false
  # The render principal for a request principal, shared with the feed renderer.
  def client_principal(engine, who), do: principal(engine, who)

  # A browser session is the person's owner key pinned to an owner revision,
  # re-checked here as today's browser paths do. It is never an item's origin
  # and has no subscriptions, so it sees knocks, as today's browser rows do.
  defp principal(engine, %{kind: :browser, person: person, key: owner_key} = who) do
    pinned = Map.get(who, :owner_revision)

    case Engine.owner_revision(engine, person, owner_key) do
      {:ok, ^pinned} ->
        {:ok, browser_render_principal(who)}

      _ ->
        {:error, :unauthorized}
    end
  end

  defp principal(engine, %{kind: :device, key: key}), do: principal(engine, key)

  defp principal(engine, key) when is_binary(key) do
    case Resources.principal(engine, key) do
      {:ok, %{kind: :device} = principal} -> {:ok, principal}
      _ -> {:error, :unauthorized}
    end
  end

  defp principal(_engine, _who), do: {:error, :unauthorized}

  defp browser_render_principal(%{person: person, session_id: session} = who)
       when is_binary(session) and session != "" do
    who
    |> Resources.browser_principal()
    |> Map.put(:client_actor, AttentionServer.ClientAPI.Writes.browser_actor_key(person, session))
  end

  defp browser_render_principal(who), do: Resources.browser_principal(who)

  # Ranks are stored by the change log's rank hook, once per change (review
  # findings F3/F5). A read pages from that stored order. Only a person with
  # nothing stored yet has them computed here, from the same inputs the hook
  # uses, so the result is the same.

  defp rank_page(state, %{person: person} = principal, after_key, limit) do
    case stored_or_unmarked_page(state, principal, after_key, limit) do
      {:ok, page, more?} ->
        {page, more?}

      {:error, :none} when state.store.mode != :keyed ->
        case computed_ranks(state.store.engine, state.store, view(state, person), person) do
          {:ok, ranks} ->
            computed_page(ranks, after_key, limit)

          {:error, reason} ->
            throw({:client_api_read, reason})
        end

      _ ->
        throw({:client_api_read, :storage_unavailable})
    end
  end

  defp stored_or_unmarked_page(state, principal, from, limit) do
    case unmarked_ranks(state, principal) do
      {:ok, nil} ->
        ChangeLog.rank_page(state.store, principal.person, from, limit)

      {:ok, ranks} ->
        {page, more?} = computed_page(ranks, from, limit)
        {:ok, page, more?}

      error ->
        error
    end
  end

  defp computed_page(ranks, from, limit) do
    sorted = Enum.sort_by(ranks, fn {_item_id, rank} -> rank["key"] end)

    candidates =
      case from do
        {:offset, offset} -> Enum.drop(sorted, offset)
        nil -> sorted
        after_key -> Enum.drop_while(sorted, fn {_item_id, rank} -> rank["key"] <= after_key end)
      end

    {Enum.take(candidates, limit), length(candidates) > limit}
  end

  @doc false
  # The stored ranks carry the person's marks. For an agent's connection, the
  # whole ranking without them while any message is marked; otherwise nil. Only
  # the marked items get keys of their own, so every other item keeps its place.
  def unmarked_ranks(state, %{person: person} = principal) do
    with true <- ImportanceFeedback.enabled?(state, person),
         false <- ImportanceFeedback.offered?(state, principal),
         {engine, shown, marked} <-
           ImportanceFeedback.unmarked(state.store.engine, person, view(state, person)) do
      case ChangeLog.rank_keys(state.store, person) do
        {:ok, keys} -> {:ok, Resources.ranks(engine, person, shown, Map.drop(keys, marked))}
        _ -> {:error, :storage_unavailable}
      end
    else
      _ -> {:ok, nil}
    end
  end

  @doc false
  # One item's rank, for reads and the feed renderer: stored, or computed for
  # a person with nothing stored yet.
  def item_rank(%{unmarked: %{} = ranks}, _person, item_id) do
    with :error <- Map.fetch(ranks, item_id), do: {:error, :not_found}
  end

  def item_rank(%{engine: engine, store: store, view: view}, person, item_id) do
    case ChangeLog.rank(store, person, item_id) do
      {:ok, rank} ->
        {:ok, rank}

      {:error, reason} when reason in [:not_found, :disabled] ->
        with {:ok, ranks} <- computed_ranks(engine, store, view, person) do
          case Map.fetch(ranks, item_id) do
            {:ok, rank} -> {:ok, rank}
            :error -> {:error, :not_found}
          end
        end

      _ ->
        {:error, :storage_unavailable}
    end
  end

  defp computed_ranks(engine, store, view, person) do
    case ChangeLog.rank_keys(store, person) do
      {:ok, keys} -> {:ok, Resources.ranks(engine, person, view, keys)}
      {:error, :disabled} -> {:ok, Resources.ranks(engine, person, view, %{})}
      _ -> {:error, :storage_unavailable}
    end
  end

  defp view(state, person), do: Map.get(state.priority_views, person)

  ## Change-log positions
  #
  # Positions and resource revs come from the change log, in this same relay
  # step. Ranks have no rows of their own yet, so rank keys are recomputed from
  # the current order until the change log keeps the keys it last emitted.

  defp search_position(state, person, position) do
    case head(state, person) do
      {:ok, ^position} -> :ok
      {:ok, _new_position} -> {:error, :retry_later}
      error -> error
    end
  end

  defp head(state, person) do
    case ChangeLog.head(state.store, person) do
      {:ok, head} -> {:ok, head}
      # A store without a change log has no /v2 to read.
      {:error, :disabled} -> {:error, :not_found}
      _ -> {:error, :storage_unavailable}
    end
  end

  defp rev(state, person, resource_id) do
    case ChangeLog.rev(state.store, person, resource_id) do
      {:ok, rev} -> rev
      # A resource that exists with no row: settings of a person who had no
      # data at cut-over, with defaults only. It reads as the first version.
      {:error, :not_found} -> 1
      _ -> throw({:client_api_read, :storage_unavailable})
    end
  end

  defp entry_rev(state, person, entry) do
    entry
    |> Resources.entry_sources()
    |> Enum.map(&rev(state, person, ChangeLog.entry_resource(&1)))
    |> Enum.max()
  end

  defp first_seen(state, person, entry) do
    case ChangeLog.created_at(state.store, person, ChangeLog.entry_resource(entry["position"])) do
      {:ok, at_ms} -> at_ms
      _ -> nil
    end
  end

  ## Parameters

  def limit(params) do
    case Map.get(params, "limit") do
      nil -> {:ok, @default_limit}
      value -> parse_limit(value)
    end
  end

  defp parse_limit(value) when is_integer(value) and value > 0, do: {:ok, min(value, @max_limit)}

  defp parse_limit(value) when is_binary(value) do
    case Integer.parse(value) do
      {n, ""} when n > 0 -> {:ok, min(n, @max_limit)}
      _ -> {:error, :invalid_field, "limit"}
    end
  end

  defp parse_limit(_value), do: {:error, :invalid_field, "limit"}

  def revision_number(n) when is_integer(n) and n > 0, do: {:ok, n}

  def revision_number(n) when is_binary(n) do
    case Integer.parse(n) do
      {value, ""} when value > 0 -> {:ok, value}
      _ -> {:error, :not_found}
    end
  end

  def revision_number(_n), do: {:error, :not_found}

  defp page(params) do
    case Map.get(params, "page") do
      nil ->
        {:ok, nil}

      "p" <> encoded ->
        case Base.url_decode64(encoded, padding: false) do
          {:ok, rank_key} when rank_key != "" -> {:ok, rank_key}
          _ -> {:error, :invalid_field, "page"}
        end

      _ ->
        {:error, :invalid_field, "page"}
    end
  end

  def before(params, entries) do
    case Map.get(params, "before") do
      nil ->
        {:ok, nil}

      entry_id ->
        case Enum.find(entries, &(&1["entry_id"] == entry_id)) do
          %{"position" => position} -> {:ok, position}
          nil -> {:error, :invalid_field, "before"}
        end
    end
  end
end
