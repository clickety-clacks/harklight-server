defmodule AttentionServer.ApiVersions.Change do
  @moduledoc """
  One breaking change to the client API, written as one module in
  `lib/attention_server/api_versions/` and listed in
  `AttentionServer.ApiVersions`'s `@changes`.

  The Server's core (handlers, renderers, the Relay, the Engine, the store and
  both change logs) speaks only the newest API. A change module says when the
  change was made, what it changed in one sentence, and how the API looked
  before it. Nothing outside `api_versions/` mentions versions.

  Every callback is optional: a change implements only what it touched. The
  registry reads `version/0` (the date, `YYYY-MM-DD`) and `summary/0` (one
  line, which becomes the changelog entry in `docs/api-versions.md`) from
  every change it lists.

  - `older_routes/0`: routes as clients before this version know them, as
    `{method, segments, {module, handler}}` or
    `{method, segments, {module, handler}, opts}` (see
    `AttentionServer.ClientAPI.Routes`). They take precedence over the current
    routes for clients before this version.
  - `older_request/2`: rewrites a request body from the shape before this
    version into the shape at this version. `operation` is the matched
    route's `{module, handler}`.
  - `older/2`: rewrites a resource from the shape at this version into the
    shape before it. `kind` is one of `:item`, `:sent_message`, `:entry`,
    `:change`, `:counts`, `:bulk_result`, `:me`, `:error`, `:answer_result`,
    `:focus_result`, `:event` or `:push`
    (see `AttentionServer.ApiVersions.Walker`). A `:push` claim carries
    `badge`, the newest shape's number, and `badge_counts`, each number a
    badge has counted (`unresolved`, `unseen`), so a change can restore an
    earlier badge.

  `older/2` must return a resource it does not touch unchanged, so it needs a
  catch-all clause. It must also leave a resource that is already in the
  older shape unchanged: a stored reply to a repeated write is replayed
  through the same translation, and it may have been stored before this
  change existed. Return `nil` from `older(:event, event)` to omit the event.
  """

  @type kind ::
          :item
          | :sent_message
          | :entry
          | :change
          | :counts
          | :bulk_result
          | :me
          | :error
          | :answer_result
          | :focus_result
          | :event
          | :push

  @callback version() :: String.t()
  @callback summary() :: String.t()
  @callback older_routes() :: [tuple()]
  @callback older_request(operation :: {module(), atom()} | nil, body :: map()) :: map()
  @callback older(kind(), resource :: term()) :: term()

  @optional_callbacks version: 0, summary: 0, older_routes: 0, older_request: 2, older: 2
end
