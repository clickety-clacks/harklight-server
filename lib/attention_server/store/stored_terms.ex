defmodule AttentionServer.Store.StoredTerms do
  @moduledoc false

  alias AttentionServer.{
    APNS,
    BounceDecision,
    BrowserSignIn,
    ConnectorGrants,
    Conversation,
    Engine,
    GuidedJoin,
    JSON.DecimalToken,
    Message,
    Repository.Command
  }

  # Safe ETF decoding can only use atoms already present in the VM.
  def load_atoms do
    for module <- [
          Engine,
          BounceDecision,
          Conversation,
          GuidedJoin,
          BrowserSignIn,
          ConnectorGrants,
          DecimalToken,
          APNS,
          Message,
          Command
        ] do
      {:module, ^module} = Code.ensure_loaded(module)
    end

    :ok
  end

  def load_keyed_atoms do
    for module <- [
          AttentionServer.Groups,
          AttentionServer.SharedMessages,
          AttentionServer.SharedAnswers,
          AttentionServer.SharedPush,
          AttentionServer.SharedReminders,
          AttentionServer.ClientAPI.TaskFiles,
          AttentionServer.FileStorage.Managed,
          AttentionServer.LargeData.Ref
        ] do
      Code.ensure_loaded!(module)
    end

    load_atoms()
  end

end
