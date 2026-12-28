defmodule MPP.Session.CloseSupervisorTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias MPP.Errors
  alias MPP.Session.Accounting
  alias MPP.Session.Channel
  alias MPP.Session.CloseSupervisor
  alias MPP.Session.ETSStore
  alias MPP.Session.Store

  @id "0x" <> String.duplicate("44", 32)
  @other_id "0x" <> String.duplicate("55", 32)
  @tx_hash "0x" <> String.duplicate("ab", 32)
  # Chain time, far behind the local clock.
  @block 1_000_000

  setup do
    name = :"#{__MODULE__}.#{System.unique_integer([:positive])}"
    start_supervised!(ETSStore.child_spec(name: name))
    {:ok, store: {ETSStore, [name: name]}}
  end

  describe "open channels" do
    test "are only read without a schedule", %{store: store} do
      put_channel(store, spent: 100)
      {:ok, before} = Store.get(store, @id)

      assert %{complete: true, channels: [%{channel_id: @id, outcome: :open, tx_hash: nil, error: nil}]} =
               supervise(store, state(%{settled: 50}))

      assert {:ok, ^before} = Store.get(store, @id)
      refute_received {:close, _, _}
    end

    test "settle within spend once the schedule is crossed", %{store: store} do
      put_channel(store, spent: 150)
      scheduled = [schedule: %{amount: 100}, settle: confirm(:settle)]

      assert %{channels: [%{outcome: :settled, tx_hash: @tx_hash}]} = supervise(store, state(), scheduled)
      assert_received {:settle, _channel, %{amount: 100}}
      assert {:ok, %Channel{settled: 100, spent: 150, status: :active}} = Store.get(store, @id)
      assert %{channels: [%{outcome: :open}]} = supervise(store, state(%{settled: 100}), scheduled)
    end

    test "do not settle again what the escrow already settled", %{store: store} do
      put_channel(store, spent: 150)

      assert %{channels: [%{outcome: :open}]} =
               supervise(store, state(%{settled: 100}), schedule: %{amount: 1}, settle: confirm(:settle))

      refute_received {:settle, _, _}
      assert {:ok, %Channel{settled: 100}} = Store.get(store, @id)
    end

    test "report a failed settlement", %{store: store} do
      put_channel(store, spent: 150)
      error = Errors.new(:settlement_failed, "reverted")

      assert %{complete: false, channels: [%{outcome: :failed, error: ^error}]} =
               supervise(store, state(), schedule: %{amount: 1}, settle: fn _, _ -> {:error, error} end)

      lost = fn channel, request ->
        :ok = Store.delete(store, @id)
        confirm(:settle).(channel, request)
      end

      capture_log(fn ->
        assert %{channels: [%{outcome: :failed, tx_hash: @tx_hash, error: {:not_recorded, _, _}}]} =
                 supervise(store, state(), schedule: %{amount: 1}, settle: lost)
      end)
    end
  end

  describe "close requests" do
    test "are answered with a close capturing exactly the spend", %{store: store} do
      put_channel(store, spent: 150)

      close = fn channel, request ->
        assert %Channel{closing: true, close_requested: true} = channel
        assert {:error, %Errors{detail: "channel is closing"}} = Accounting.charge(store, @id, 1)
        assert {:declined, :closing, _} = Accounting.credit(store, @id, 1, idempotency_key: "refund")
        confirm(:close).(channel, request)
      end

      assert %{complete: true, channels: [%{outcome: :closed, tx_hash: @tx_hash}]} =
               supervise(store, state(%{close_requested: true}), close: close)

      assert_received {:close, _channel, %{amount: 150, proof: %{amount: 200, signature: "sig-200"}}}
      assert {:ok, channel} = Store.get(store, @id)
      assert %Channel{status: :closed, closing: false, settled: 150, spent: 150, close_expires_at: nil} = channel
      assert %Channel{deposit: 0, close_requested: false, close_requested_at: nil} = channel
      assert channel.proof.tx_hash == @tx_hash
      assert %{channels: [%{outcome: :finalized}]} = supervise(store, state())
    end

    test "are reported unrecovered when the close paid less than the spend", %{store: store} do
      put_channel(store, spent: 150)
      short = fn _channel, _request -> {:ok, %{tx_hash: @tx_hash, settled: 120}} end

      assert %{channels: [%{outcome: :unrecovered}]} = supervise(store, state(%{close_requested: true}), close: short)
    end

    test "with nothing to capture are left to the payer's withdrawal", %{store: store} do
      put_channel(store, spent: 100)

      assert %{channels: [%{outcome: :closing}]} = supervise(store, state(%{settled: 100, close_requested: true}))
      refute_received {:close, _, _}
      assert {:ok, %Channel{close_requested: true, closing: false, settled: 100}} = Store.get(store, @id)
    end

    test "a definitive failure releases the reservation but keeps the request", %{store: store} do
      put_channel(store, spent: 150)
      error = Errors.new(:settlement_failed, "reverted")

      assert %{complete: false, channels: [%{outcome: :failed, error: ^error}]} =
               supervise(store, state(%{close_requested: true}), close: fn _, _ -> {:error, error} end)

      assert {:ok, %Channel{closing: false, close_expires_at: nil, close_requested: true}} = Store.get(store, @id)
      assert %{channels: [%{outcome: :closed}]} = supervise(store, state(%{close_requested: true}))
    end

    test "an unknown outcome stays reserved until the transaction expired", %{store: store} do
      put_channel(store, spent: 150)
      too_much = fn _channel, _request -> {:ok, %{tx_hash: @tx_hash, settled: 151}} end

      capture_log(fn ->
        assert %{channels: [%{outcome: :failed, error: :unknown_outcome}]} =
                 supervise(store, state(%{close_requested: true}), close: too_much)
      end)

      assert %{channels: [%{outcome: :closing}]} = supervise(store, state(%{close_requested: true}))
      assert %{channels: [%{outcome: :closing}]} = supervise(store, state())
      refute_received {:close, _, _}

      expire_close(store)
      assert %{channels: [%{outcome: :closed}]} = supervise(store, state(%{close_requested: true}))
    end

    test "need a voucher that covers the spend and a deposit that covers the capture", %{store: store} do
      put_channel(store, spent: 150, proof: nil)

      assert %{channels: [%{outcome: :failed, error: %Errors{detail: detail}}]} =
               supervise(store, state(%{close_requested: true}))

      assert detail =~ "no accepted voucher covers"

      put_channel(store, spent: 150)

      assert %{channels: [%{outcome: :failed, error: %Errors{detail: "close capture amount exceeds on-chain deposit"}}]} =
               supervise(store, state(%{deposit: 149, close_requested: true}))

      assert {:ok, %Channel{closing: false, close_requested: true}} = Store.get(store, @id)
    end
  end

  describe "cancelled close requests" do
    test "reopen the channel only once the block time is past the close window", %{store: store} do
      put_channel(store, spent: 150, close_requested: true)

      # The request was recorded without a block time, so the first read starts its window.
      for timestamp <- [@block, @block + 55] do
        assert %{channels: [%{outcome: :closing}]} = supervise(store, state(%{block_timestamp: timestamp}))
        assert {:ok, %Channel{close_requested: true, close_requested_at: requested_at}} = Store.get(store, @id)
        assert requested_at == @block * 1000
        assert {:error, %Errors{status: 410}} = Accounting.charge(store, @id, 1)
      end

      assert %{channels: [%{outcome: :cancelled}]} = supervise(store, state(%{block_timestamp: @block + 56}))
      assert {:ok, %Channel{close_requested: false, close_requested_at: nil}} = Store.get(store, @id)
      assert {:ok, %Channel{spent: 151}} = Accounting.charge(store, @id, 1)
    end

    test "a read that still shows the request restarts the window", %{store: store} do
      put_channel(store, spent: 100, close_requested: true, close_requested_at: @block * 1000)
      seen = @block + 50

      assert %{channels: [%{outcome: :closing}]} =
               supervise(store, state(%{settled: 100, close_requested: true, block_timestamp: seen}))

      open_at = &state(%{settled: 100, block_timestamp: &1})
      assert %{channels: [%{outcome: :closing}]} = supervise(store, open_at.(seen + 55))
      assert %{channels: [%{outcome: :cancelled}]} = supervise(store, open_at.(seen + 56))
    end

    test "an expired supervised close reopens by block time too", %{store: store} do
      put_channel(store, spent: 150, closing: true, close_expires_at: @block * 1000)

      assert %{channels: [%{outcome: :closing}]} = supervise(store, state())
      assert {:ok, %Channel{closing: true}} = Store.get(store, @id)

      assert %{channels: [%{outcome: :cancelled}]} = supervise(store, state(%{block_timestamp: @block + 1}))
      assert {:ok, %Channel{closing: false, close_requested: false, close_expires_at: nil}} = Store.get(store, @id)
    end

    test "never release a client-initiated close", %{store: store} do
      put_channel(store, spent: 150, closing: true)

      assert %{channels: [%{outcome: :closing}]} = supervise(store, state())
      assert %{channels: [%{outcome: :closing}]} = supervise(store, state(%{close_requested: true}))
      assert {:ok, %Channel{closing: true}} = Store.get(store, @id)
      refute_received {:close, _, _}
    end
  end

  describe "deposits that left the escrow" do
    test "finalize from the amount paid to the payee", %{store: store} do
      for {gone, paid, outcome} <- [
            {%{finalized: true}, 150, :closed},
            {%{deposit: 0}, 150, :closed},
            {%{finalized: true}, 149, :unrecovered}
          ] do
        put_channel(store, spent: 150, closing: true, close_requested: true)

        assert %{complete: true, channels: [%{outcome: ^outcome}]} =
                 supervise(store, state(gone), settled_to_payee: fn %Channel{channel_id: @id} -> {:ok, paid} end)

        assert {:ok, channel} = Store.get(store, @id)
        assert %Channel{status: :closed, closing: false, settled: ^paid, spent: 150} = channel
        assert %Channel{deposit: 0, close_requested: false} = channel
      end
    end

    test "fail and keep the channel when no payout is found", %{store: store} do
      put_channel(store, spent: 150)
      {:ok, before} = Store.get(store, @id)

      for {result, error} <- [{{:error, :no_event}, :no_event}, {nil, {:invalid_settled_to_payee, nil}}] do
        assert %{complete: false, channels: [%{outcome: :failed, error: ^error}]} =
                 supervise(store, state(%{finalized: true}), settled_to_payee: fn _ -> result end)
      end

      assert {:ok, ^before} = Store.get(store, @id)
    end
  end

  describe "a channel changed by another process during the run" do
    test "is finalized when it closed during the escrow read", %{store: store} do
      for {fields, state} <- [{[], %{close_requested: true}}, {[close_requested: true], %{}}] do
        put_channel(store, [spent: 150] ++ fields)

        verify = fn _channel, _opts ->
          {:ok, _} = Store.update(store, @id, &{:ok, Channel.finalize_onchain(&1, 150)})
          state(state)
        end

        assert %{complete: true, channels: [%{outcome: :finalized}]} =
                 CloseSupervisor.supervise_closes([@id], opts(store, verify, []))

        assert {:ok, %Channel{status: :closed, settled: 150}} = Store.get(store, @id)
      end

      refute_received {:close, _, _}
    end

    test "fails when it was deleted during the escrow read", %{store: store} do
      put_channel(store, spent: 150, close_requested: true)

      verify = fn _channel, _opts ->
        :ok = Store.delete(store, @id)
        state()
      end

      assert %{complete: false, channels: [%{outcome: :failed, error: %Errors{detail: "channel not found"}}]} =
               CloseSupervisor.supervise_closes([@id], opts(store, verify, []))
    end

    test "keeps a newer reservation when this close failed", %{store: store} do
      put_channel(store, spent: 150)
      newer = System.system_time(:millisecond) + 120_000

      close = fn _channel, _request ->
        {:ok, _} = Store.update(store, @id, &{:ok, %{&1 | close_expires_at: newer}})
        {:error, Errors.new(:settlement_failed, "reverted")}
      end

      assert %{channels: [%{outcome: :failed}]} = supervise(store, state(%{close_requested: true}), close: close)
      assert {:ok, %Channel{closing: true, close_expires_at: ^newer}} = Store.get(store, @id)
    end

    test "reports the transaction of a confirmed close the store lost", %{store: store} do
      put_channel(store, spent: 150)

      close = fn channel, request ->
        :ok = Store.delete(store, @id)
        confirm(:close).(channel, request)
      end

      assert %{complete: false, channels: [%{outcome: :failed, tx_hash: @tx_hash, error: %Errors{}}]} =
               supervise(store, state(%{close_requested: true}), close: close)
    end
  end

  describe "a run" do
    test "reports missing channels and isolates a raising one", %{store: store} do
      put_channel(store, spent: 150)
      put_channel(store, spent: 150, channel_id: @other_id)

      verify = fn
        %Channel{channel_id: @id}, _opts -> raise "rpc down"
        _channel, _opts -> state(%{close_requested: true})
      end

      missing = "0x" <> String.duplicate("66", 32)

      log =
        capture_log(fn ->
          result = CloseSupervisor.supervise_closes([missing, @id, @other_id], opts(store, verify, []))

          assert %{complete: false, channels: [absent, raised, closed]} = result
          assert absent.outcome == :missing
          assert %{outcome: :failed, error: {:error, %RuntimeError{message: "rpc down"}}} = raised
          assert %{channel_id: @other_id, outcome: :closed} = closed
        end)

      assert log =~ "rpc down"
    end

    test "treats a channel without an escrow as missing and reports read errors", %{store: store} do
      put_channel(store, spent: 150, escrow: nil)
      assert %{channels: [%{outcome: :missing}]} = supervise(store, state())

      put_channel(store, spent: 150)
      error = Errors.new(:verification_failed, "rpc unavailable")
      assert %{channels: [%{outcome: :failed, error: ^error}]} = supervise(store, {:error, error})

      assert %{channels: [%{outcome: :failed, error: {:invalid_channel_id, "0x01"}}]} =
               CloseSupervisor.supervise_closes(["0x01"], opts(store, fn _, _ -> state() end, []))
    end

    test "fails a channel whose state names no block time", %{store: store} do
      put_channel(store, spent: 150, close_requested: true)
      {:ok, without_block} = state()

      for state <- [Map.delete(without_block, :block_timestamp), %{without_block | block_timestamp: nil}] do
        assert %{complete: false, channels: [%{outcome: :failed, error: %Errors{detail: detail}}]} =
                 supervise(store, {:ok, state})

        assert detail =~ "block_timestamp"
      end

      assert {:ok, %Channel{close_requested: true, close_requested_at: nil}} = Store.get(store, @id)
    end

    test "requires its callbacks", %{store: store} do
      valid = opts(store, fn _, _ -> state() end, [])

      for key <- [:store, :verify_channel_state, :settled_to_payee, :close] do
        assert_raise ArgumentError, ~r/requires/, fn ->
          CloseSupervisor.supervise_closes([], Keyword.delete(valid, key))
        end
      end

      for lone <- [[schedule: %{amount: 1}], [settle: confirm(:settle)]] do
        assert_raise ArgumentError, ~r/together/, fn -> CloseSupervisor.supervise_closes([], valid ++ lone) end
      end
    end
  end

  defp supervise(store, result, overrides \\ []) do
    CloseSupervisor.supervise_closes([@id], opts(store, fn _channel, _opts -> result end, overrides))
  end

  defp opts(store, verify, overrides) do
    Keyword.merge(
      [
        store: store,
        verify_channel_state: verify,
        settled_to_payee: fn _channel -> flunk("the deposit did not leave the escrow") end,
        close: confirm(:close)
      ],
      overrides
    )
  end

  defp confirm(tag) do
    test = self()

    fn channel, request ->
      send(test, {tag, channel, request})
      {:ok, %{tx_hash: @tx_hash, settled: request.amount}}
    end
  end

  defp state(fields \\ %{}),
    do:
      {:ok,
       Map.merge(%{deposit: 1_000, settled: 0, close_requested: false, finalized: false, block_timestamp: @block}, fields)}

  defp expire_close(store), do: {:ok, _} = Store.update(store, @id, &{:ok, %{&1 | close_expires_at: 1}})

  defp put_channel(store, fields) do
    channel =
      Channel.new!(
        channel_id: Keyword.get(fields, :channel_id, @id),
        chain_id: 42_431,
        escrow: "0x4d50500000000000000000000000000000000000",
        payer: "0x1111111111111111111111111111111111111111",
        recipient: "0x2222222222222222222222222222222222222222",
        token: "0x3333333333333333333333333333333333333333",
        deposit: 1_000
      )

    {:ok, channel} = Channel.apply_voucher(channel, 100, Channel.new_proof(100, "sig-100", nil), retain_superseded: true)
    {:ok, channel} = Channel.apply_voucher(channel, 200, Channel.new_proof(200, "sig-200", nil), retain_superseded: true)
    :ok = Store.put(store, struct!(channel, fields))
  end
end
