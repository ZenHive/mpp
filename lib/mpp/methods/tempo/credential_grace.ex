defmodule MPP.Methods.Tempo.CredentialGrace do
  @moduledoc false

  alias MPP.Errors
  alias MPP.Methods.Shared

  # refs/mppx/src/tempo/internal/zone.ts, redemptionGraceMs
  @max_ms to_timeout(minute: 5)

  @doc false
  @spec max_ms() :: pos_integer()
  def max_ms, do: @max_ms

  @doc false
  @spec validate!(map()) :: :ok
  def validate!(config) do
    if Map.get(config, "credential_grace_ms", 0) not in 0..@max_ms do
      raise ArgumentError, "Tempo credential_grace_ms must be an integer between 0 and #{@max_ms}"
    end

    :ok
  end

  @doc false
  @spec window(map()) :: non_neg_integer()
  def window(%{"challenge_hash_grace" => true, "credential_grace_ms" => ms}) when ms in 1..@max_ms, do: ms
  def window(_config), do: 0

  @doc false
  @spec before_deadline?(DateTime.t(), non_neg_integer(), DateTime.t()) :: boolean()
  def before_deadline?(expires, grace_ms, now), do: DateTime.diff(now, expires, :microsecond) < grace_ms * 1000

  # Other servers sharing a store may grant the full window on the same signed challenge.
  @doc false
  @spec replay_expires(map()) :: String.t() | nil
  def replay_expires(%{"challenge_hash_grace" => true, "challenge_expires" => expires}) when is_binary(expires) do
    {:ok, at, _offset} = DateTime.from_iso8601(expires)
    at |> DateTime.add(@max_ms, :millisecond) |> DateTime.to_iso8601()
  end

  def replay_expires(config), do: config["challenge_expires"]

  @doc false
  @spec presentation_expiry(map()) :: {:ok, DateTime.t() | nil} | {:error, Errors.t()}
  def presentation_expiry(%{"challenge_expires" => expires} = config) when is_binary(expires) do
    case DateTime.from_iso8601(expires) do
      {:ok, expiry, _offset} ->
        if before_deadline?(expiry, window(config), DateTime.utc_now()), do: {:ok, expiry}, else: expired()

      _error ->
        {:error, Errors.new(:invalid_challenge, "Challenge expires is not a valid ISO 8601 timestamp")}
    end
  end

  def presentation_expiry(_config), do: {:ok, nil}

  @doc false
  @spec check_settlement(map(), map(), DateTime.t() | nil) :: :ok | {:error, Errors.t()}
  def check_settlement(_config, _receipt, nil), do: :ok

  def check_settlement(config, receipt, expiry) do
    if DateTime.before?(DateTime.utc_now(), expiry), do: :ok, else: check_block(receipt, config, expiry)
  end

  # Tempo's timestampMillis preserves the fractional second of the inclusion block.
  defp check_block(%{block_hash: "0x" <> hex = hash}, config, expiry) when byte_size(hex) == 64 do
    opts = [rpc_url: config["rpc_url"], req_options: config["req_options"] || []]

    with true <- MPP.Hex.hex_string?(hex),
         {:ok, %{"hash" => ^hash, "timestampMillis" => "0x" <> digits}} <-
           Onchain.RPC.call("eth_getBlockByHash", [hash, false], opts),
         true <- byte_size(digits) in 1..16 and MPP.Hex.hex_string?(digits),
         {:ok, settled_at} <- DateTime.from_unix(String.to_integer(digits, 16), :millisecond) do
      if DateTime.before?(settled_at, expiry), do: :ok, else: expired()
    else
      _unavailable -> {:error, Shared.internal_payment_error()}
    end
  end

  defp check_block(_receipt, _config, _expiry), do: {:error, Shared.internal_payment_error()}

  defp expired, do: {:error, Errors.new(:payment_expired, "Challenge has expired")}
end
