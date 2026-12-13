defmodule MPP.Methods.Tempo.FeePayerPolicy do
  @moduledoc """
  Sponsor (fee-payer) gas-economics policy for Tempo transactions.

  When the server acts as fee payer it co-signs and broadcasts a client-signed
  `0x76` envelope, paying the gas from its own wallet. Without bounds, a malicious
  client embeds arbitrary gas parameters and drains that wallet
  (GHSA-vv77-66rf-pm86 — unbounded `max_fee_per_gas`/`max_priority_fee_per_gas`;
  GHSA-qpxh-ff8m-c62v — access-list padding). The same family covers *intrinsic*
  gas: padded/non-canonical calldata or a nonzero call `value` inflate what the
  sponsor pays without changing the decoded payment intent (mppx #602). This
  module bounds every signed envelope field the client controls — the gas
  fields, the total fee budget, the access list, the EIP-7702 authorization
  list, the optional key-authorization field, per-call value, and calldata
  canonicality — before the server co-signs.

  The model mirrors the mppx (TypeScript) and mpp-rs (Rust) reference SDKs:
  absolute ceilings with per-chain defaults, overridable per server. Checks
  (all comparisons match the references):

    * `gas_limit` in `1..policy.max_gas`
    * `max_fee_per_gas` in `1..policy.max_fee_per_gas`
    * `gas_limit * max_fee_per_gas <= policy.max_total_fee` (worst-case budget cap)
    * `max_priority_fee_per_gas <= max_fee_per_gas` and `<= policy.max_priority_fee_per_gas`
    * expiring nonce key required; `valid_before` present, at least
      `min_remaining_validity_seconds/0` (15s) after now rounded up to the next
      whole second, and within `policy.max_validity_window_seconds` of that
      same rounded-up now (bounds how long a sponsorship the server co-signs
      can sit broadcastable); a policy window below the 15s floor is rejected
    * access list empty (fee-payer call scopes never need one)
    * EIP-7702 authorization list empty (a sponsored payment never delegates
      account code; each entry is intrinsic gas the sponsor would pay)
    * key-authorization field absent unless the server itself pinned one via
      `expect_key_authorization/2`, in which case it must be byte-exact (a
      sponsored payment never provisions an access key the server did not verify)
    * every call carries zero native `value`
    * calldata for each recognized TIP-20 / DEX call is byte-exact canonical — no
      trailing padding or non-canonical high-order bytes that raise intrinsic gas
      without changing the decoded intent (ports mppx #602; unknown selectors are
      left to `Transaction.validate_call_scope/1`)

  Malformed envelopes (a list where a number is expected, a truncated
  envelope) never reach the policy: `Onchain.Tempo.Transaction.deserialize/1`
  rejects them.

  The validity window is an absolute `max_validity_window_seconds` cap (matching
  mpp-rs). mppx additionally ties the ceiling to `challengeExpires + 60s`; we do
  not, so a co-signed sponsorship stays broadcastable up to the full window even
  past challenge expiry — lower `max_validity_window_seconds` if you need a
  tighter, challenge-relative bound.

  ## Overrides

  Pass a `"fee_payer_policy"` map in `:method_config` to raise or lower any
  ceiling (`max_validity_window_seconds` is in seconds; the rest are wei). Each
  unset key falls back to the per-chain default:

      "fee_payer_policy" => %{
        "max_gas" => 2_000_000,
        "max_fee_per_gas" => 100_000_000_000,
        "max_priority_fee_per_gas" => 10_000_000_000,
        "max_total_fee" => 50_000_000_000_000_000,
        "max_validity_window_seconds" => 900,
        "max_in_flight_total_fee" => 500_000_000_000_000_000,
        "max_in_flight_reservations" => 100
      }

  > #### Not a substitute for simulation {: .warning}
  >
  > This policy bounds the *price* the server will pay. It does not catch a
  > `gas_limit` set too low to complete the call (GHSA-vj8p-hp9x-gh47): that
  > requires pre-broadcast simulation of the co-signed transaction.
  """

  alias MPP.Methods.Tempo.EnvelopeFields, as: TxFields
  alias MPP.Methods.Tempo.KeyAuthorization
  alias Onchain.Tempo.TIP20
  alias Onchain.Tempo.Transaction

  @moderato_chain_id 42_431
  @mainnet_chain_id 4217
  @path_usd "0x20c0000000000000000000000000000000000000"
  @usdc "0x20C000000000000000000000b9537d11c60E8b50"
  # OpenUSD, same address on mainnet and Moderato: mppx `tokens.ousd`
  # (refs/mppx/src/tempo/internal/defaults.ts:15, literal in src/cli/utils.ts:214),
  # mpp-rs `OUSD` (refs/mpp-rs/src/protocol/methods/tempo/mod.rs:186).
  @ousd "0x20c0000000000000000000006a37DA5C996874BE"

  # Expiring nonce key (U256::MAX) — sentinel both reference SDKs require for sponsored txs.
  @expiring_nonce_key Bitwise.bsl(1, 256) - 1

  # Recognized sponsored-call selectors whose calldata must be byte-exact canonical
  # (ports mppx #602). Single source of truth: onchain_tempo's TIP20 constants.
  @transfer_selector TIP20.transfer_selector()
  @approve_selector TIP20.approve_selector()
  @transfer_with_memo_selector TIP20.transfer_with_memo_selector()
  @swap_selector TIP20.swap_exact_amount_out_selector()

  # Defaults match mppx/mpp-rs. Gas/fee ceilings are wei;
  # `max_validity_window_seconds` is seconds. Only the priority-fee ceiling
  # differs per chain — Moderato testnet regularly needs a higher priority fee.
  @max_gas_default 2_000_000
  @max_fee_per_gas_default 100_000_000_000
  @max_priority_fee_per_gas_default 10_000_000_000
  @max_priority_fee_per_gas_moderato 50_000_000_000
  @max_total_fee_default 50_000_000_000_000_000
  @max_validity_window_seconds_default 15 * 60
  @max_in_flight_total_fee_default @max_total_fee_default * 10
  @max_in_flight_reservations_default 100

  # Minimum remaining validity a sponsored transaction must carry at co-sign and
  # again right before broadcast (mpp-rs `FEE_PAYER_MIN_REMAINING_VALIDITY_SECS`,
  # mppx `defaults.minRemainingValiditySeconds`).
  @min_remaining_validity_seconds 15

  @typedoc "Resolved sponsor gas-economics and validity-window ceilings."
  @type t :: %__MODULE__{
          max_gas: non_neg_integer(),
          max_fee_per_gas: non_neg_integer(),
          max_priority_fee_per_gas: non_neg_integer(),
          max_total_fee: non_neg_integer(),
          max_validity_window_seconds: non_neg_integer(),
          max_in_flight_total_fee: non_neg_integer(),
          max_in_flight_reservations: non_neg_integer(),
          expected_key_authorization: nil | list()
        }

  defstruct [
    :max_gas,
    :max_fee_per_gas,
    :max_priority_fee_per_gas,
    :max_total_fee,
    :max_validity_window_seconds,
    :max_in_flight_total_fee,
    :max_in_flight_reservations,
    expected_key_authorization: nil
  ]

  @doc """
  Resolve the policy for `chain_id`, applying optional `overrides`.

  `overrides` is a string-keyed map (`"max_gas"`, `"max_fee_per_gas"`,
  `"max_priority_fee_per_gas"`, `"max_total_fee"`,
  `"max_validity_window_seconds"`); non-integer or negative values are ignored
  in favor of the per-chain default.

  ## Examples

      iex> p = MPP.Methods.Tempo.FeePayerPolicy.resolve(42_431, nil)
      iex> {p.max_fee_per_gas, p.max_priority_fee_per_gas}
      {100_000_000_000, 50_000_000_000}

      iex> p = MPP.Methods.Tempo.FeePayerPolicy.resolve(4217, %{"max_gas" => 500_000})
      iex> {p.max_gas, p.max_priority_fee_per_gas}
      {500_000, 10_000_000_000}
  """
  @spec resolve(non_neg_integer(), map() | nil) :: t()
  def resolve(chain_id, overrides) do
    chain_id |> base_policy() |> apply_overrides(overrides || %{})
  end

  @doc """
  Return the default sponsor fee-token allowlist for `chain_id`, in priority order.

  OUSD, then the chain's default currency (USDC.e on mainnet, pathUSD on
  Moderato and unknown chains), then pathUSD, without duplicates. Matches mppx
  `defaultFeeTokens` (`src/tempo/internal/fee-token.ts`), which
  `defaultAllowedFeeTokens` (`src/tempo/internal/fee-payer.ts`) returns as the
  sponsor allowlist. mpp-rs `default_allowed_fee_tokens` allows pathUSD plus
  the chain default and leaves OUSD out.

  `MPP.Client.Providers.Tempo` tries the same list, in this order, when the
  payer cannot cover gas in the charge currency.
  """
  @spec default_allowed_fee_tokens(non_neg_integer()) :: [String.t()]
  def default_allowed_fee_tokens(chain_id) do
    chain_default =
      if chain_id == @mainnet_chain_id,
        do: @usdc,
        else: @path_usd

    Enum.uniq_by([@ousd, chain_default, @path_usd], &String.downcase/1)
  end

  @doc """
  Return true when `fee_token` is on the allowlist for `chain_id`.

  `overrides` is an optional list of hex addresses replacing the per-chain default.
  """
  @spec fee_token_allowed?(non_neg_integer(), String.t(), [String.t()] | nil) :: boolean()
  def fee_token_allowed?(chain_id, fee_token, overrides \\ nil) do
    allowed = overrides || default_allowed_fee_tokens(chain_id)
    Enum.any?(allowed, &Onchain.Address.equal?(&1, fee_token))
  end

  @spec base_policy(non_neg_integer()) :: t()
  defp base_policy(chain_id) do
    priority =
      if chain_id == @moderato_chain_id,
        do: @max_priority_fee_per_gas_moderato,
        else: @max_priority_fee_per_gas_default

    %__MODULE__{
      max_gas: @max_gas_default,
      max_fee_per_gas: @max_fee_per_gas_default,
      max_priority_fee_per_gas: priority,
      max_total_fee: @max_total_fee_default,
      max_validity_window_seconds: @max_validity_window_seconds_default,
      max_in_flight_total_fee: @max_in_flight_total_fee_default,
      max_in_flight_reservations: @max_in_flight_reservations_default
    }
  end

  @spec apply_overrides(t(), map()) :: t()
  defp apply_overrides(%__MODULE__{} = policy, overrides) do
    %{
      policy
      | max_gas: override(overrides, "max_gas", policy.max_gas),
        max_fee_per_gas: override(overrides, "max_fee_per_gas", policy.max_fee_per_gas),
        max_priority_fee_per_gas: override(overrides, "max_priority_fee_per_gas", policy.max_priority_fee_per_gas),
        max_total_fee: override(overrides, "max_total_fee", policy.max_total_fee),
        max_validity_window_seconds:
          override(overrides, "max_validity_window_seconds", policy.max_validity_window_seconds),
        max_in_flight_total_fee: override(overrides, "max_in_flight_total_fee", policy.max_in_flight_total_fee),
        max_in_flight_reservations: override(overrides, "max_in_flight_reservations", policy.max_in_flight_reservations)
    }
  end

  @spec override(map(), String.t(), non_neg_integer()) :: non_neg_integer()
  defp override(overrides, key, default) do
    case Map.get(overrides, key) do
      n when is_integer(n) and n >= 0 -> n
      _ -> default
    end
  end

  @doc """
  Minimum seconds of remaining validity a sponsored transaction must carry.

  Matches mpp-rs `FEE_PAYER_MIN_REMAINING_VALIDITY_SECS` and mppx
  `defaults.minRemainingValiditySeconds`.

  ## Examples

      iex> MPP.Methods.Tempo.FeePayerPolicy.min_remaining_validity_seconds()
      15
  """
  @spec min_remaining_validity_seconds() :: pos_integer()
  def min_remaining_validity_seconds, do: @min_remaining_validity_seconds

  @doc """
  Current unix time in seconds, rounded up to the next whole second.

  The reference point for every validity comparison in this module (mpp-rs
  `now.as_secs() + (subsec_nanos > 0)`, mppx `Math.ceil(now / 1000)`).

  `clock` is the Tempo `"clock"` method_config key: an optional zero-arity
  function returning the current unix time in milliseconds, which must advance
  with real time. `nil` reads the system clock.
  """
  @spec ceil_now((-> integer()) | nil) :: integer()
  def ceil_now(clock \\ nil)
  def ceil_now(nil), do: ceil_seconds(System.os_time(:millisecond))
  def ceil_now(clock) when is_function(clock, 0), do: ceil_seconds(clock.())

  defp ceil_seconds(ms), do: Integer.floor_div(ms + 999, 1000)

  @doc """
  Check that `valid_before` leaves at least `min_remaining_validity_seconds/0`
  after `now` (unix seconds, already rounded up; defaults to `ceil_now/0`).

  Runs before co-signing and again immediately before broadcasting a sponsored
  transaction. Returns `:ok` or `{:error, reason}` (binary).

  ## Examples

      iex> MPP.Methods.Tempo.FeePayerPolicy.check_remaining_validity(1_015, 1_000)
      :ok

      iex> {:error, _reason} = MPP.Methods.Tempo.FeePayerPolicy.check_remaining_validity(1_014, 1_000)
  """
  @spec check_remaining_validity(non_neg_integer() | nil, integer()) :: :ok | {:error, String.t()}
  def check_remaining_validity(valid_before, now \\ ceil_now())

  def check_remaining_validity(valid_before, now) when is_integer(valid_before) and is_integer(now) do
    if valid_before < now + @min_remaining_validity_seconds do
      {:error,
       "fee-payer transaction needs at least #{@min_remaining_validity_seconds}s of remaining validity " <>
         "(valid_before #{valid_before}, now #{now})"}
    else
      :ok
    end
  end

  def check_remaining_validity(_valid_before, _now), do: {:error, "fee-payer transaction must declare valid_before"}

  @doc """
  Pin the key-authorization field the sponsored transaction must carry.

  A sponsored `0x76` envelope may not carry a key authorization at all unless
  the server built the transaction itself around one it has already verified
  (subscription activation). `nil` (the default) rejects any key-authorization
  field; a `KeyAuthorization` struct requires the envelope's field to equal
  `KeyAuthorization.transaction_field/1` of that struct exactly.
  """
  @spec expect_key_authorization(t(), KeyAuthorization.t() | nil) :: t()
  def expect_key_authorization(%__MODULE__{} = policy, nil), do: %{policy | expected_key_authorization: nil}

  def expect_key_authorization(%__MODULE__{} = policy, %KeyAuthorization{} = authorization),
    do: %{policy | expected_key_authorization: KeyAuthorization.transaction_field(authorization)}

  @doc """
  Validate a transaction's gas economics and validity window against `policy`.

  Returns `:ok` or `{:error, reason}` (binary). Fields are read from the parsed
  `0x76` envelope. The validity-window check is evaluated against the current
  system time rounded up to the next whole second (`ceil_now/0`); pass
  `validate/3` with an explicit `now` (unix seconds) to make the comparison
  deterministic.
  """
  @spec validate(Transaction.t(), t()) :: :ok | {:error, String.t()}
  def validate(%Transaction{} = tx, %__MODULE__{} = policy) do
    case measure(tx, policy) do
      {:ok, _measurement} -> :ok
      {:error, _reason} = error -> error
    end
  end

  @doc """
  Like `validate/2`, but evaluates the validity window against `now`
  (unix seconds) instead of the system clock.
  """
  @spec validate(Transaction.t(), t(), integer()) :: :ok | {:error, String.t()}
  def validate(%Transaction{} = tx, %__MODULE__{} = policy, now) when is_integer(now) do
    case measure(tx, policy, now) do
      {:ok, _measurement} -> :ok
      {:error, _reason} = error -> error
    end
  end

  @doc """
  Validate a sponsored transaction and return its worst-case fee and expiry.

  The returned values are derived from the same envelope fields accepted by
  `validate/2`, so aggregate budgeting and per-transaction policy cannot drift.
  """
  @spec measure(Transaction.t(), t()) ::
          {:ok, %{total_fee: pos_integer(), valid_before: pos_integer()}} | {:error, String.t()}
  def measure(%Transaction{} = tx, %__MODULE__{} = policy) do
    measure(tx, policy, ceil_now())
  end

  @doc """
  Like `measure/2`, evaluated against an explicit unix timestamp.
  """
  @spec measure(Transaction.t(), t(), integer()) ::
          {:ok, %{total_fee: pos_integer(), valid_before: pos_integer()}} | {:error, String.t()}
  def measure(%Transaction{} = tx, %__MODULE__{} = policy, now) when is_integer(now) do
    %Transaction{gas_limit: gas_limit, max_fee_per_gas: max_fee, max_priority_fee_per_gas: max_priority} = tx

    with :ok <- check_gas(gas_limit, policy),
         :ok <- check_max_fee(max_fee, policy),
         :ok <- check_total_fee(gas_limit, max_fee, policy),
         :ok <- check_priority(max_priority, max_fee, policy),
         :ok <- check_nonce_key(tx),
         {:ok, valid_before} <- check_validity_window(tx, policy, now),
         :ok <- check_access_list(tx),
         :ok <- check_authorization_list(tx),
         :ok <- check_key_authorization(tx, policy),
         :ok <- check_call_values(tx),
         :ok <- check_canonical_calls(tx) do
      {:ok, %{total_fee: gas_limit * max_fee, valid_before: valid_before}}
    end
  end

  @spec check_gas(non_neg_integer(), t()) :: :ok | {:error, String.t()}
  defp check_gas(gas, %{max_gas: max}) when gas > 0 and gas <= max, do: :ok

  defp check_gas(gas, %{max_gas: max}), do: {:error, "fee-payer gas_limit #{gas} outside allowed range (1..#{max})"}

  @spec check_max_fee(non_neg_integer(), t()) :: :ok | {:error, String.t()}
  defp check_max_fee(fee, %{max_fee_per_gas: max}) when fee > 0 and fee <= max, do: :ok

  defp check_max_fee(fee, %{max_fee_per_gas: max}),
    do: {:error, "fee-payer max_fee_per_gas #{fee} outside allowed range (1..#{max})"}

  @spec check_total_fee(non_neg_integer(), non_neg_integer(), t()) :: :ok | {:error, String.t()}
  defp check_total_fee(gas, fee, %{max_total_fee: max}) do
    total = gas * fee

    if total <= max,
      do: :ok,
      else: {:error, "fee-payer total fee budget #{total} exceeds maximum #{max}"}
  end

  @spec check_priority(non_neg_integer(), non_neg_integer(), t()) :: :ok | {:error, String.t()}
  defp check_priority(priority, max_fee, %{max_priority_fee_per_gas: max}) do
    cond do
      priority > max_fee ->
        {:error, "fee-payer max_priority_fee_per_gas #{priority} exceeds max_fee_per_gas #{max_fee}"}

      priority > max ->
        {:error, "fee-payer max_priority_fee_per_gas #{priority} exceeds maximum #{max}"}

      true ->
        :ok
    end
  end

  @spec check_nonce_key(Transaction.t()) :: :ok | {:error, String.t()}
  defp check_nonce_key(%Transaction{nonce_key: @expiring_nonce_key}), do: :ok
  defp check_nonce_key(_tx), do: {:error, "fee-payer transaction must use the expiring nonce key"}

  @spec check_validity_window(Transaction.t(), t(), integer()) ::
          {:ok, pos_integer()} | {:error, String.t()}
  defp check_validity_window(%Transaction{valid_before: valid_before}, %{max_validity_window_seconds: max}, now) do
    cond do
      is_nil(valid_before) ->
        {:error, "fee-payer transaction must declare valid_before"}

      max < @min_remaining_validity_seconds ->
        {:error, "sponsor max_validity_window_seconds #{max} is below the #{@min_remaining_validity_seconds}s minimum"}

      valid_before <= now ->
        {:error, "fee-payer transaction already expired (valid_before #{valid_before} <= now #{now})"}

      valid_before < now + @min_remaining_validity_seconds ->
        check_remaining_validity(valid_before, now)

      valid_before - now > max ->
        {:error, "fee-payer validity window #{valid_before - now}s exceeds maximum #{max}s"}

      true ->
        {:ok, valid_before}
    end
  end

  @spec check_access_list(Transaction.t()) :: :ok | {:error, String.t()}
  defp check_access_list(%Transaction{access_list: []}), do: :ok

  defp check_access_list(%Transaction{access_list: list}),
    do: {:error, "fee-payer transaction must not declare an access list (#{length(list)} entries)"}

  @spec check_authorization_list(Transaction.t()) :: :ok | {:error, String.t()}
  defp check_authorization_list(%Transaction{tempo_authorization_list: []}), do: :ok

  defp check_authorization_list(%Transaction{tempo_authorization_list: list}),
    do: {:error, "fee-payer transaction must not declare an authorization list (#{length(list)} entries)"}

  # The pin compares the key_authorization RLP item of the canonical envelope byte
  # for byte with `KeyAuthorization.transaction_field/1` of the verified struct.
  @spec check_key_authorization(Transaction.t(), t()) :: :ok | {:error, String.t()}
  defp check_key_authorization(%Transaction{key_authorization: nil}, %{expected_key_authorization: nil}), do: :ok

  defp check_key_authorization(%Transaction{key_authorization: nil}, _policy),
    do: {:error, "fee-payer transaction is missing the expected key authorization"}

  defp check_key_authorization(_tx, %{expected_key_authorization: nil}),
    do: {:error, "fee-payer transaction must not carry a key authorization"}

  defp check_key_authorization(tx, %{expected_key_authorization: expected}) do
    case TxFields.key_authorization_field(tx) do
      {:ok, ^expected} -> :ok
      {:ok, _other} -> {:error, "fee-payer transaction key authorization does not match the verified authorization"}
      {:error, reason} -> {:error, reason}
    end
  end

  @spec check_call_values(Transaction.t()) :: :ok | {:error, String.t()}
  defp check_call_values(%Transaction{calls: calls}) do
    case Enum.find_index(calls, fn %{value: value} -> value != 0 end) do
      nil -> :ok
      index -> {:error, "fee-payer transaction call #{index} value is not allowed (must be zero)"}
    end
  end

  @spec check_canonical_calls(Transaction.t()) :: :ok | {:error, String.t()}
  defp check_canonical_calls(%Transaction{calls: calls}) do
    case Enum.find_index(calls, &(not canonical_call?(&1))) do
      nil -> :ok
      index -> {:error, "fee-payer transaction call #{index} calldata is not canonical"}
    end
  end

  # Recognized TIP-20 / stablecoin-DEX calls must carry byte-exact canonical ABI
  # calldata: exact length, zero high-order padding on address/uint128 words. A client
  # cannot append trailing bytes or dirty the padding to inflate the sponsor's intrinsic
  # gas (16 gas/byte) while decoding to the same payment intent. Ports mppx #602
  # (refs/mppx/src/tempo/internal/fee-payer.ts:330-388, changeset fix-fee-payer-intrinsic-gas),
  # reproducing its decode→re-encode-and-compare via fixed bitstring patterns since all four
  # functions take only static ABI args. Unknown selectors pass here — call scope is gated
  # separately by Transaction.validate_call_scope/1 before this policy runs.
  @spec canonical_call?(Transaction.call()) :: boolean()
  defp canonical_call?(%{input: <<@transfer_selector, 0::96, _to::binary-size(20), _amount::binary-size(32)>>}), do: true

  defp canonical_call?(%{input: <<@approve_selector, 0::96, _spender::binary-size(20), _amount::binary-size(32)>>}),
    do: true

  defp canonical_call?(%{
         input:
           <<@transfer_with_memo_selector, 0::96, _to::binary-size(20), _amt::binary-size(32), _memo::binary-size(32)>>
       }), do: true

  defp canonical_call?(%{
         input:
           <<@swap_selector, 0::96, _token_in::binary-size(20), 0::96, _token_out::binary-size(20), 0::128,
             _amount_out::binary-size(16), 0::128, _max_amount_in::binary-size(16)>>
       }), do: true

  defp canonical_call?(%{input: <<selector::binary-size(4), _rest::binary>>})
       when selector not in [@transfer_selector, @approve_selector, @transfer_with_memo_selector, @swap_selector],
       do: true

  defp canonical_call?(_call), do: false
end
