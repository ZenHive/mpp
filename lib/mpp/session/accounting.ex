defmodule MPP.Session.Accounting do
  @moduledoc """
  Charge and credit a session channel outside the request that pays for it.

  Servers that meter work themselves use these functions instead of editing
  channel records. Both take the session's store reference and match mppx
  `Session.Server.charge` / `Session.Server.credit`
  (`refs/mppx/src/tempo/session/server/Session.ts:918-957`).

      # One durable job per voucher, retried under its operation ID.
      {:ok, channel} = Accounting.charge(store, channel_id, job_cost, idempotency_key: operation_id)

      # Return what the job did not use, once.
      case Accounting.credit(store, channel_id, unused, idempotency_key: "refund:" <> job_id) do
        {:ok, %{channel: channel}} -> channel
        {:declined, _reason, _details} -> refund_another_way()
        {:unknown, _reason} -> retry_with_the_same_key()
      end

  Outcomes are recorded on the channel itself, so they work with every
  `MPP.Session.Store`. A marker is kept for `:retention_ms` (24 hours by default)
  and removed by the channel's next keyed charge or credit after that; a retry
  after it expired is a new operation. Choose the shortest window that covers
  every retry.
  """

  alias MPP.Errors
  alias MPP.Methods.Shared
  alias MPP.Session.Channel
  alias MPP.Session.ChannelErrors
  alias MPP.Session.Store

  require Logger

  # refs/mppx/src/tempo/session/server/ChannelStore.ts:1234 `defaultIdempotencyRetention`
  @default_retention_ms to_timeout(day: 1)
  # refs/mppx/src/tempo/session/server/ChannelStore.ts:1463 `maxMarkers` default
  @max_markers 1024

  @type credit_details :: %{channel: Channel.t(), replayed: boolean()}

  @doc """
  Deduct `amount` from a channel's accepted, unspent balance and count one unit.

  A zero amount counts a unit too, so it moves a unit-based settlement schedule.

  Options:

    * `:idempotency_key` — charge at most once per key. A retry with the same key
      and amount returns the channel without charging again; the same key with
      another amount returns `{:error, :idempotency_key_conflict}`. A refused
      charge records nothing, so it can succeed later
    * `:retention_ms` — how long a keyed charge stays recorded, default 24 hours

  Raises `ArgumentError` on an invalid amount or option.
  """
  @spec charge(Store.store_ref(), String.t(), non_neg_integer(), keyword()) ::
          {:ok, Channel.t()} | {:error, Errors.t() | :idempotency_key_conflict}
  def charge(store, channel_id, amount, opts \\ []) do
    opts = Keyword.validate!(opts, idempotency_key: nil, retention_ms: @default_retention_ms)
    require_valid!(is_integer(amount) and amount >= 0, ":amount must be a non-negative integer")
    require_valid!(is_nil(opts[:idempotency_key]) or valid_key?(opts[:idempotency_key]), key_message())
    require_valid_retention!(opts)

    now = now_ms()
    marker = %{amount: amount, units: 0, expires_at: now + opts[:retention_ms], outcome: :charged}

    result =
      update(store, channel_id, fn channel ->
        case replay(channel, marker_key("charge", opts[:idempotency_key]), marker, now) do
          {:new, markers} -> spend(channel, amount, markers, marker_key("charge", opts[:idempotency_key]), marker)
          {:replayed, _marker} -> {:error, {:decided, {:ok, channel}}}
          :conflict -> {:error, {:decided, {:error, :idempotency_key_conflict}}}
        end
      end)

    case result do
      {:ok, channel} -> {:ok, channel}
      {:decided, outcome} -> outcome
      {:store_failed, reason} -> store_failure(channel_id, reason)
    end
  end

  @doc """
  Return `amount` to a channel's unspent balance at most once per key.

  The first outcome for a key is final:

    * `{:ok, details}` — `spent` went down by the amount
    * `{:declined, reason, details}` — nothing changed; refund another way.
      `:finalized` and `:closing` name the channel's state, `:exceeds_spent` an
      amount above `spent`, and `:below_settled` one that would take `spent`
      below what settled, or may still settle, on-chain. A `:finalized` channel
      whose `settled` is below `spent` was withdrawn before its spend was captured
    * `{:unknown, reason}` — the store write failed and may have committed; retry
      with the same key to learn the outcome. Treat a raise or exit from the store
      the same way
    * `{:error, reason}` — not recorded: an unknown channel, a key already recorded
      with another amount or unit count (`:idempotency_key_conflict`), or 1024 live
      markers on the channel (`:marker_capacity`)

  Options:

    * `:idempotency_key` — (required) key of the credit
    * `:units` — charge operations to take back from `units`, default `0`
    * `:retention_ms` — how long the outcome stays recorded, default 24 hours

  Raises `ArgumentError` on an invalid amount or option.
  """
  @spec credit(Store.store_ref(), String.t(), pos_integer(), keyword()) ::
          {:ok, credit_details()}
          | {:declined, Channel.credit_decline_reason(), credit_details()}
          | {:unknown, term()}
          | {:error, Errors.t() | :idempotency_key_conflict | :marker_capacity}
  def credit(store, channel_id, amount, opts) do
    opts = Keyword.validate!(opts, [:idempotency_key, units: 0, retention_ms: @default_retention_ms])
    units = opts[:units]
    require_valid!(is_integer(amount) and amount > 0, ":amount must be a positive integer")
    require_valid!(is_integer(units) and units >= 0, ":units must be a non-negative integer")
    require_valid!(valid_key?(opts[:idempotency_key]), key_message())
    require_valid_retention!(opts)

    now = now_ms()
    key = marker_key("credit", opts[:idempotency_key])
    marker = %{amount: amount, units: units, expires_at: now + opts[:retention_ms], outcome: :credited}

    result =
      update(store, channel_id, fn channel ->
        channel |> replay(key, marker, now) |> decide_credit(channel, key, marker, now)
      end)

    case result do
      {:ok, channel} -> credit_outcome(Map.fetch!(channel.idempotency_markers, key), channel, false)
      {:decided, outcome} -> outcome
      {:store_failed, reason} -> {:unknown, reason}
    end
  end

  defp decide_credit({:new, markers}, _channel, _key, _marker, _now) when map_size(markers) >= @max_markers,
    do: {:error, {:decided, {:error, :marker_capacity}}}

  defp decide_credit({:new, markers}, channel, key, marker, now),
    do: {:ok, record_credit(channel, markers, key, marker, now)}

  defp decide_credit({:replayed, recorded}, channel, _key, _marker, _now),
    do: {:error, {:decided, credit_outcome(recorded, channel, true)}}

  defp decide_credit(:conflict, _channel, _key, _marker, _now),
    do: {:error, {:decided, {:error, :idempotency_key_conflict}}}

  defp credit_outcome(%{outcome: :credited}, channel, replayed?), do: {:ok, %{channel: channel, replayed: replayed?}}

  defp credit_outcome(%{outcome: reason}, channel, replayed?),
    do: {:declined, reason, %{channel: channel, replayed: replayed?}}

  defp record_credit(channel, markers, key, marker, now) do
    {channel, outcome} =
      case Channel.apply_credit(channel, marker.amount, marker.units, now) do
        {:ok, credited} -> {credited, :credited}
        {:error, reason} -> {channel, reason}
      end

    %{channel | idempotency_markers: Map.put(markers, key, %{marker | outcome: outcome})}
  end

  defp spend(channel, amount, markers, key, marker) do
    case Channel.apply_spend(channel, amount) do
      {:ok, charged} ->
        markers = if key, do: Map.put(markers, key, marker), else: channel.idempotency_markers
        # `Channel.apply_spend/2` ignores a zero amount; a charge always counts
        # (refs/mppx/src/tempo/session/server/ChannelStore.ts:1410-1422 `planDeduction`).
        {:ok, %{charged | units: channel.units + 1, idempotency_markers: markers}}

      {:error, reason} ->
        {:error, {:decided, {:error, spend_error(reason, channel, amount)}}}
    end
  end

  # The live markers of a channel, or the outcome already recorded under `key`.
  # refs/mppx/src/tempo/session/server/ChannelStore.ts:1327-1332 `liveMarkers`
  defp replay(channel, key, terms, now) do
    markers = Map.filter(channel.idempotency_markers, fn {_key, marker} -> marker.expires_at > now end)

    case markers do
      %{^key => recorded} when recorded.amount == terms.amount and recorded.units == terms.units -> {:replayed, recorded}
      %{^key => _recorded} -> :conflict
      _other -> {:new, markers}
    end
  end

  # `{:decided, outcome}` ends an update without a write.
  defp update(store, channel_id, fun) do
    with {:ok, id} <- Channel.normalize_id(channel_id),
         {:ok, channel} <- Store.update(store, id, &apply_to_channel(&1, fun)) do
      {:ok, channel}
    else
      {:error, {:decided, outcome}} ->
        {:decided, outcome}

      {:error, {:invalid_channel_id, _value}} ->
        {:decided, {:error, Errors.new(:invalid_payload, "invalid session channelId")}}

      {:error, reason} ->
        {:store_failed, reason}
    end
  end

  defp apply_to_channel(:not_found, _fun),
    do: {:error, {:decided, {:error, Errors.new(:channel_not_found, "channel not found")}}}

  defp apply_to_channel(%Channel{} = channel, fun), do: fun.(channel)

  defp store_failure(channel_id, reason) do
    Logger.error("MPP.Session.Accounting: charge store failure (channel_id: #{channel_id}): #{inspect(reason)}")
    {:error, Shared.internal_payment_error()}
  end

  defp spend_error(:insufficient_balance, channel, amount) do
    :insufficient_balance
    |> Errors.new("requested #{amount}, available #{Channel.available_balance(channel)}")
    |> ChannelErrors.put_funding_link(channel)
  end

  defp spend_error({:invalid_transition, :closed, _to}, _channel, _amount),
    do: Errors.new(:channel_closed, "channel is closed")

  defp spend_error(reason, _channel, _amount), do: ChannelErrors.closing(reason)

  defp marker_key(_operation, nil), do: nil
  defp marker_key(operation, key), do: operation <> ":" <> key

  defp valid_key?(key), do: is_binary(key) and key != ""
  defp key_message, do: ":idempotency_key must be a non-empty string"

  defp require_valid_retention!(opts) do
    retention = opts[:retention_ms]
    require_valid!(is_integer(retention) and retention > 0, ":retention_ms must be a positive integer")
  end

  defp require_valid!(true, _message), do: :ok
  defp require_valid!(false, message), do: raise(ArgumentError, "MPP.Session.Accounting: " <> message)

  defp now_ms, do: System.system_time(:millisecond)
end
