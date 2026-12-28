defmodule MPP.Session.CloseSupervisor do
  @moduledoc """
  Answers on-chain close requests on channels no request is touching.

  After a payer requests a close on-chain, the escrow lets it withdraw the whole
  deposit once its close grace period (900 seconds on Tempo) ends. Call
  `supervise_closes/2` from a scheduled job well within that period, for example
  every minute. The library starts no process of its own for this. The behavior
  follows mppx `superviseCloses`
  (`refs/mppx/src/tempo/session/server/CloseSupervisor.ts:148-404`).

  A channel store cannot list its channels, so the application keeps their IDs:
  add a channel before its first charge, and drop it once its outcome is
  `:closed`, `:unrecovered`, `:finalized` or `:missing`.

      result =
        CloseSupervisor.supervise_closes(channel_ids,
          store: store,
          verify_channel_state: &MyApp.Escrow.channel_state/2,
          settled_to_payee: &MyApp.Escrow.settled_to_payee/1,
          close: &MyApp.Escrow.close/2,
          settle: &MyApp.Escrow.settle/2,
          schedule: %{amount: 1_000_000, interval_ms: to_timeout(hour: 1)}
        )

  ## Outcomes

    * `:open` — open with no close request
    * `:settled` — open, and settled because it crossed `:schedule`
    * `:closing` — a close is pending: another close may still land, or nothing
      above the settled amount is left to capture, or a request seen moments ago
      is gone from the escrow and may be missing only from this read
    * `:cancelled` — a recorded close request is gone on-chain, so the channel
      accepts charges again
    * `:closed` — closed on-chain with its spend paid
    * `:unrecovered` — closed on-chain paying the payee less than its spend
    * `:finalized` — already closed in the store
    * `:missing` — no escrow-backed channel in the store
    * `:failed` — could not be read or answered; a later run retries it
  """

  alias MPP.Errors
  alias MPP.Session.Actions
  alias MPP.Session.Channel
  alias MPP.Session.Settlement
  alias MPP.Session.Store

  require Logger

  @options [:store, :verify_channel_state, :settled_to_payee, :close, :settle, :schedule]

  @type outcome ::
          :open | :settled | :closing | :cancelled | :closed | :unrecovered | :finalized | :missing | :failed
  @type entry :: %{channel_id: String.t(), outcome: outcome(), tx_hash: String.t() | nil, error: term()}

  @doc """
  Supervise every listed channel once, in order.

  Returns one entry per channel, and `complete: true` when none failed. A failure,
  including a raise or exit in a callback, is reported on its channel and does not
  stop the others.

  Options:

    * `:store` — (required) the session store reference
    * `:verify_channel_state` — (required) the live escrow read described in
      `MPP.Session.Actions`, called with the channel and these options. It MUST
      read at the chain head, because an older state would hide a close request,
      and its result must also carry `block_timestamp`, the Unix seconds of the
      block it read. Pending closes expire by that time, not by the local clock
    * `:settled_to_payee` — (required) `fun.(channel)`, called when the deposit left
      the escrow (`finalized`, or a zero deposit). Returns `{:ok, amount}` with the
      total the escrow paid the payee, from its `ChannelClosed` event, or
      `{:error, reason}` when it finds no such event
    * `:close` — (required) `close.(channel, %{proof: proof, amount: capture, valid_before: unix_seconds})`
      submits a payee close with the voucher `proof`, capturing `amount`, which is
      `max(spent, settled)` and can be below the voucher's amount. It follows the
      contract of `t:MPP.Session.Settlement.submit_fun/0`, with `settled` the total
      paid to the payee
    * `:schedule` and `:settle` — (optional, only together) settle open channels
      that crossed the schedule; see `MPP.Session.Settlement`

  While a close is in flight the channel is reserved until its transaction has
  expired. If the callback's outcome was unknown, a run after that either finds
  the channel closed or answers the request again.
  """
  @spec supervise_closes(Enumerable.t(String.t()), keyword()) :: %{complete: boolean(), channels: [entry()]}
  def supervise_closes(channel_ids, opts) do
    opts = validate_options!(opts)

    channels =
      Enum.map(channel_ids, fn channel_id ->
        details = Map.new(supervise_isolated(channel_id, opts))
        Map.merge(%{channel_id: channel_id, tx_hash: nil, error: nil}, details)
      end)

    %{complete: Enum.all?(channels, &(&1.outcome != :failed)), channels: channels}
  end

  defp validate_options!(opts) do
    opts = Keyword.validate!(opts, @options)

    valid? =
      not is_nil(opts[:store]) and is_function(opts[:verify_channel_state], 2) and
        is_function(opts[:settled_to_payee], 1) and is_function(opts[:close], 2)

    if !valid? do
      raise ArgumentError,
            "supervise_closes/2 requires :store, :verify_channel_state (arity 2), :settled_to_payee (arity 1) and :close (arity 2)"
    end

    if {opts[:schedule], opts[:settle]} != {nil, nil} and
         not (is_map(opts[:schedule]) and is_function(opts[:settle], 2)) do
      raise ArgumentError, "supervise_closes/2 takes :schedule (a map) and :settle (arity 2) together"
    end

    opts
  end

  # One channel's callback must not keep the remaining channels unanswered.
  defp supervise_isolated(channel_id, opts) do
    supervise(channel_id, opts)
  catch
    kind, reason ->
      Logger.error(
        "MPP.Session.CloseSupervisor: channel #{inspect(channel_id)} failed: " <>
          Exception.format(kind, reason, __STACKTRACE__)
      )

      failed({kind, reason})
  end

  defp supervise(channel_id, opts) do
    case Store.get(opts[:store], channel_id) do
      :not_found -> [outcome: :missing]
      {:ok, %Channel{escrow: nil}} -> [outcome: :missing]
      {:ok, %Channel{status: :closed}} -> [outcome: :finalized]
      {:ok, %Channel{} = channel} -> supervise_live(channel, opts)
      {:error, reason} -> failed(reason)
    end
  end

  defp supervise_live(channel, opts) do
    case read_at_block(channel, opts) do
      {:ok, state} when state.finalized or state.deposit == 0 ->
        finalize_withdrawn(channel, opts)

      {:ok, %{close_requested: true} = state} ->
        answer_close_request(channel, state, opts)

      {:ok, state} when channel.closing or channel.close_requested ->
        reopen(channel, block_ms(state), opts)

      {:ok, state} ->
        settle_open(channel, state, opts)

      {:error, error} ->
        failed(error)
    end
  end

  defp read_at_block(channel, opts) do
    case Actions.read_channel_state(channel, opts) do
      {:ok, %{block_timestamp: timestamp}} = read when is_integer(timestamp) ->
        read

      {:ok, _state} ->
        {:error, Errors.new(:verification_failed, "verify_channel_state must return the block_timestamp it read at")}

      {:error, _error} = error ->
        error
    end
  end

  defp finalize_withdrawn(channel, opts) do
    case opts[:settled_to_payee].(channel) do
      {:ok, paid} when is_integer(paid) and paid >= 0 -> finalize(channel, paid, nil, opts)
      {:error, reason} -> failed(reason)
      other -> failed({:invalid_settled_to_payee, other})
    end
  end

  defp finalize(channel, paid, tx_hash, opts) do
    case update(channel, opts, &{:ok, Channel.finalize_onchain(&1, paid, tx_hash)}) do
      {:ok, closed} ->
        [outcome: if(paid < closed.spent, do: :unrecovered, else: :closed), tx_hash: tx_hash]

      {:error, reason} ->
        failed(reason, tx_hash)
    end
  end

  # The request is recorded before anything else, which stops charges and credits
  # and so fixes the amount to capture.
  defp answer_close_request(channel, state, opts) do
    {valid_before, expires_at} = Settlement.transaction_window(System.system_time(:millisecond))

    with {:ok, _requested} <- update(channel, opts, &record_request(&1, state)),
         {:ok, reserved} <- update(channel, opts, &reserve_close(&1, state, expires_at)) do
      close(reserved, valid_before, opts)
    else
      {:error, :finalized} -> [outcome: :finalized]
      {:error, reason} when reason in [:close_pending, :nothing_to_capture] -> [outcome: :closing]
      {:error, reason} -> failed(reason)
    end
  end

  defp record_request(%Channel{status: :closed}, _state), do: {:error, :finalized}

  defp record_request(channel, state) do
    channel = channel |> Channel.fold_onchain_settled(state.settled) |> Channel.mark_close_requested()
    {:ok, %{channel | close_requested_at: max(block_ms(state), channel.close_requested_at || 0)}}
  end

  # refs/mppx/src/tempo/session/server/ChannelStore.ts:678-698 `resolveCloseCaptureAmount`
  defp reserve_close(channel, state, expires_at) do
    capture = capture_amount(channel)

    cond do
      channel.status == :closed ->
        {:error, :finalized}

      channel.closing and not close_expired?(channel, block_ms(state)) ->
        {:error, :close_pending}

      capture <= state.settled ->
        {:error, :nothing_to_capture}

      is_nil(channel.proof) or channel.proof.amount < capture ->
        {:error, Errors.new(:verification_failed, "no accepted voucher covers the channel's spend")}

      capture > state.deposit ->
        {:error, Errors.new(:amount_exceeds_deposit, "close capture amount exceeds on-chain deposit")}

      true ->
        {:ok, %{channel | closing: true, close_expires_at: expires_at}}
    end
  end

  defp capture_amount(channel), do: max(channel.spent, channel.settled)

  # A client-initiated close has no expiry, so only the chain can end it.
  defp close_expired?(%Channel{close_expires_at: nil}, _block_ms), do: false
  defp close_expired?(%Channel{close_expires_at: expires_at}, block_ms), do: block_ms > expires_at

  defp close(channel, valid_before, opts) do
    capture = capture_amount(channel)
    request = %{proof: channel.proof, amount: capture, valid_before: valid_before}

    case Settlement.submit(opts[:close], channel, request, &(&1 <= capture)) do
      {:ok, %{settled: paid, tx_hash: tx_hash}} ->
        finalize(channel, paid, tx_hash, opts)

      {:reverted, error} ->
        _released = update(channel, opts, &release_close(&1, channel.close_expires_at))
        failed(error)

      :unknown_outcome ->
        failed(:unknown_outcome)
    end
  end

  defp release_close(%Channel{closing: true, close_expires_at: expires_at} = channel, expires_at),
    do: {:ok, Channel.clear_closing(channel)}

  defp release_close(channel, _expires_at), do: {:ok, channel}

  # An open escrow without a request clears a recorded request or close only once
  # the block read is past the time either could still take effect
  # (refs/mppx/src/tempo/session/server/ChannelStore.ts:718-742 `reconcileExpiredPendingClose`,
  # called with the block's timestamp in CloseSupervisor.ts:371-375).
  defp reopen(channel, block_ms, opts) do
    case update(channel, opts, &reconcile_request(&1, block_ms)) do
      {:ok, %Channel{close_requested: true}} -> [outcome: :closing]
      {:ok, _reopened} -> [outcome: :cancelled]
      {:error, :finalized} -> [outcome: :finalized]
      {:error, :close_pending} -> [outcome: :closing]
      {:error, reason} -> failed(reason)
    end
  end

  defp reconcile_request(%Channel{status: :closed}, _block_ms), do: {:error, :finalized}

  # Recorded outside supervision, without a block time: its window starts here.
  defp reconcile_request(%Channel{close_requested: true, close_requested_at: nil} = channel, block_ms),
    do: {:ok, %{channel | close_requested_at: block_ms}}

  defp reconcile_request(channel, block_ms) do
    if (channel.closing and not close_expired?(channel, block_ms)) or request_live?(channel, block_ms),
      do: {:error, :close_pending},
      else: {:ok, %{Channel.clear_closing(channel) | close_requested: false, close_requested_at: nil}}
  end

  defp request_live?(%Channel{close_requested_at: nil}, _block_ms), do: false

  defp request_live?(%Channel{close_requested_at: requested_at}, block_ms) do
    {_valid_before, live_until} = Settlement.transaction_window(requested_at)
    block_ms <= live_until
  end

  defp settle_open(channel, state, opts) do
    if opts[:schedule] do
      with {:ok, _folded} <- update(channel, opts, &{:ok, Channel.fold_onchain_settled(&1, state.settled)}),
           {:ok, %{tx_hash: tx_hash}} <-
             Settlement.settle_due(opts[:store], channel.channel_id, opts[:schedule], opts[:settle]) do
        [outcome: :settled, tx_hash: tx_hash]
      else
        :not_due -> [outcome: :open]
        {:error, {:not_recorded, tx_hash, _reason} = error} -> failed(error, tx_hash)
        {:error, reason} -> failed(reason)
      end
    else
      [outcome: :open]
    end
  end

  defp update(channel, opts, fun), do: Settlement.update(opts[:store], channel.channel_id, fun)

  defp failed(reason, tx_hash \\ nil), do: [outcome: :failed, error: reason, tx_hash: tx_hash]

  defp block_ms(state), do: state.block_timestamp * 1000
end
