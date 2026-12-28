defmodule MPP.Session.SettlementTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias MPP.Errors
  alias MPP.Session.Accounting
  alias MPP.Session.Channel
  alias MPP.Session.ETSStore
  alias MPP.Session.Settlement
  alias MPP.Session.Store

  @channel_id "0x" <> String.duplicate("44", 32)
  @tx_hash "0x" <> String.duplicate("ab", 32)

  setup do
    name = :"#{__MODULE__}.#{System.unique_integer([:positive])}"
    start_supervised!(ETSStore.child_spec(name: name))
    {:ok, store: {ETSStore, [name: name]}}
  end

  describe "settle/3" do
    test "submits the largest voucher within spent, not the highest", %{store: store} do
      put_channel(store, [100, 200, 300], spent: 250, units: 5)
      before = System.system_time(:millisecond)

      assert {:ok, %{tx_hash: @tx_hash, channel: channel}} = Settlement.settle(store, @channel_id, confirm())

      assert_received {:submitted, %Channel{pending_settlement: pending}, request}
      assert %{amount: 200, proof: %{amount: 200, signature: "sig-200"}, valid_before: valid_before} = request
      assert pending == %{proof: request.proof, expires_at: (valid_before + 30) * 1000}
      assert (valid_before * 1000) in (before + 24_000)..(before + 27_000)

      assert channel.settled == 200
      assert channel.spent == 250
      assert channel.pending_settlement == nil
      assert channel.retained_proofs == []
      assert channel.proof.amount == 300
      assert %{spent: 200, units: 5, at: at} = channel.last_settlement
      assert at >= before
      assert {:ok, ^channel} = Store.get(store, @channel_id)
    end

    test "a credit during the settlement cannot go below the submitted voucher", %{store: store} do
      put_channel(store, [100, 200, 300], spent: 250)

      settle = fn channel, request ->
        assert {:declined, :below_settled, _} = Accounting.credit(store, @channel_id, 51, idempotency_key: "too-much")
        assert {:ok, _} = Accounting.credit(store, @channel_id, 50, idempotency_key: "fits")
        confirm().(channel, request)
      end

      assert {:ok, %{channel: %Channel{spent: 200, settled: 200}}} = Settlement.settle(store, @channel_id, settle)
    end

    test "a late confirmation keeps the floor of a higher settlement claimed since", %{store: store} do
      put_channel(store, [100, 200], spent: 100)

      settle = fn channel, request ->
        # This reservation expires, a charge makes the next voucher settleable, and
        # a second settlement submits it before the first one confirms.
        {:ok, _} = Store.update(store, @channel_id, &{:ok, put_in(&1.pending_settlement.expires_at, 1)})
        {:ok, _} = Accounting.charge(store, @channel_id, 100)

        capture_log(fn ->
          assert {:error, :unknown_outcome} = Settlement.settle(store, @channel_id, fn _, _ -> :timeout end)
        end)

        confirm().(channel, request)
      end

      assert {:ok, %{channel: channel}} = Settlement.settle(store, @channel_id, settle)
      assert_received {:submitted, _channel, %{amount: 100}}
      assert %Channel{settled: 100, spent: 200, pending_settlement: %{proof: %{amount: 200}}} = channel
      assert {:declined, :below_settled, _} = Accounting.credit(store, @channel_id, 1, idempotency_key: "refund")
    end

    test "settles only the highest voucher when earlier ones were not retained", %{store: store} do
      put_channel(store, [200], spent: 150)
      assert {:error, %Errors{}} = Settlement.settle(store, @channel_id, confirm())

      put_channel(store, [200], spent: 200)
      assert {:ok, %{channel: %Channel{settled: 200}}} = Settlement.settle(store, @channel_id, confirm())
    end

    test "has nothing to settle when every voucher is above spent or settled", %{store: store} do
      for fields <- [[spent: 99], [spent: 150, settled: 100]] do
        put_channel(store, [100, 200], fields)

        assert {:error, %Errors{detail: "no accepted voucher above the settled amount is within spent"}} =
                 Settlement.settle(store, @channel_id, confirm())
      end

      refute_received {:submitted, _, _}
    end

    test "a definitive failure releases the credit floor", %{store: store} do
      put_channel(store, [100], spent: 100)
      error = Errors.new(:settlement_failed, "reverted")

      assert {:error, ^error} = Settlement.settle(store, @channel_id, fn _channel, _request -> {:error, error} end)
      assert {:ok, %Channel{pending_settlement: nil, settled: 0}} = Store.get(store, @channel_id)
      assert {:ok, _} = Settlement.settle(store, @channel_id, confirm())
    end

    test "an unknown outcome keeps the floor and blocks another settlement", %{store: store} do
      for result <- [:timeout, {:ok, %{tx_hash: "", settled: 100}}, {:ok, %{tx_hash: @tx_hash, settled: 99}}] do
        put_channel(store, [100], spent: 100)

        assert capture_log(fn ->
                 assert {:error, :unknown_outcome} = Settlement.settle(store, @channel_id, fn _, _ -> result end)
               end) =~ "unrecognized result"

        assert {:ok, %Channel{pending_settlement: %{proof: %{amount: 100}}, settled: 0}} = Store.get(store, @channel_id)
        assert {:error, %Errors{detail: detail}} = Settlement.settle(store, @channel_id, confirm())
        assert detail =~ "in flight"
      end
    end

    test "an expired settlement no longer blocks", %{store: store} do
      put_channel(store, [100],
        spent: 100,
        pending_settlement: %{proof: Channel.new_proof(100, "sig-100", nil), expires_at: 1}
      )

      assert {:ok, %{channel: %Channel{settled: 100}}} = Settlement.settle(store, @channel_id, confirm())
    end

    test "reports a confirmed settlement the store lost", %{store: store} do
      put_channel(store, [100], spent: 100)

      settle = fn channel, request ->
        :ok = Store.delete(store, @channel_id)
        confirm().(channel, request)
      end

      assert capture_log(fn ->
               assert {:error, {:not_recorded, @tx_hash, %Errors{}}} = Settlement.settle(store, @channel_id, settle)
             end) =~ @tx_hash
    end

    test "rejects channels that cannot be settled", %{store: store} do
      assert {:error, %Errors{detail: "channel not found"}} = Settlement.settle(store, @channel_id, confirm())
      assert {:error, %Errors{detail: "invalid session channelId"}} = Settlement.settle(store, "0x01", confirm())

      for {fields, detail} <- [
            {[status: :closed], "channel is closed"},
            {[closing: true], "channel is closing"},
            {[escrow: nil], "channel has no escrow contract to settle"}
          ] do
        put_channel(store, [100], [spent: 100] ++ fields)
        assert {:error, %Errors{detail: ^detail}} = Settlement.settle(store, @channel_id, confirm())
      end
    end
  end

  describe "settle_due/4" do
    test "settles only once a threshold since the last settlement is reached", %{store: store} do
      put_channel(store, [100, 200], spent: 100, units: 3)

      assert :not_due = Settlement.settle_due(store, @channel_id, %{amount: 101, units: 4}, confirm())

      assert {:ok, %{channel: %Channel{settled: 100}}} =
               Settlement.settle_due(store, @channel_id, %{amount: 100}, confirm())

      assert {:ok, _} = Accounting.charge(store, @channel_id, 100)
      assert :not_due = Settlement.settle_due(store, @channel_id, %{amount: 101, units: 2}, confirm())
      assert {:ok, %{channel: channel}} = Settlement.settle_due(store, @channel_id, %{units: 1}, confirm())
      assert channel.settled == 200
    end

    test "does not start a second settlement", %{store: store} do
      future = System.system_time(:millisecond) + 60_000

      put_channel(store, [100],
        spent: 100,
        pending_settlement: %{proof: Channel.new_proof(100, "sig-100", nil), expires_at: future}
      )

      assert :not_due = Settlement.settle_due(store, @channel_id, %{amount: 1}, confirm())
    end

    test "passes failures through", %{store: store} do
      assert {:error, %Errors{detail: "channel not found"}} =
               Settlement.settle_due(store, @channel_id, %{amount: 1}, confirm())
    end
  end

  describe "settle_due/4 triggers" do
    test "the interval runs from the last settlement, or else the opening", %{store: store} do
      now = System.system_time(:millisecond)
      opened = now - 60_000

      for {fields, due?} <- [
            {[created_at: opened], true},
            {[created_at: now], false},
            {[created_at: nil], false},
            {[created_at: opened, last_settlement: %{at: now, spent: 0, units: 0}], false},
            {[created_at: now, last_settlement: %{at: opened, spent: 0, units: 0}], true}
          ] do
        put_channel(store, [100], [spent: 100] ++ fields)
        result = Settlement.settle_due(store, @channel_id, %{interval_ms: 30_000}, confirm())
        assert match?({:ok, _}, result) == due?, "#{inspect(fields)}: #{inspect(result)}"
        assert due? or result == :not_due
      end
    end

    test "a close request is due at once, but only with a settleable voucher", %{store: store} do
      put_channel(store, [100], spent: 99, close_requested: true)
      assert :not_due = Settlement.settle_due(store, @channel_id, %{}, confirm())
      put_channel(store, [100], spent: 100)
      assert :not_due = Settlement.settle_due(store, @channel_id, %{}, confirm())
      put_channel(store, [100], spent: 100, close_requested: true)
      assert {:ok, _} = Settlement.settle_due(store, @channel_id, %{}, confirm())
    end

    test "zero-amount charges move a unit threshold", %{store: store} do
      put_channel(store, [100], spent: 100)
      assert {:ok, _} = Accounting.charge(store, @channel_id, 0)
      assert :not_due = Settlement.settle_due(store, @channel_id, %{units: 2}, confirm())
      assert {:ok, _} = Accounting.charge(store, @channel_id, 0)
      assert {:ok, _} = Settlement.settle_due(store, @channel_id, %{units: 2}, confirm())
    end
  end

  defp confirm do
    test = self()

    fn channel, request ->
      send(test, {:submitted, channel, request})
      {:ok, %{tx_hash: @tx_hash, settled: request.amount}}
    end
  end

  defp put_channel(store, vouchers, fields) do
    channel =
      Channel.new!(
        channel_id: @channel_id,
        chain_id: 42_431,
        escrow: "0x4d50500000000000000000000000000000000000",
        payer: "0x1111111111111111111111111111111111111111",
        recipient: "0x2222222222222222222222222222222222222222",
        token: "0x3333333333333333333333333333333333333333",
        deposit: 1_000
      )

    channel =
      Enum.reduce(vouchers, channel, fn amount, channel ->
        {:ok, channel} =
          Channel.apply_voucher(channel, amount, Channel.new_proof(amount, "sig-#{amount}", nil), retain_superseded: true)

        channel
      end)

    :ok = Store.put(store, struct!(channel, fields))
  end
end
