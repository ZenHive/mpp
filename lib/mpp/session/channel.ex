defmodule MPP.Session.Channel do
  @moduledoc """
  State and identity for an MPP payment channel.

  Tempo TIP-1034 channel IDs are keccak256 of the ABI-encoded identity
  descriptor. XRPL PayChannel IDs are SHA-512Half of the `0x0078` space key,
  source AccountID, destination AccountID and create Sequence (or TicketSequence),
  per the PayChannel ledger-entry ID format. `new/1` accepts EVM addresses or
  XRPL classic addresses; `token` may be an EVM address or `"XRP"`.

  Channel lifecycle is deliberately small: a new channel is `:open`, may be
  activated once, and an active channel may be closed once.

  `proof` holds the highest accepted settlement material: the cumulative
  amount and its voucher or claim signature, plus the XRPL ledger PublicKey
  (`nil` for Tempo), and after on-chain settlement the settling `tx_hash`.

  `verified_payer` is the payer authenticated by the opening transaction, or
  `nil` when the open did not authenticate one. Later actions leave it unchanged.

  Accounting fields, with the mppx `ChannelStore.State` field each one mirrors
  (`refs/mppx/src/tempo/session/server/ChannelStore.ts:312-386`). Timestamps are
  Unix milliseconds:

    * `created_at` — when the channel was opened (`createdAt`)
    * `onchain_verified_at` — when the escrow was last read open, recorded only while
      `voucher_state_max_age_ms` is set (`onChainVerifiedAt`)
    * `retained_proofs` — accepted vouchers below `proof`, ascending, that a
      settlement may capture once `spent` covers them (`retainedVouchers`). Empty
      unless the route sets `"retain_vouchers"`; see `MPP.Session.Settlement`
    * `pending_settlement` — the voucher of a settlement that may still land;
      credits keep `spent` at or above its amount (`pendingSettlement`)
    * `last_settlement` — time, amount and unit count of the last recorded
      settlement (`lastSettlementAt` / `lastSettlementSpent` / `lastSettlementUnits`)
    * `close_requested_at` — timestamp of the latest block in which
      `MPP.Session.CloseSupervisor` saw the recorded close request (`closeRequestedAt`)
    * `close_expires_at` — when a supervised close can no longer land (`pendingCloseAt`
      plus its validity); `nil` for a client-initiated close
    * `idempotency_markers` — keyed charge and credit outcomes (`idempotencyMarkers`)
  """

  import Bitwise, only: [<<<: 2]

  alias MPP.Methods.XRPL.Codec
  alias MPP.Methods.XRPL.RPC
  alias Onchain.Address
  alias Onchain.Hash
  alias Onchain.Hex

  @channel_id_types "(address,address,address,address,bytes32,address,bytes32,address,uint256)"
  @max_chain_id (1 <<< 256) - 1

  @type status :: :open | :active | :closed
  @type action :: :open | :top_up | :voucher | :close
  @type proof :: %{
          required(:amount) => non_neg_integer(),
          required(:signature) => String.t(),
          required(:public_key) => String.t() | nil,
          optional(:tx_hash) => String.t()
        }
  @type marker :: %{
          amount: non_neg_integer(),
          units: non_neg_integer(),
          expires_at: integer(),
          outcome: :charged | :credited | credit_decline_reason()
        }
  @type credit_decline_reason :: :finalized | :closing | :exceeds_spent | :below_settled
  @type id_params :: %{
          payer: String.t(),
          payee: String.t(),
          operator: String.t(),
          token: String.t(),
          salt: String.t(),
          authorized_signer: String.t(),
          expiring_nonce_hash: String.t(),
          escrow_contract: String.t(),
          chain_id: non_neg_integer()
        }
  @type t :: %__MODULE__{
          channel_id: String.t(),
          chain_id: non_neg_integer() | nil,
          escrow: String.t() | nil,
          opening_commitment: <<_::256>> | nil,
          payer: String.t(),
          recipient: String.t(),
          token: String.t(),
          authorized_signer: String.t() | nil,
          deposit: non_neg_integer(),
          cumulative_amount: non_neg_integer(),
          spent: non_neg_integer(),
          settled: non_neg_integer(),
          units: non_neg_integer(),
          status: status(),
          closing: boolean(),
          close_requested: boolean(),
          proof: proof() | nil,
          verified_payer: String.t() | nil,
          created_at: integer() | nil,
          onchain_verified_at: integer() | nil,
          retained_proofs: [proof()],
          pending_settlement: %{proof: proof(), expires_at: integer()} | nil,
          last_settlement: %{at: integer(), spent: non_neg_integer(), units: non_neg_integer()} | nil,
          close_requested_at: integer() | nil,
          close_expires_at: integer() | nil,
          idempotency_markers: %{optional(String.t()) => marker()}
        }

  @enforce_keys [:channel_id, :payer, :recipient, :token, :deposit]
  defstruct [
    :channel_id,
    :chain_id,
    :escrow,
    :opening_commitment,
    :payer,
    :recipient,
    :token,
    :deposit,
    authorized_signer: nil,
    cumulative_amount: 0,
    spent: 0,
    settled: 0,
    units: 0,
    status: :open,
    closing: false,
    close_requested: false,
    proof: nil,
    verified_payer: nil,
    created_at: nil,
    onchain_verified_at: nil,
    retained_proofs: [],
    pending_settlement: nil,
    last_settlement: nil,
    close_requested_at: nil,
    close_expires_at: nil,
    idempotency_markers: %{}
  ]

  # refs/mppx/src/tempo/session/server/ChannelStore.ts:569 `maxRetainedVouchers`
  @max_retained_proofs 16

  @doc """
  Rebuild a channel struct so fields added in later releases carry their
  defaults. Stores that persist `%Channel{}` terms (e.g. via `term_to_binary/1`)
  can hand back structs written by an earlier version; `MPP.Session.Store`
  applies this on every read. A `:verified_payer` that 0.29.0 stored inside
  `proof` moves to the `verified_payer` field when it equals `payer` and the
  field is unset; otherwise it is dropped.
  """
  @spec upgrade(t()) :: t()
  def upgrade(%__MODULE__{} = channel) do
    struct(__MODULE__, channel |> Map.from_struct() |> move_verified_payer())
  end

  defp move_verified_payer(%{proof: %{verified_payer: legacy} = proof, payer: payer} = fields) do
    attested = fields[:verified_payer] || if(legacy == payer, do: payer)
    Map.merge(fields, %{proof: Map.delete(proof, :verified_payer), verified_payer: attested})
  end

  defp move_verified_payer(fields), do: fields

  @doc "Create validated channel state in the `:open` status."
  @spec new(keyword()) :: {:ok, t()} | {:error, term()}
  def new(opts) when is_list(opts) do
    deposit = Keyword.get(opts, :deposit)
    cumulative_amount = Keyword.get(opts, :cumulative_amount, 0)
    spent = Keyword.get(opts, :spent, 0)
    settled = Keyword.get(opts, :settled, 0)
    units = Keyword.get(opts, :units, 0)
    proof = Keyword.get(opts, :proof)

    with {:ok, channel_id} <- normalize_id(Keyword.get(opts, :channel_id)),
         {:ok, escrow} <- normalize_route(Keyword.get(opts, :chain_id), Keyword.get(opts, :escrow)),
         {:ok, commitment} <- normalize_commitment(Keyword.get(opts, :opening_commitment)),
         {:ok, payer} <- normalize_address(Keyword.get(opts, :payer), :payer),
         {:ok, recipient} <- normalize_address(Keyword.get(opts, :recipient), :recipient),
         {:ok, token} <- normalize_address(Keyword.get(opts, :token), :token),
         {:ok, authorized_signer} <- normalize_optional_address(Keyword.get(opts, :authorized_signer)),
         :ok <- validate_amount(deposit, :deposit),
         :ok <- validate_amount(cumulative_amount, :cumulative_amount),
         :ok <- validate_amount(spent, :spent),
         :ok <- validate_amount(settled, :settled),
         :ok <- validate_settled(settled, spent),
         :ok <- validate_amount(units, :units),
         :ok <- validate_balance(deposit, cumulative_amount, spent),
         {:ok, proof} <- normalize_proof(proof, cumulative_amount) do
      {:ok,
       %__MODULE__{
         channel_id: channel_id,
         chain_id: Keyword.get(opts, :chain_id),
         escrow: escrow,
         opening_commitment: commitment,
         payer: payer,
         recipient: recipient,
         token: token,
         authorized_signer: authorized_signer,
         deposit: deposit,
         cumulative_amount: cumulative_amount,
         spent: spent,
         settled: settled,
         units: units,
         proof: proof
       }}
    end
  end

  @doc "Create validated channel state, raising `ArgumentError` on invalid input."
  @spec new!(keyword()) :: t()
  def new!(opts) do
    case new(opts) do
      {:ok, channel} -> channel
      {:error, reason} -> raise ArgumentError, "invalid session channel: #{inspect(reason)}"
    end
  end

  @doc "Move an open channel to the active state."
  @spec activate(t()) :: {:ok, t()} | {:error, {:invalid_transition, status(), :active}}
  def activate(%__MODULE__{status: :open} = channel), do: {:ok, %{channel | status: :active}}

  def activate(%__MODULE__{status: status}), do: {:error, {:invalid_transition, status, :active}}

  @doc """
  Move an active channel to the closed state.

  A channel reserved by `mark_closing/1` is closed only by the holder of that
  reservation, which releases it with `clear_closing/1` first.
  """
  @spec close(t()) :: {:ok, t()} | {:error, :channel_closing | {:invalid_transition, status(), :closed}}
  def close(%__MODULE__{status: :active, closing: true}), do: {:error, :channel_closing}
  def close(%__MODULE__{status: :active} = channel), do: {:ok, %{channel | status: :closed}}

  def close(%__MODULE__{status: status}), do: {:error, {:invalid_transition, status, :closed}}

  @doc """
  Reserve an active channel for an on-chain close.

  While a close is pending the channel accepts no vouchers, spends, top-ups or
  competing closes, so the settled amount cannot fall behind what was spent
  (mpp-rs `ChannelState::mark_pending_close`).
  """
  @spec mark_closing(t()) :: {:ok, t()} | {:error, :channel_closing | {:invalid_transition, status(), :closed}}
  def mark_closing(%__MODULE__{status: :active, closing: false} = channel), do: {:ok, %{channel | closing: true}}
  def mark_closing(%__MODULE__{status: :active, closing: true}), do: {:error, :channel_closing}
  def mark_closing(%__MODULE__{status: status}), do: {:error, {:invalid_transition, status, :closed}}

  @doc """
  Record that the escrow reports a pending or completed on-chain close.

  The channel then accepts no further vouchers, spends or top-ups. Unlike
  `mark_closing/1` it does not reserve a server-side close: the highest
  accepted voucher can still be settled through the close path.
  """
  @spec mark_close_requested(t()) :: t()
  def mark_close_requested(%__MODULE__{} = channel), do: %{channel | close_requested: true}

  @doc """
  Apply a live on-chain read of the escrow to an active channel.

  `deposit` replaces the stored deposit and must still cover the accepted
  cumulative amount. `settled` only ever moves up and raises
  `cumulative_amount` to at least itself. `spent` is raised to the settled
  amount only when the settlement exceeds the accepted cumulative amount;
  settling an accepted voucher leaves its unspent credit available.
  """
  @spec apply_onchain_state(t(), non_neg_integer(), non_neg_integer()) :: {:ok, t()} | {:error, term()}
  def apply_onchain_state(%__MODULE__{status: :closed}, _deposit, _settled),
    do: {:error, {:invalid_transition, :closed, :active}}

  def apply_onchain_state(%__MODULE__{closing: true}, _deposit, _settled), do: {:error, :channel_closing}
  def apply_onchain_state(%__MODULE__{close_requested: true}, _deposit, _settled), do: {:error, :channel_close_requested}

  def apply_onchain_state(%__MODULE__{} = channel, deposit, settled)
      when is_integer(deposit) and is_integer(settled) and settled >= 0 and settled <= deposit do
    %{settled: settled, spent: spent, cumulative_amount: cumulative_amount} = fold_settled(channel, settled)

    if cumulative_amount > deposit do
      {:error, :deposit_below_cumulative}
    else
      {:ok,
       %{
         channel
         | deposit: deposit,
           settled: settled,
           spent: spent,
           cumulative_amount: cumulative_amount
       }}
    end
  end

  def apply_onchain_state(_channel, _deposit, _settled), do: {:error, {:invalid_amount, :deposit}}

  # `settled` only moves up and raises `cumulative_amount` to at least itself.
  # Settling a voucher this channel accepted does not deliver its unspent
  # credit, so `spent` rises only for a settlement above the accepted amount
  # (mpp-rs `session_method/stream.rs`).
  defp fold_settled(%__MODULE__{} = channel, settled) do
    settled = max(settled, channel.settled)
    spent = if settled > channel.cumulative_amount, do: max(channel.spent, settled), else: channel.spent

    %{settled: settled, spent: spent, cumulative_amount: max(channel.cumulative_amount, settled)}
  end

  @doc "Release a pending close after the on-chain close definitively failed."
  @spec clear_closing(t()) :: t()
  def clear_closing(%__MODULE__{} = channel), do: %{channel | closing: false, close_expires_at: nil}

  @doc """
  Fold the escrow's settled amount into a channel in any state.

  `settled` only moves up; see `apply_onchain_state/3` for its effect on
  `spent` and `cumulative_amount`.
  """
  @spec fold_onchain_settled(t(), non_neg_integer()) :: t()
  def fold_onchain_settled(%__MODULE__{} = channel, settled) when is_integer(settled) and settled >= 0,
    do: Map.merge(channel, fold_settled(channel, settled))

  @doc """
  Close a channel whose deposit left the escrow on-chain, whatever its state.

  The deposit becomes zero and a recorded close request is cleared. `settled` is the total the escrow paid the payee. `spent` stays unchanged, so
  `settled < spent` records spend that was never captured
  (`refs/mppx/src/tempo/session/server/ChannelStore.ts:760` `finalizeClosedChannelState`).
  """
  @spec finalize_onchain(t(), non_neg_integer(), String.t() | nil) :: t()
  def finalize_onchain(%__MODULE__{} = channel, settled, tx_hash \\ nil) when is_integer(settled) and settled >= 0 do
    proof = if channel.proof && tx_hash, do: Map.put(channel.proof, :tx_hash, tx_hash), else: channel.proof

    %{
      clear_closing(channel)
      | status: :closed,
        deposit: 0,
        close_requested: false,
        close_requested_at: nil,
        settled: max(channel.settled, settled),
        proof: proof
    }
  end

  @doc "Authorized-but-unspent voucher balance (`cumulative_amount - spent`)."
  @spec available_balance(t()) :: non_neg_integer()
  def available_balance(%__MODULE__{cumulative_amount: cumulative_amount, spent: spent}) do
    cumulative_amount - spent
  end

  @doc """
  Unvouchered remainder of the on-channel deposit (`deposit - cumulative_amount`),
  or zero once the deposit left the escrow.
  """
  @spec remaining_deposit(t()) :: non_neg_integer()
  def remaining_deposit(%__MODULE__{deposit: deposit, cumulative_amount: cumulative_amount}) do
    max(deposit - cumulative_amount, 0)
  end

  @doc "Build the method-specific settlement proof retained for a claim."
  @spec new_proof(non_neg_integer(), String.t(), String.t() | nil) :: proof()
  def new_proof(amount, signature, public_key), do: %{amount: amount, signature: signature, public_key: public_key}

  @doc """
  Raise the accepted cumulative voucher amount. Equal amounts are idempotent.

  With `retain_superseded: true` an escrow-backed channel keeps the voucher that
  `proof` replaces in `retained_proofs`, up to 16 of them. By default it is
  dropped.
  """
  @spec apply_voucher(t(), non_neg_integer(), proof() | nil, keyword()) :: {:ok, t()} | {:error, term()}
  def apply_voucher(channel, amount, proof \\ nil, opts \\ [])

  def apply_voucher(%__MODULE__{status: :closed}, _amount, _proof, _opts),
    do: {:error, {:invalid_transition, :closed, :active}}

  def apply_voucher(%__MODULE__{closing: true}, _amount, _proof, _opts), do: {:error, :channel_closing}
  def apply_voucher(%__MODULE__{close_requested: true}, _amount, _proof, _opts), do: {:error, :channel_close_requested}

  def apply_voucher(%__MODULE__{} = channel, amount, proof, opts) when is_integer(amount) and amount >= 0 do
    cond do
      amount > channel.deposit ->
        {:error, :amount_exceeds_deposit}

      amount < channel.cumulative_amount ->
        {:error, :voucher_not_monotonic}

      true ->
        channel
        |> Map.put(:cumulative_amount, amount)
        |> put_highest_proof(amount, proof, opts[:retain_superseded] == true)
        |> maybe_activate()
    end
  end

  def apply_voucher(_channel, _amount, _proof, _opts), do: {:error, {:invalid_amount, :cumulative_amount}}

  @doc """
  Replace the channel deposit with a verified on-chain total deposit.

  `deposit` is the escrow's confirmed total after a top-up, never a
  client-claimed increment, and must exceed the current deposit. `settled`
  is the escrow's confirmed settled amount; it is folded in as in
  `apply_onchain_state/3`, so settling an accepted voucher leaves its unspent
  credit available and only a settlement above the accepted amount raises
  `spent` (never increased by it).
  """
  @spec apply_verified_deposit(t(), pos_integer(), non_neg_integer()) :: {:ok, t()} | {:error, term()}
  def apply_verified_deposit(channel, deposit, settled \\ 0)

  def apply_verified_deposit(%__MODULE__{status: :closed}, _deposit, _settled),
    do: {:error, {:invalid_transition, :closed, :active}}

  def apply_verified_deposit(%__MODULE__{closing: true}, _deposit, _settled), do: {:error, :channel_closing}

  def apply_verified_deposit(%__MODULE__{close_requested: true}, _deposit, _settled),
    do: {:error, :channel_close_requested}

  def apply_verified_deposit(%__MODULE__{deposit: current} = channel, deposit, settled)
      when is_integer(deposit) and deposit > current and is_integer(settled) and settled >= 0 and settled <= deposit do
    {:ok, Map.merge(%{channel | deposit: deposit}, fold_settled(channel, settled))}
  end

  def apply_verified_deposit(%__MODULE__{deposit: current}, deposit, _settled)
      when is_integer(deposit) and deposit <= current, do: {:error, :deposit_not_increased}

  def apply_verified_deposit(%__MODULE__{}, deposit, _settled) when is_integer(deposit),
    do: {:error, {:invalid_amount, :settled}}

  def apply_verified_deposit(_channel, _deposit, _settled), do: {:error, {:invalid_amount, :deposit}}

  @doc "Deduct a per-request spend from the authorized voucher balance."
  @spec apply_spend(t(), non_neg_integer()) :: {:ok, t()} | {:error, term()}
  def apply_spend(%__MODULE__{status: :closed}, _amount), do: {:error, {:invalid_transition, :closed, :active}}
  def apply_spend(%__MODULE__{closing: true}, _amount), do: {:error, :channel_closing}
  def apply_spend(%__MODULE__{close_requested: true}, _amount), do: {:error, :channel_close_requested}

  def apply_spend(%__MODULE__{} = channel, 0), do: {:ok, channel}

  def apply_spend(%__MODULE__{} = channel, amount) when is_integer(amount) and amount > 0 do
    if available_balance(channel) >= amount do
      {:ok, %{channel | spent: channel.spent + amount, units: channel.units + 1}}
    else
      {:error, :insufficient_balance}
    end
  end

  def apply_spend(_channel, _amount), do: {:error, {:invalid_amount, :spent}}

  @doc """
  Return an amount, and optionally charge units, to the unspent balance.

  Declined when the channel is closed or closing, or when `spent` would fall
  below zero or below what settled, or at `now` may still settle, on-chain
  (`refs/mppx/src/tempo/session/server/ChannelStore.ts:1540` `creditDeclineReason`).
  """
  @spec apply_credit(t(), pos_integer(), non_neg_integer(), integer()) ::
          {:ok, t()} | {:error, credit_decline_reason()}
  def apply_credit(%__MODULE__{} = channel, amount, units, now)
      when is_integer(amount) and amount > 0 and is_integer(units) and units >= 0 do
    case credit_decline_reason(channel, amount, now) do
      nil -> {:ok, %{channel | spent: channel.spent - amount, units: max(channel.units - units, 0)}}
      reason -> {:error, reason}
    end
  end

  defp credit_decline_reason(channel, amount, now) do
    floor = max(channel.settled, live_settlement_amount(channel, now))

    cond do
      channel.status == :closed -> :finalized
      channel.closing or channel.close_requested -> :closing
      amount > channel.spent -> :exceeds_spent
      channel.spent - amount < floor -> :below_settled
      true -> nil
    end
  end

  defp live_settlement_amount(%__MODULE__{pending_settlement: %{proof: proof, expires_at: expires_at}}, now)
       when expires_at > now, do: proof.amount

  defp live_settlement_amount(_channel, _now), do: 0

  @doc """
  The largest accepted voucher a settlement may capture, or `nil`.

  The escrow's `settle` captures a voucher's whole cumulative amount, so the
  voucher must be within `spent` and above `settled`
  (`refs/mppx/src/tempo/session/server/ChannelStore.ts:623` `resolveSettleableVoucher`).
  """
  @spec settleable_proof(t()) :: proof() | nil
  def settleable_proof(%__MODULE__{} = channel) do
    [channel.proof | channel.retained_proofs]
    |> Enum.filter(&(is_map(&1) and &1.amount > channel.settled and &1.amount <= channel.spent))
    |> Enum.max_by(& &1.amount, fn -> nil end)
  end

  defp maybe_activate(%__MODULE__{status: :open} = channel), do: activate(channel)
  defp maybe_activate(%__MODULE__{} = channel), do: {:ok, channel}

  @doc "Compute the TIP-1034 channel ID from its complete identity descriptor."
  @spec compute_id(id_params() | keyword()) :: {:ok, String.t()} | {:error, term()}
  def compute_id(params) when is_list(params), do: params |> Map.new() |> compute_id()

  def compute_id(%{
        payer: payer,
        payee: payee,
        operator: operator,
        token: token,
        salt: salt,
        authorized_signer: authorized_signer,
        expiring_nonce_hash: expiring_nonce_hash,
        escrow_contract: escrow_contract,
        chain_id: chain_id
      }) do
    with {:ok, payer} <- normalize_address_bytes(payer, :payer),
         {:ok, payee} <- normalize_address_bytes(payee, :payee),
         {:ok, operator} <- normalize_address_bytes(operator, :operator),
         {:ok, token} <- normalize_address_bytes(token, :token),
         {:ok, salt} <- normalize_salt(salt),
         {:ok, authorized_signer} <- normalize_address_bytes(authorized_signer, :authorized_signer),
         {:ok, expiring_nonce_hash} <- normalize_expiring_nonce_hash(expiring_nonce_hash),
         {:ok, escrow_contract} <- normalize_address_bytes(escrow_contract, :escrow_contract),
         :ok <- validate_chain_id(chain_id) do
      encoded =
        Onchain.ABI.encode(@channel_id_types, [
          {payer, payee, operator, token, salt, authorized_signer, expiring_nonce_hash, escrow_contract, chain_id}
        ])

      {:ok, encoded |> Hash.keccak() |> Hex.encode()}
    end
  end

  def compute_id(_params), do: {:error, :invalid_channel_id_parameters}

  @doc "Compute a channel ID, raising `ArgumentError` on invalid input."
  @spec compute_id!(id_params() | keyword()) :: String.t()
  def compute_id!(params) do
    case compute_id(params) do
      {:ok, channel_id} -> channel_id
      {:error, reason} -> raise ArgumentError, "invalid channel ID parameters: #{inspect(reason)}"
    end
  end

  @doc "Compute an XRPL PayChannel ID from funder, destination and create sequence."
  @spec compute_xrpl_id(String.t(), String.t(), non_neg_integer()) :: {:ok, String.t()} | {:error, term()}
  def compute_xrpl_id(account, destination, sequence)
      when is_binary(account) and is_binary(destination) and is_integer(sequence) and sequence >= 0 and
             sequence <= 0xFFFFFFFF do
    with {:ok, account_id} <- Codec.account_id(account),
         {:ok, destination_id} <- Codec.account_id(destination) do
      {:ok, Hex.encode(RPC.sha512_half(<<0x00, 0x78>> <> account_id <> destination_id <> <<sequence::unsigned-32>>))}
    else
      _ -> {:error, :invalid_channel_id_parameters}
    end
  end

  def compute_xrpl_id(_account, _destination, _sequence), do: {:error, :invalid_channel_id_parameters}

  @doc "Return the 64-character uppercase hex form used on the XRPL wire."
  @spec to_xrpl_id(term()) :: {:ok, String.t()} | {:error, {:invalid_channel_id, term()}}
  def to_xrpl_id(channel_id) do
    with {:ok, "0x" <> hex} <- normalize_id(channel_id) do
      {:ok, String.upcase(hex)}
    end
  end

  @doc "Normalize a 32-byte channel ID to lowercase, `0x`-prefixed hex."
  @spec normalize_id(term()) :: {:ok, String.t()} | {:error, {:invalid_channel_id, term()}}
  def normalize_id(channel_id) do
    case decode_fixed_bytes(channel_id, 32) do
      {:ok, bytes} -> {:ok, Hex.encode(bytes)}
      :error -> {:error, {:invalid_channel_id, channel_id}}
    end
  end

  @doc "Return the camelCase JSON value for a session credential action atom."
  @spec action_to_wire(action()) :: String.t()
  def action_to_wire(:open), do: "open"
  def action_to_wire(:top_up), do: "topUp"
  def action_to_wire(:voucher), do: "voucher"
  def action_to_wire(:close), do: "close"

  @doc "Parse a session credential action JSON value into its Elixir atom."
  @spec action_from_wire(term()) :: {:ok, action()} | {:error, :invalid_action}
  def action_from_wire("open"), do: {:ok, :open}
  def action_from_wire("topUp"), do: {:ok, :top_up}
  def action_from_wire("voucher"), do: {:ok, :voucher}
  def action_from_wire("close"), do: {:ok, :close}
  def action_from_wire(_value), do: {:error, :invalid_action}

  defp normalize_route(nil, nil), do: {:ok, nil}

  defp normalize_route(chain_id, escrow) do
    with :ok <- validate_chain_id(chain_id), do: Address.normalize(escrow)
  end

  defp normalize_commitment(nil), do: {:ok, nil}
  defp normalize_commitment(<<_::256>> = commitment), do: {:ok, commitment}

  defp normalize_commitment("0x" <> hex) when byte_size(hex) == 64 do
    case Base.decode16(hex, case: :mixed) do
      {:ok, commitment} -> {:ok, commitment}
      :error -> {:error, :invalid_opening_commitment}
    end
  end

  defp normalize_commitment(_), do: {:error, :invalid_opening_commitment}

  defp normalize_optional_address(nil), do: {:ok, nil}
  defp normalize_optional_address(address), do: normalize_address(address, :authorized_signer)

  defp normalize_address("XRP", :token), do: {:ok, "XRP"}

  defp normalize_address(address, field) do
    case Address.normalize(address) do
      {:ok, normalized} -> {:ok, normalized}
      {:error, _reason} -> xrpl_address(address, field)
    end
  end

  defp xrpl_address(address, field) do
    if Codec.address?(address), do: {:ok, address}, else: {:error, {:invalid_address, field}}
  end

  defp normalize_address_bytes(address, field) do
    case Address.validate(address) do
      {:ok, bytes} -> {:ok, bytes}
      {:error, _reason} -> {:error, {:invalid_address, field}}
    end
  end

  defp normalize_salt(salt) do
    case decode_fixed_bytes(salt, 32) do
      {:ok, bytes} -> {:ok, bytes}
      :error -> {:error, :invalid_salt}
    end
  end

  defp normalize_expiring_nonce_hash(value) do
    case decode_fixed_bytes(value, 32) do
      {:ok, bytes} -> {:ok, bytes}
      :error -> {:error, :invalid_expiring_nonce_hash}
    end
  end

  defp decode_fixed_bytes(value, size) when is_binary(value) do
    case Hex.decode(value) do
      {:ok, bytes} when byte_size(bytes) == size -> {:ok, bytes}
      _error -> :error
    end
  end

  defp decode_fixed_bytes(_value, _size), do: :error

  defp validate_amount(value, _field) when is_integer(value) and value >= 0, do: :ok
  defp validate_amount(_value, field), do: {:error, {:invalid_amount, field}}

  defp validate_balance(deposit, cumulative_amount, spent)
       when cumulative_amount <= deposit and spent <= cumulative_amount, do: :ok

  defp validate_balance(deposit, cumulative_amount, _spent) when cumulative_amount > deposit,
    do: {:error, :cumulative_amount_exceeds_deposit}

  defp validate_balance(_deposit, _cumulative_amount, _spent), do: {:error, :spent_exceeds_cumulative}

  defp validate_settled(settled, spent) when settled <= spent, do: :ok
  defp validate_settled(_settled, _spent), do: {:error, :settled_exceeds_spent}

  defp validate_chain_id(chain_id) when is_integer(chain_id) and chain_id >= 0 and chain_id <= @max_chain_id, do: :ok

  defp validate_chain_id(_chain_id), do: {:error, :invalid_chain_id}

  defp normalize_proof(nil, _amount), do: {:ok, nil}

  defp normalize_proof(%{amount: amount, signature: signature, public_key: key} = proof, amount)
       when is_binary(signature) and signature != "" and ((is_binary(key) and key != "") or is_nil(key)) do
    proof = Map.take(proof, [:amount, :signature, :public_key, :tx_hash])
    {:ok, Map.merge(new_proof(amount, signature, key), proof)}
  end

  defp normalize_proof(_proof, _amount), do: {:error, :invalid_proof}

  defp put_highest_proof(channel, _amount, nil, _retain?), do: channel

  defp put_highest_proof(channel, amount, proof, retain?) do
    case normalize_proof(proof, amount) do
      {:ok, proof} ->
        existing = channel.proof

        cond do
          is_nil(existing) -> %{channel | proof: proof}
          amount > existing.amount -> %{channel | proof: proof, retained_proofs: retain_proofs(channel, amount, retain?)}
          true -> channel
        end

      {:error, :invalid_proof} ->
        channel
    end
  end

  # Only an escrow `settle` can use an earlier voucher, so channels without an
  # escrow contract (XRPL) keep none.
  defp retain_proofs(%__MODULE__{escrow: escrow} = channel, _highest, retain?) when is_nil(escrow) or not retain?,
    do: channel.retained_proofs

  # refs/mppx/src/tempo/session/server/ChannelStore.ts:578-616 `retainVouchers`:
  # beyond the limit the voucher whose neighbours are closest is dropped, so the
  # rest stay spread over the unsettled range. One voucher is superseded at a
  # time, so at most one is over the limit.
  defp retain_proofs(%__MODULE__{} = channel, highest, true) do
    superseded = Map.take(channel.proof, [:amount, :signature, :public_key])

    kept =
      [superseded | channel.retained_proofs]
      |> Enum.filter(&(&1.amount > channel.settled))
      |> Enum.sort_by(& &1.amount)

    if Enum.drop(kept, @max_retained_proofs) == [],
      do: kept,
      else: List.delete_at(kept, most_crowded(Enum.map(kept, & &1.amount), channel.settled, highest))
  end

  defp most_crowded(amounts, settled, highest) do
    {_gap, index} =
      [settled | amounts]
      |> Enum.zip(Enum.drop(amounts, 1) ++ [highest])
      |> Enum.with_index(fn {below, above}, index -> {above - below, index} end)
      |> Enum.min()

    index
  end
end
