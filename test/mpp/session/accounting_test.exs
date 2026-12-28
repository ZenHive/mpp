defmodule MPP.Session.AccountingTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias MPP.Errors
  alias MPP.Session.Accounting
  alias MPP.Session.Channel
  alias MPP.Session.ETSStore
  alias MPP.Session.Store

  @channel_id "0x" <> String.duplicate("44", 32)
  @payer "0x1111111111111111111111111111111111111111"
  @mach "0x20c000000000000000000000f37de3740ADec032"

  defmodule FailingStore do
    @moduledoc false
    @behaviour Store

    @impl true
    def get(_channel_id), do: {:error, :unavailable}
    @impl true
    def put(_channel), do: {:error, :unavailable}
    @impl true
    def update(_channel_id, _fun), do: {:error, :unavailable}
    @impl true
    def delete(_channel_id), do: {:error, :unavailable}
  end

  setup do
    name = :"#{__MODULE__}.#{System.unique_integer([:positive])}"
    start_supervised!(ETSStore.child_spec(name: name))
    {:ok, store: {ETSStore, [name: name]}}
  end

  describe "charge/4" do
    test "deducts from the accepted balance on every unkeyed call", %{store: store} do
      put_channel(store)

      assert {:ok, %Channel{spent: 70, units: 3, idempotency_markers: markers}} =
               Accounting.charge(store, @channel_id, 30)

      assert markers == %{}
      assert {:ok, %Channel{spent: 100, units: 4}} = Accounting.charge(store, @channel_id, 30)
    end

    test "charges once per key and refuses the key with another amount", %{store: store} do
      put_channel(store)

      assert {:ok, %Channel{spent: 70, units: 3}} = Accounting.charge(store, @channel_id, 30, idempotency_key: "job")
      assert {:ok, %Channel{spent: 70, units: 3}} = Accounting.charge(store, @channel_id, 30, idempotency_key: "job")

      assert {:error, :idempotency_key_conflict} = Accounting.charge(store, @channel_id, 31, idempotency_key: "job")
      assert {:ok, %Channel{spent: 100}} = Accounting.charge(store, @channel_id, 30, idempotency_key: "other")
      assert {:ok, %Channel{spent: 100, units: 4}} = Store.get(store, @channel_id)
    end

    test "a zero amount counts one unit per charge, and none on a replay", %{store: store} do
      put_channel(store)

      assert {:ok, %Channel{spent: 40, units: 3}} = Accounting.charge(store, @channel_id, 0)
      assert {:ok, %Channel{spent: 40, units: 4}} = Accounting.charge(store, @channel_id, 0, idempotency_key: "job")
      assert {:ok, %Channel{spent: 40, units: 4}} = Accounting.charge(store, @channel_id, 0, idempotency_key: "job")
      assert {:error, :idempotency_key_conflict} = Accounting.charge(store, @channel_id, 1, idempotency_key: "job")
      assert {:ok, %Channel{spent: 40, units: 4}} = Store.get(store, @channel_id)
    end

    test "concurrent retries of one key charge once", %{store: store} do
      put_channel(store)

      results =
        1..8
        |> Task.async_stream(fn _ -> Accounting.charge(store, @channel_id, 10, idempotency_key: "job") end)
        |> Enum.map(fn {:ok, result} -> result end)

      assert Enum.all?(results, &match?({:ok, %Channel{spent: 50}}, &1))
      assert {:ok, %Channel{spent: 50, units: 3}} = Store.get(store, @channel_id)
    end

    test "a refused charge records nothing and can succeed later", %{store: store} do
      put_channel(store)

      assert {:error, %Errors{status: 402, detail: "requested 161, available 160", funding_url: nil}} =
               Accounting.charge(store, @channel_id, 161, idempotency_key: "job")

      assert {:ok, %Channel{idempotency_markers: markers}} = Store.get(store, @channel_id)
      assert markers == %{}
      assert {:ok, _} = Store.update(store, @channel_id, &Channel.apply_voucher(&1, 300))
      assert {:ok, %Channel{spent: 201}} = Accounting.charge(store, @channel_id, 161, idempotency_key: "job")
    end

    test "an expired marker is dropped, so its key charges again", %{store: store} do
      stale = %{amount: 30, units: 0, expires_at: System.system_time(:millisecond), outcome: :charged}
      put_channel(store, idempotency_markers: %{"charge:job" => stale, "charge:old" => stale})

      assert {:ok, %Channel{spent: 70} = channel} = Accounting.charge(store, @channel_id, 30, idempotency_key: "job")
      assert Map.keys(channel.idempotency_markers) == ["charge:job"]
    end

    test "links an uncovered MACH charge to the onramp", %{store: store} do
      put_channel(store, token: @mach, chain_id: 4217)

      assert {:error, %Errors{funding_url: "https://wallet.tempo.xyz/agent" <> _}} =
               Accounting.charge(store, @channel_id, 500)
    end

    test "rejects unknown, closed and closing channels", %{store: store} do
      assert {:error, %Errors{status: 410, detail: "channel not found"}} = Accounting.charge(store, @channel_id, 1)
      assert {:error, %Errors{detail: "invalid session channelId"}} = Accounting.charge(store, "0x01", 1)

      for {fields, detail} <- [
            {[status: :closed], "channel is closed"},
            {[closing: true], "channel is closing"},
            {[close_requested: true], "channel has a pending close request"}
          ] do
        put_channel(store, fields)
        assert {:error, %Errors{status: 410, detail: ^detail}} = Accounting.charge(store, @channel_id, 1)
      end
    end

    test "a store failure is logged and hidden" do
      log =
        capture_log(fn ->
          assert {:error, %Errors{detail: detail}} = Accounting.charge(FailingStore, @channel_id, 1)
          refute detail =~ "unavailable"
        end)

      assert log =~ "charge store failure"
      assert log =~ ":unavailable"
    end

    test "raises on invalid arguments", %{store: store} do
      for {amount, opts} <- [{-1, []}, {1, [idempotency_key: ""]}, {1, [retention_ms: 0]}, {1, [unknown: 1]}] do
        assert_raise ArgumentError, fn -> Accounting.charge(store, @channel_id, amount, opts) end
      end
    end
  end

  describe "credit/4" do
    test "returns an amount once per key", %{store: store} do
      put_channel(store)
      opts = [idempotency_key: "refund", units: 1]

      assert {:ok, %{channel: %Channel{spent: 15, units: 1}, replayed: false}} =
               Accounting.credit(store, @channel_id, 25, opts)

      assert {:ok, %{channel: %Channel{spent: 15, units: 1}, replayed: true}} =
               Accounting.credit(store, @channel_id, 25, opts)

      assert {:error, :idempotency_key_conflict} = Accounting.credit(store, @channel_id, 24, opts)

      assert {:error, :idempotency_key_conflict} =
               Accounting.credit(store, @channel_id, 25, Keyword.put(opts, :units, 0))

      assert {:ok, %Channel{spent: 15}} = Store.get(store, @channel_id)
    end

    test "charge and credit keys are separate", %{store: store} do
      put_channel(store)
      assert {:ok, %Channel{spent: 50}} = Accounting.charge(store, @channel_id, 10, idempotency_key: "job")

      assert {:ok, %{channel: channel, replayed: false}} =
               Accounting.credit(store, @channel_id, 10, idempotency_key: "job")

      assert channel.spent == 40
      assert Map.keys(channel.idempotency_markers) == ["charge:job", "credit:job"]
    end

    test "a declined credit stays declined for its key", %{store: store} do
      put_channel(store)

      assert {:declined, :exceeds_spent, %{replayed: false}} =
               Accounting.credit(store, @channel_id, 41, idempotency_key: "refund")

      assert {:ok, %Channel{spent: 50}} = Accounting.charge(store, @channel_id, 10)

      assert {:declined, :exceeds_spent, %{channel: %Channel{spent: 50}, replayed: true}} =
               Accounting.credit(store, @channel_id, 41, idempotency_key: "refund")
    end

    test "never lowers spent below what settled or may still settle", %{store: store} do
      future = System.system_time(:millisecond) + 60_000

      for {fields, amount, expected} <- [
            {[settled: 30], 10, :ok},
            {[settled: 30], 11, :below_settled},
            {[pending_settlement: %{proof: Channel.new_proof(35, "sig", nil), expires_at: future}], 5, :ok},
            {[pending_settlement: %{proof: Channel.new_proof(35, "sig", nil), expires_at: future}], 6, :below_settled},
            {[pending_settlement: %{proof: Channel.new_proof(35, "sig", nil), expires_at: 1}], 6, :ok},
            {[status: :closed], 1, :finalized},
            {[closing: true], 1, :closing},
            {[close_requested: true], 1, :closing}
          ] do
        put_channel(store, fields)

        case {expected, Accounting.credit(store, @channel_id, amount, idempotency_key: "refund")} do
          {:ok, result} ->
            assert {:ok, %{channel: %Channel{spent: spent}}} = result
            assert spent == 40 - amount

          {reason, result} ->
            assert {:declined, ^reason, %{channel: %Channel{spent: 40}}} = result
        end
      end
    end

    test "refuses new keys at marker capacity but replays recorded ones", %{store: store} do
      live = %{amount: 1, units: 0, expires_at: System.system_time(:millisecond) + 60_000, outcome: :credited}
      put_channel(store, idempotency_markers: Map.new(1..1024, &{"credit:#{&1}", live}))

      assert {:error, :marker_capacity} = Accounting.credit(store, @channel_id, 1, idempotency_key: "new")
      assert {:ok, %{replayed: true}} = Accounting.credit(store, @channel_id, 1, idempotency_key: "7")
    end

    test "reports a failed store write as unknown and an unknown channel as an error", %{store: store} do
      assert {:unknown, :unavailable} = Accounting.credit(FailingStore, @channel_id, 1, idempotency_key: "refund")

      assert {:error, %Errors{detail: "channel not found"}} =
               Accounting.credit(store, @channel_id, 1, idempotency_key: "refund")
    end

    test "raises on invalid arguments", %{store: store} do
      for {amount, opts} <- [
            {0, [idempotency_key: "k"]},
            {1, []},
            {1, [idempotency_key: "k", units: -1]},
            {1, [idempotency_key: "k", retention_ms: 1.5]}
          ] do
        assert_raise ArgumentError, fn -> Accounting.credit(store, @channel_id, amount, opts) end
      end
    end
  end

  defp put_channel(store, fields \\ []) do
    channel =
      Channel.new!(
        channel_id: @channel_id,
        payer: @payer,
        recipient: "0x2222222222222222222222222222222222222222",
        token: "0x3333333333333333333333333333333333333333",
        deposit: 1_000,
        cumulative_amount: 200,
        spent: 40,
        units: 2
      )

    :ok = Store.put(store, struct!(%{channel | status: :active}, fields))
  end
end
