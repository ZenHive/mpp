defmodule MPP.Session.Settlement do
  @moduledoc """
  Settle an open channel on-chain within what it has spent.

  The escrow's `settle` captures a voucher's whole cumulative amount. Clients sign
  every voucher above their last one, so the highest voucher is often above
  `spent`, and stays above it after a credit. Settlement therefore sends the
  largest accepted voucher at or below `spent`
  (`MPP.Session.Channel.settleable_proof/1`). By default a channel keeps only its
  highest voucher, which is settleable once `spent` reaches it. Set
  `"retain_vouchers" => true` in the session method config to also keep up to 16
  earlier voucher signatures, which become settleable as charges accumulate. The
  rules follow mppx `settle` (`refs/mppx/src/tempo/session/server/Settlement.ts:626-793`).

  The library does not submit transactions. The caller passes a callback:

      settle.(channel, %{proof: proof, amount: amount, valid_before: unix_seconds})

  It MUST submit the escrow `settle` for `proof` with a transaction that expires at
  `valid_before`, wait for it to succeed at the finality the server requires, and
  return one of:

    * `{:ok, %{tx_hash: String.t(), settled: non_neg_integer()}}` — `settled` is the
      escrow's cumulative settled total from the receipt's event
    * `{:error, %MPP.Errors{}}` — the transaction definitively did not land

  Before the callback runs, the channel records the amount as pending, so a
  concurrent credit cannot lower `spent` below what lands. A definitive error
  releases that floor. Any other result, or a raise, leaves the outcome unknown:
  the floor stays, and no other settlement of the channel starts, until the
  transaction has expired.
  """

  alias MPP.Errors
  alias MPP.Session.Channel
  alias MPP.Session.ChannelErrors
  alias MPP.Session.Store

  require Logger

  # refs/mppx/src/tempo/session/server/ChannelStore.ts:701-704
  # `pendingCloseValiditySeconds` and `pendingCloseClockSkewSeconds`
  @validity_seconds 25
  @clock_skew_seconds 30

  @type request :: %{proof: Channel.proof(), amount: pos_integer(), valid_before: pos_integer()}
  @type submit_fun :: (Channel.t(), request() ->
                         {:ok, %{tx_hash: String.t(), settled: non_neg_integer()}} | {:error, Errors.t()})

  @typedoc """
  Thresholds since the last settlement, in raw token units, charge operations and
  milliseconds. Reaching any one of them makes a settlement due
  (`refs/mppx/src/tempo/session/server/Settlement.ts:140-147` `ResolvedSettlementSchedule`).
  """
  @type schedule :: %{
          optional(:amount) => pos_integer(),
          optional(:units) => pos_integer(),
          optional(:interval_ms) => pos_integer()
        }

  @typedoc """
  `{:not_recorded, tx_hash, reason}` means the settlement confirmed but the store
  write failed. `:unknown_outcome` means the callback returned an unrecognized
  result. Any other term is the store's own failure; nothing was submitted.
  """
  @type failure :: Errors.t() | :unknown_outcome | {:not_recorded, String.t(), term()} | term()
  @type settled :: %{channel: Channel.t(), tx_hash: String.t()}

  @doc "Settle the largest accepted voucher within the channel's spend."
  @spec settle(Store.store_ref(), String.t(), submit_fun()) :: {:ok, settled()} | {:error, failure()}
  def settle(store, channel_id, settle) when is_function(settle, 2) do
    case claim_and_submit(store, channel_id, settle, nil) do
      {:error, :in_flight} -> {:error, Errors.new(:verification_failed, "a settlement of this channel is in flight")}
      result -> result
    end
  end

  @doc """
  Settle as `settle/3` does, but only when the channel crossed `schedule`.

  Returns `:not_due` when it did not, when it has no settleable voucher, or when a
  settlement is already in flight. A channel with a settleable voucher and a
  pending on-chain close request is due at once.
  Servers call it after a charge; `MPP.Session.CloseSupervisor` calls it for open
  channels.
  """
  @spec settle_due(Store.store_ref(), String.t(), schedule(), submit_fun()) ::
          {:ok, settled()} | :not_due | {:error, failure()}
  def settle_due(store, channel_id, schedule, settle) when is_map(schedule) and is_function(settle, 2) do
    case claim_and_submit(store, channel_id, settle, schedule) do
      {:error, reason} when reason in [:not_due, :in_flight] -> :not_due
      result -> result
    end
  end

  # refs/mppx/src/tempo/session/server/Settlement.ts:248-266 `isSettlementDue`
  defp due?(_channel, nil, _now), do: true

  defp due?(channel, schedule, now) do
    last = channel.last_settlement || %{at: channel.created_at, spent: channel.settled, units: 0}

    channel.close_requested or
      reached?(channel.units - last.units, schedule[:units]) or
      reached?(channel.spent - last.spent, schedule[:amount]) or
      (is_integer(last.at) and reached?(now - last.at, schedule[:interval_ms]))
  end

  defp reached?(_progress, nil), do: false
  defp reached?(progress, threshold), do: progress >= threshold

  # Choosing the voucher and raising the credit floor in one update keeps a
  # concurrent credit from lowering `spent` below what this settlement captures.
  defp claim_and_submit(store, channel_id, settle, schedule) do
    now = System.system_time(:millisecond)
    {valid_before, expires_at} = transaction_window(now)

    with {:ok, id} <- normalize_id(channel_id),
         {:ok, channel} <- update(store, id, &claim(&1, schedule, now, expires_at)) do
      proof = channel.pending_settlement.proof
      request = %{proof: proof, amount: proof.amount, valid_before: valid_before}

      case submit(settle, channel, request, &(&1 >= proof.amount)) do
        {:ok, result} -> record(store, channel, proof.amount, result)
        {:reverted, error} -> release(store, channel, error)
        :unknown_outcome -> {:error, :unknown_outcome}
      end
    end
  end

  defp claim(%Channel{status: :closed}, _schedule, _now, _expires_at),
    do: {:error, Errors.new(:channel_closed, "channel is closed")}

  defp claim(%Channel{closing: true}, _schedule, _now, _expires_at), do: {:error, ChannelErrors.closing(:channel_closing)}

  defp claim(%Channel{escrow: nil}, _schedule, _now, _expires_at),
    do: {:error, Errors.new(:verification_failed, "channel has no escrow contract to settle")}

  defp claim(%Channel{pending_settlement: %{expires_at: live_until}}, _schedule, now, _expires_at) when live_until > now,
    do: {:error, :in_flight}

  defp claim(%Channel{} = channel, schedule, now, expires_at) do
    case {Channel.settleable_proof(channel), due?(channel, schedule, now)} do
      {%{} = proof, true} ->
        {:ok, %{channel | pending_settlement: %{proof: proof, expires_at: expires_at}}}

      {nil, _due?} when is_nil(schedule) ->
        {:error, Errors.new(:verification_failed, "no accepted voucher above the settled amount is within spent")}

      _not_due ->
        {:error, :not_due}
    end
  end

  # Charges accepted after the claim are not covered, so the unit count is the claimed one.
  defp record(store, claimed, amount, %{tx_hash: tx_hash, settled: settled}) do
    result =
      update(store, claimed.channel_id, fn channel ->
        channel = Channel.fold_onchain_settled(channel, settled)
        last = channel.last_settlement || %{spent: 0, units: 0}

        {:ok,
         %{
           channel
           | pending_settlement: uncovered_settlement(channel),
             retained_proofs: Enum.filter(channel.retained_proofs, &(&1.amount > channel.settled)),
             last_settlement: %{
               at: System.system_time(:millisecond),
               spent: max(last.spent, amount),
               units: max(last.units, claimed.units)
             }
         }}
      end)

    case result do
      {:ok, channel} ->
        {:ok, %{channel: channel, tx_hash: tx_hash}}

      {:error, reason} ->
        Logger.error(
          "MPP.Session.Settlement: settlement confirmed but not recorded " <>
            "(channel_id: #{claimed.channel_id}, tx_hash: #{tx_hash}): #{inspect(reason)}"
        )

        {:error, {:not_recorded, tx_hash, reason}}
    end
  end

  # A settlement that confirms after its reservation expired must not drop the
  # floor of a higher one claimed since
  # (refs/mppx/src/tempo/session/server/Settlement.ts:756-763).
  defp uncovered_settlement(%Channel{pending_settlement: %{proof: proof} = pending, settled: settled})
       when proof.amount > settled, do: pending

  defp uncovered_settlement(_channel), do: nil

  # A failed release is harmless: the floor expires with the transaction.
  defp release(store, claimed, error) do
    _released =
      update(store, claimed.channel_id, fn channel ->
        if channel.pending_settlement == claimed.pending_settlement,
          do: {:ok, %{channel | pending_settlement: nil}},
          else: {:ok, channel}
      end)

    {:error, error}
  end

  @doc false
  # When a transaction submitted at `now_ms` expires (Unix seconds), and when it
  # can no longer land given clock differences (Unix milliseconds).
  @spec transaction_window(integer()) :: {pos_integer(), pos_integer()}
  def transaction_window(now_ms) do
    valid_before = div(now_ms, 1000) + @validity_seconds
    {valid_before, (valid_before + @clock_skew_seconds) * 1000}
  end

  @doc false
  # Runs an operator callback and classifies its result, for settles and closes.
  @spec submit(submit_fun(), Channel.t(), request(), (non_neg_integer() -> boolean())) ::
          {:ok, %{tx_hash: String.t(), settled: non_neg_integer()}} | {:reverted, Errors.t()} | :unknown_outcome
  def submit(fun, channel, request, expected_amount?) do
    case fun.(channel, request) do
      {:error, %Errors{} = error} -> {:reverted, error}
      result -> confirmed(result, channel, expected_amount?)
    end
  end

  defp confirmed({:ok, %{tx_hash: tx_hash, settled: settled}} = result, channel, expected_amount?)
       when is_binary(tx_hash) and tx_hash != "" and is_integer(settled) and settled >= 0 do
    if expected_amount?.(settled),
      do: {:ok, %{tx_hash: tx_hash, settled: settled}},
      else: unknown_outcome(result, channel)
  end

  defp confirmed(result, channel, _expected_amount?), do: unknown_outcome(result, channel)

  defp unknown_outcome(result, channel) do
    Logger.error(
      "MPP.Session.Settlement: callback returned an unrecognized result " <>
        "(channel_id: #{channel.channel_id}): #{inspect(result)}"
    )

    :unknown_outcome
  end

  @doc false
  @spec update(Store.store_ref(), String.t(), (Channel.t() -> {:ok, Channel.t()} | {:error, term()})) ::
          {:ok, Channel.t()} | {:error, term()}
  def update(store, channel_id, fun) do
    Store.update(store, channel_id, fn
      %Channel{} = channel -> fun.(channel)
      :not_found -> {:error, Errors.new(:channel_not_found, "channel not found")}
    end)
  end

  defp normalize_id(channel_id) do
    with {:error, _reason} <- Channel.normalize_id(channel_id),
         do: {:error, Errors.new(:invalid_payload, "invalid session channelId")}
  end
end
