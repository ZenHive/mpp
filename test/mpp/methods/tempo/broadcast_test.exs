defmodule MPP.Methods.Tempo.BroadcastTest do
  use ExUnit.Case, async: true

  alias MPP.Methods.Tempo.Broadcast

  @rpc_url "https://rpc.moderato.tempo.xyz"
  @raw "0x76c0"
  @hash MPP.Test.TempoTestHelpers.keccak256_hex(@raw)
  @receipt %{"transactionHash" => @hash, "status" => "0x1", "logs" => []}

  defp opts(extra \\ []) do
    Keyword.merge([req_options: [plug: {Req.Test, __MODULE__}], timeout_ms: 200, interval_ms: 5], extra)
  end

  # `send` answers the send call; each receipt lookup answers `receipt.()` and reports itself.
  defp stub(send, receipt \\ fn -> nil end) do
    test_pid = self()

    Req.Test.stub(__MODULE__, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)

      case Jason.decode!(body)["method"] do
        "eth_getTransactionReceipt" ->
          send(test_pid, :lookup)
          Req.Test.json(conn, %{"jsonrpc" => "2.0", "result" => receipt.(), "id" => 1})

        _send ->
          send.(conn)
      end
    end)
  end

  defp rpc_error(code, message),
    do: &Req.Test.json(&1, %{"jsonrpc" => "2.0", "error" => %{"code" => code, "message" => message}, "id" => 1})

  defp lookups(count \\ 0) do
    receive do
      :lookup -> lookups(count + 1)
    after
      0 -> count
    end
  end

  test "both send modes accept mixed-case hex and return the computed hash" do
    "0x" <> hex = @hash
    upper = "0x" <> String.upcase(hex)
    stub(&Req.Test.json(&1, %{"jsonrpc" => "2.0", "result" => %{@receipt | "transactionHash" => upper}, "id" => 1}))
    assert {:ok, @hash, _receipt} = Broadcast.send_sync(@raw, @hash, @rpc_url, opts())
    stub(&Req.Test.json(&1, %{"jsonrpc" => "2.0", "result" => upper, "id" => 1}))
    assert {:ok, @hash} = Broadcast.send_async(@raw, @hash, @rpc_url, opts())
    assert lookups() == 0
  end

  describe "send_sync/4" do
    test "returns the receipt the node answers with, without a lookup" do
      stub(&Req.Test.json(&1, %{"jsonrpc" => "2.0", "result" => @receipt, "id" => 1}))
      assert {:ok, @hash, %{status: _}} = Broadcast.send_sync(@raw, @hash, @rpc_url, opts())
      assert lookups() == 0
    end

    test "a definitive rejection is final" do
      for answer <- [
            rpc_error(-32_003, "insufficient funds for gas"),
            &(&1 |> Plug.Conn.put_status(400) |> Req.Test.json(%{"oops" => true}))
          ] do
        stub(answer)
        assert {:error, :rejected} = Broadcast.send_sync(@raw, @hash, @rpc_url, opts())
        assert lookups() == 0
      end
    end

    test "nonce too low makes exactly one lookup" do
      stub(rpc_error(-32_000, "nonce too low: next nonce 1, tx nonce 0"))
      assert {:error, :rejected} = Broadcast.send_sync(@raw, @hash, @rpc_url, opts())
      assert lookups() == 1

      # The node did not take this send: the receipt belongs to an earlier one.
      stub(rpc_error(-32_000, "nonce too low"), fn -> @receipt end)
      assert {:duplicate, @hash, _receipt} = Broadcast.send_sync(@raw, @hash, @rpc_url, opts())
    end

    test "an ambiguous answer polls until the confirmation budget ends" do
      stub(&Req.Test.transport_error(&1, :timeout))
      started = System.monotonic_time(:millisecond)
      assert {:error, :unresolved} = Broadcast.send_sync(@raw, @hash, @rpc_url, opts())
      assert System.monotonic_time(:millisecond) - started >= 200
      assert lookups() > 1
    end

    test "a success answer without a receipt or its hash is ambiguous" do
      for result <- [nil, Map.delete(@receipt, "transactionHash")] do
        stub(&Req.Test.json(&1, %{"jsonrpc" => "2.0", "result" => result, "id" => 1}), fn -> @receipt end)
        assert {:ok, @hash, _receipt} = Broadcast.send_sync(@raw, @hash, @rpc_url, opts())
        assert lookups() == 1
      end
    end

    test "an HTTP 5xx with an unclassified message uses receipt recovery" do
      stub(
        &(&1 |> Plug.Conn.put_status(503) |> Req.Test.json(%{"jsonrpc" => "2.0", "error" => "upstream timeout"})),
        fn -> @receipt end
      )

      assert {:ok, @hash, _receipt} = Broadcast.send_sync(@raw, @hash, @rpc_url, opts())
    end

    test "HTTP 503 recovers the receipt and distinguishes duplicate RPC messages" do
      for {code, message, outcome} <- [
            {-32_000, "upstream unavailable", :ok},
            {-32_000, "already known", :duplicate},
            {4, "already known", :duplicate}
          ] do
        response = rpc_error(code, message)
        stub(fn conn -> response.(Plug.Conn.put_status(conn, 503)) end, fn -> @receipt end)

        assert {^outcome, @hash, %{status: 1}} = Broadcast.send_sync(@raw, @hash, @rpc_url, opts())
        assert lookups() == 1
      end
    end

    test "recognizes duplicate messages in node and gateway responses" do
      error = %{"code" => -32_603, "message" => "node response", "data" => %{"DETAILS" => ["node:\nalready known"]}}

      for status <- [200, 400, 503] do
        stub(&(&1 |> Plug.Conn.put_status(status) |> Req.Test.json(%{"error" => error})), fn -> @receipt end)
        assert {:duplicate, @hash, %{status: 1}} = Broadcast.send_sync(@raw, @hash, @rpc_url, opts())
      end

      stub(rpc_error(-32_000, "Nonce already used"), fn -> @receipt end)
      assert {:duplicate, @hash, %{status: 1}} = Broadcast.send_async(@raw, @hash, @rpc_url, opts())
    end

    test "a pooled transaction timeout takes precedence over its message and data" do
      error = %{"code" => 4, "message" => "already known", "data" => "nonce too low"}
      stub(&Req.Test.json(&1, %{"error" => error}), fn -> @receipt end)
      assert {:ok, @hash, %{status: 1}} = Broadcast.send_sync(@raw, @hash, @rpc_url, opts())
    end

    test "decoded duplicate messages follow message keys and respect wire limits" do
      message = ~S("node:\nalready known")
      nested = fn depth -> String.duplicate("[", depth) <> message <> String.duplicate("]", depth) end
      strings = fn n -> "[" <> String.duplicate(~S("",), n - 2) <> ~s({"MESSAGE":#{message}}]) end
      sized = fn n -> message <> String.duplicate(" ", n - byte_size(message)) end

      for {body, tag} <- [
            {~s({"error":{"data":{"reason":#{message}}}}), :duplicate},
            {~s({"hint":{"reason":#{message}}}), :ok},
            {~S({"detail":"unknown transaction"}), :ok},
            {nested.(16), :duplicate},
            {nested.(17), :ok},
            {strings.(256), :duplicate},
            {strings.(257), :ok},
            {sized.(65_536), :duplicate},
            {sized.(65_537), :ok},
            {String.duplicate(" ", 65_536) <> ~S("already known"), :duplicate}
          ] do
        stub(&Plug.Conn.send_resp(&1, 502, body), fn -> @receipt end)
        assert {^tag, @hash, %{status: 1}} = Broadcast.send_sync(@raw, @hash, @rpc_url, opts())
      end
    end

    test "a stalled send or lookup cannot outlast the confirmation budget" do
      stall = fn conn ->
        Process.sleep(2_000)
        Req.Test.json(conn, %{"jsonrpc" => "2.0", "result" => nil, "id" => 1})
      end

      Req.Test.stub(__MODULE__, stall)
      started = System.monotonic_time(:millisecond)
      assert {:error, :unresolved} = Broadcast.send_sync(@raw, @hash, @rpc_url, opts(timeout_ms: 150))
      assert System.monotonic_time(:millisecond) - started < 600

      started = System.monotonic_time(:millisecond)
      assert {:error, :unresolved} = Broadcast.send_async(@raw, @hash, @rpc_url, opts(timeout_ms: 150))
      assert System.monotonic_time(:millisecond) - started < 600
    end

    test "a passed validBefore ends polling at once with one final lookup" do
      stub(&Req.Test.transport_error(&1, :timeout))
      clock = fn -> 1_000_000_000 end

      assert {:error, :unresolved} =
               Broadcast.send_sync(@raw, @hash, @rpc_url, opts(timeout_ms: 60_000, valid_before: 900_000, clock: clock))

      assert lookups() == 2
    end

    test "a failed lookup leaves the outcome open" do
      Req.Test.stub(__MODULE__, &Req.Test.transport_error(&1, :econnrefused))
      assert {:error, :unresolved} = Broadcast.send_sync(@raw, @hash, @rpc_url, opts())
    end
  end

  describe "send_async/4" do
    test "returns the signed transaction hash" do
      stub(&Req.Test.json(&1, %{"jsonrpc" => "2.0", "result" => @hash, "id" => 1}))
      assert {:ok, @hash} = Broadcast.send_async(@raw, @hash, @rpc_url, opts())
      assert lookups() == 0
    end

    test "a definitive rejection is final" do
      for answer <- [
            rpc_error(-32_003, "insufficient funds for gas"),
            &Req.Test.json(&1, %{"error" => %{"code" => -32_602}})
          ] do
        stub(answer)
        assert {:error, :rejected} = Broadcast.send_async(@raw, @hash, @rpc_url, opts())
        assert lookups() == 0
      end
    end

    test "a success answer without a hash or without a result is ambiguous" do
      for answer <- [
            &Req.Test.json(&1, %{"jsonrpc" => "2.0", "result" => 7, "id" => 1}),
            &Req.Test.json(&1, %{"jsonrpc" => "2.0", "id" => 1})
          ] do
        stub(answer, fn -> @receipt end)
        assert {:ok, @hash, _receipt} = Broadcast.send_async(@raw, @hash, @rpc_url, opts())
      end
    end

    test "an ambiguous answer makes one lookup" do
      stub(rpc_error(-32_000, "expiring nonce transaction already included"))
      assert {:error, :duplicate_unresolved} = Broadcast.send_async(@raw, @hash, @rpc_url, opts())
      assert lookups() == 1

      stub(rpc_error(-32_000, "already known"), fn -> @receipt end)
      assert {:duplicate, @hash, %{status: _}} = Broadcast.send_async(@raw, @hash, @rpc_url, opts())

      stub(rpc_error(4, "timeout"), fn -> @receipt end)
      assert {:ok, @hash, %{status: _}} = Broadcast.send_async(@raw, @hash, @rpc_url, opts())
    end
  end

  describe "included/3" do
    test "reports a receipt, an absent transaction, and a lookup it cannot trust" do
      stub(rpc_error(-32_000, "unused"), fn -> @receipt end)
      assert {:ok, %{status: 1}} = Broadcast.included(@hash, @rpc_url, opts())

      stub(rpc_error(-32_000, "unused"))
      assert :not_found = Broadcast.included(@hash, @rpc_url, opts())
      assert lookups() == 2

      for answer <- [
            rpc_error(-32_000, "busy"),
            &Req.Test.transport_error(&1, :timeout),
            &(&1 |> Plug.Conn.put_status(502) |> Plug.Conn.send_resp(502, "bad gateway")),
            &Req.Test.json(&1, %{"jsonrpc" => "2.0", "result" => "0x1", "id" => 1})
          ] do
        Req.Test.stub(__MODULE__, answer)
        assert :error = Broadcast.included(@hash, @rpc_url, opts())
      end
    end

    test "a lookup slower than its share of the budget is an error, not an absent transaction" do
      Req.Test.stub(__MODULE__, fn conn ->
        Process.sleep(300)
        Req.Test.json(conn, %{"jsonrpc" => "2.0", "result" => nil, "id" => 1})
      end)

      started = System.monotonic_time(:millisecond)
      assert :error = Broadcast.included(@hash, @rpc_url, opts())
      assert System.monotonic_time(:millisecond) - started < 250
    end
  end

  describe "already_held?/1" do
    test "matches the messages of a node that already holds the transaction" do
      for message <- [
            "already known",
            "AlreadyKnown",
            "known transaction: 0xab",
            "ExpiringNonceReplay",
            "expiring nonce transaction already included"
          ] do
        assert Broadcast.already_held?(message), message
      end

      refute Broadcast.already_held?("nonce too low")
      refute Broadcast.already_held?("unknown transaction type")
    end
  end
end
