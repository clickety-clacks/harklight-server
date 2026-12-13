defmodule AttentionServer.HostedFirstMessages do
  @moduledoc false

  alias AttentionServer.{ConnectorGrants, Engine, Message}
  alias AttentionServer.Repository.Postgres.{Certificates, Transaction}

  def read(%Engine{} = engine, people) do
    people = MapSet.new(people)

    ordinary =
      for {{person, _sender, _id}, record} <- engine.messages,
          MapSet.member?(people, person),
          agent?(engine, person, record.origin),
          do: {person, record.accepted_at}

    shared =
      for {_id, record} <- engine.shared_messages,
          MapSet.member?(people, record.sender_person),
          agent?(engine, record.sender_person, record.sender_key),
          do: {record.sender_person, record["created_at_ms"]}

    counts(ordinary ++ shared)
  end

  defp agent?(engine, person, origin) do
    Map.has_key?(engine.persons, person) and origin != Message.hosted_notice_sender() and
      (match?(%{person: ^person}, Map.get(engine.agents, origin)) or
         Engine.agent_connection?(engine, person, origin) or
         ConnectorGrants.historical_origin?(engine, person, origin))
  end

  def postgres(people) do
    Transaction.snapshot(fn ->
      case Transaction.query(
             """
             SELECT message.person_id, message.origin_key, min(message.accepted_at_ms),
                    principal.kind, principal.attributes,
                    EXISTS (SELECT 1 FROM harklight.sender_grants
                            WHERE principal_key = message.origin_key)
             FROM harklight.messages AS message
             JOIN harklight.principals AS principal
               ON principal.person_id = message.person_id AND principal.key = message.origin_key
             WHERE message.person_id = ANY($1::text[]) AND message.origin_key <> $2
             GROUP BY message.person_id, message.origin_key, principal.kind, principal.attributes
             """,
             [Enum.uniq(people), Message.hosted_notice_sender()]
           ) do
        {:ok, %{rows: rows}} ->
          first =
            for [person, origin, time, kind, attrs, granted?] <- rows,
                kind == "agent" or Certificates.agent_connection?(attrs, granted?) or
                  String.starts_with?(origin, "hosted-connector:"),
                do: {person, time}

          {:ok, counts(first)}

        {:error, _} ->
          {:error, :storage_unavailable}
      end
    end)
  end

  defp counts(first) do
    days =
      first
      |> Enum.reduce(%{}, fn {person, time}, acc ->
        Map.update(acc, person, time, &min(&1, time))
      end)
      |> Map.values()
      |> Enum.frequencies_by(fn time ->
        time |> DateTime.from_unix!(:millisecond) |> DateTime.to_date() |> Date.to_iso8601()
      end)
      |> Enum.sort()
      |> Enum.map(fn {day, count} -> %{"day" => day, "accounts" => count} end)

    %{"accounts_sent" => Enum.sum(Enum.map(days, & &1["accounts"])), "days" => days}
  end
end
