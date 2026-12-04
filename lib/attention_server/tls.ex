defmodule AttentionServer.TLS do
  @moduledoc false

  # Retain the runtime's classical groups on older supported installations.
  def groups do
    groups = :ssl.groups(:default)

    if :x25519mlkem768 in :ssl.groups() do
      [:x25519mlkem768 | List.delete(groups, :x25519mlkem768)]
    else
      groups
    end
  end
end
