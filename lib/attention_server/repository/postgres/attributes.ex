defmodule AttentionServer.Repository.Postgres.Attributes do
  @moduledoc false

  alias AttentionServer.Store.StoredTerms
  alias AttentionServer.Repository.Postgres.LargeText.Ref

  @encoding "erlang-etf-v1"
  @options [:deterministic, {:minor_version, 2}]

  # One already-decoded durable fact per envelope. Keep exact Elixir terms
  # without JSON key coercion or numeric roundtrips.
  def encode(value), do: %{"encoding" => @encoding, "data" => Base.encode64(key(value))}

  def key(value), do: :erlang.term_to_binary(value, @options)

  def decode(envelope), do: decode(envelope, &load_modules/0)

  # Safe decoding needs the stored atoms loaded once for a batch.
  def batch_decoder do
    :ok = load_modules()
    fn envelope -> decode(envelope, fn -> :ok end) end
  end

  defp decode(%{"encoding" => @encoding, "data" => data} = envelope, prepare)
      when map_size(envelope) == 2 and is_binary(data) do
    with {:ok, payload} <- Base.decode64(data) do
      :ok = prepare.()

      case :erlang.binary_to_term(payload, [:safe, :used]) do
        {value, used} when used == byte_size(payload) -> {:ok, value}
        _ -> {:error, :invalid_attributes}
      end
    else
      _ -> {:error, :invalid_attributes}
    end
  rescue
    ArgumentError -> {:error, :invalid_attributes}
  end

  defp decode(_, _prepare), do: {:error, :invalid_attributes}

  defp load_modules do
    :ok = StoredTerms.load_keyed_atoms()
    Code.ensure_loaded!(Ref)
    :ok
  end
end
