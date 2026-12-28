defmodule MPP.Methods.TempoFullFlowTest do
  @moduledoc """
  Full Plug pipeline tests for the Tempo payment method with stubbed RPC.

  Tests the complete 402 -> credential -> verify -> receipt flow through `MPP.Plug`,
  covering memo matching, dedup replay prevention, fee-payer edge cases, optimistic
  multicall correctness, and log filtering.

  Unlike `tempo_test.exs` (unit, tests verify/2 directly) and `tempo_integration_test.exs`
  (real Moderato testnet, tagged `:integration`), these always run with stubbed RPC.
  """

  # async: false — these tests start MPP.Test.TempoMemoryStore, whose Agent is
  # registered under the global name __MODULE__. Two async modules starting it
  # concurrently raise {:already_started, pid} and, worse, share one dedup table.
  use ExUnit.Case, async: false

  import MPP.Test.TempoTestHelpers

  alias MPP.Credential
  alias MPP.Headers
  alias MPP.Methods.Tempo
  alias MPP.Plug, as: PaymentPlug
  alias MPP.Receipt
  alias MPP.Test.TempoMemoryStore
  alias Onchain.Tempo.Transaction.Builder, as: TempoTxBuilder

  defmodule FixedTTLStore do
    @moduledoc false
    defdelegate get(key), to: TempoMemoryStore
    defdelegate put(key, value), to: TempoMemoryStore
    defdelegate check_and_mark(key, value), to: TempoMemoryStore

    def put(key, value, opts) do
      send(self(), {:write_with_ttl, key, opts})
      put(key, value)
    end
  end

  # --- Constants ---

  @rpc_url "https://rpc.moderato.tempo.xyz"
  @token_address "0x20C0000000000000000000000000000000000000"
  @recipient "0x1234567890AbcdEF1234567890aBcDeF12345678"
  @tx_hash "0x" <> String.duplicate("ab", 32)
  @chain_id 42_431
  @amount "1000000"
  @hmac_secret "test-secret-for-full-flow-of-32-bytes"
  @realm "full-flow-test.example.com"

  # Event topics
  @transfer_topic "0xddf252ad1be2c89b69c2b068fc378daa952ba7f163c4a11628f55a4df523b3ef"
  @transfer_with_memo_topic "0x57bc7354aa85aed339e000bccffabbc529466af35f0772c8f8ee1145927de7f0"
  @test_memo "0x" <> String.duplicate("ab", 32)

  # Deterministic test keys (Hardhat defaults, no value)
  @client_private_key "ac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80"
  @fee_payer_private_key "59c6995e998f97a5a0044966f0945389dc9e86dae88c7a8412f4603b6b78690d"

  # ============================================================================
  # Test 1: Fee-payer type="hash" rejection
  # ============================================================================

  describe "fee-payer rejects hash credential at Plug level" do
    test "returns invalid-payload error for hash credential when feePayer is true" do
      config = init_tempo_config(fee_payer_config())

      body = submit_credential!(config, %{"type" => "hash", "hash" => @tx_hash})

      assert body["type"] =~ "invalid-payload"
      assert body["detail"] =~ "feePayer"
    end
  end

  # ============================================================================
  # Test 2: Hash-path receipt with extra unrelated logs
  # ============================================================================

  describe "hash path filters correct Transfer from noisy logs" do
    test "selects correct Transfer event ignoring unrelated logs" do
      config = init_tempo_config_with_store()
      challenge = request_challenge!(config)
      memo = bound_memo(challenge)

      unrelated_log = %{
        "address" => "0x0000000000000000000000000000000000000001",
        "topics" => ["0x" <> String.duplicate("ff", 32)],
        "data" => "0x" <> String.duplicate("00", 32),
        "blockNumber" => "0x1a",
        "transactionHash" => @tx_hash,
        "logIndex" => "0x0"
      }

      wrong_token_transfer = transfer_log(token: "0x0000000000000000000000000000000000000099")
      correct_transfer = transfer_with_memo_log(memo: memo, from: test_sender_address())

      receipt = success_receipt(logs: [unrelated_log, wrong_token_transfer, correct_transfer])
      stub_receipt(receipt)

      conn = submit_challenge_expect_success!(config, challenge, %{"type" => "hash", "hash" => @tx_hash})

      assert conn.assigns.mpp_payer == test_sender_address()
      assert conn.assigns[:mpp_receipt].reference == @tx_hash
      assert conn.assigns[:mpp_receipt].status == "success"
      assert conn.assigns[:mpp_receipt].method == "tempo"
    end
  end

  # ============================================================================
  # Tests 3 & 4: transferWithMemo
  # ============================================================================

  describe "transferWithMemo full flow" do
    test "omits the payer when matching transfers debit different accounts" do
      config = init_tempo_config_with_store()
      challenge = request_challenge!(config)
      memo = bound_memo(challenge)
      logs = for from <- [test_sender_address(), @recipient], do: transfer_with_memo_log(memo: memo, from: from)
      stub_receipt(success_receipt(logs: logs))

      conn = submit_challenge_expect_success!(config, challenge, %{"type" => "hash", "hash" => @tx_hash})
      refute Map.has_key?(conn.assigns, :mpp_payer)
    end

    test "a forged credential source cannot claim the matching transfer" do
      config = init_tempo_config_with_store()
      challenge = request_challenge!(config)

      stub_receipt(
        success_receipt(logs: [transfer_with_memo_log(memo: bound_memo(challenge), from: test_sender_address())])
      )

      credential = %Credential{
        challenge: challenge,
        payload: %{"type" => "hash", "hash" => @tx_hash},
        source: "did:pkh:eip155:42431:" <> @recipient
      }

      conn =
        :get
        |> Plug.Test.conn("/api/data")
        |> Plug.Conn.put_req_header("authorization", Headers.format_credential(credential))
        |> PaymentPlug.call(config)

      assert conn.status == 402
      assert Jason.decode!(conn.resp_body)["detail"] == "No matching Transfer event found in transaction"
      refute Map.has_key?(conn.assigns, :mpp_payer)
    end

    test "hash path: rejects when log has wrong memo" do
      config = init_tempo_config_with_store()

      wrong_memo = "0x" <> String.duplicate("cd", 32)
      stub_receipt(success_receipt(logs: [transfer_with_memo_log(memo: wrong_memo)]))

      body = submit_credential!(config, %{"type" => "hash", "hash" => @tx_hash})

      assert body["type"] =~ "verification-failed"
    end

    test "hash path: rejects plain Transfer" do
      config = init_tempo_config_with_store()

      # success_receipt() generates a plain Transfer log (no memo)
      stub_receipt(success_receipt())

      body = submit_credential!(config, %{"type" => "hash", "hash" => @tx_hash})

      assert body["type"] =~ "verification-failed"
    end

    test "hash path: accepts matching transferWithMemo" do
      config = init_tempo_config_with_store()
      challenge = request_challenge!(config)
      memo = bound_memo(challenge)
      stub_receipt(success_receipt(logs: [transfer_with_memo_log(memo: memo)]))

      conn = submit_challenge_expect_success!(config, challenge, %{"type" => "hash", "hash" => @tx_hash})

      assert %Receipt{} = receipt = conn.assigns[:mpp_receipt]
      assert receipt.status == "success"
      assert receipt.method == "tempo"
      assert receipt.reference == @tx_hash

      # Verify Payment-Receipt header
      conn = Plug.Conn.send_resp(conn, 200, "ok")
      assert [receipt_header] = Plug.Conn.get_resp_header(conn, "payment-receipt")
      assert {:ok, parsed} = Headers.parse_receipt(receipt_header)
      assert parsed.reference == receipt.reference
    end

    test "a sponsored challenge with a body digest requires attribution on the call and receipt" do
      start_supervised!(TempoMemoryStore)
      sponsor = Keyword.fetch!(fee_payer_config(), :method_config)
      digest = MPP.BodyDigest.compute("")
      config = init_tempo_config(digest: digest, method_config: Map.put(sponsor, "store", TempoMemoryStore))
      challenge = request_challenge!(config)
      assert challenge.digest == digest
      memo = bound_memo(challenge)

      payload = fn calldata ->
        call = build_call(@token_address, calldata)
        tx_hex = build_tempo_tx(calls: [call], chain_id: @chain_id, fee_payer: true)
        %{"type" => "transaction", "signature" => tx_hex}
      end

      stub_broadcast_and_receipt(success_receipt())
      plain = payload.(transfer_calldata(@recipient, 1_000_000))
      error = submit_challenge!(config, challenge, plain)
      assert error["detail"] == "Payment memo is not bound to this challenge"

      bound = payload.(transfer_with_memo_calldata(@recipient, 1_000_000, memo))
      error = submit_challenge!(config, challenge, bound)
      assert error["detail"] == "No matching Transfer event found in transaction"

      stub_broadcast_and_receipt(success_receipt(logs: [transfer_with_memo_log(memo: memo)]))
      conn = submit_challenge_expect_success!(config, challenge, bound)
      assert conn.assigns.mpp_receipt.status == "success"
    end

    test "transaction path: accepts matching transferWithMemo" do
      config = init_tempo_config_with_store()
      challenge = request_challenge!(config)
      memo = bound_memo(challenge)

      call = build_call(@token_address, transfer_with_memo_calldata(@recipient, 1_000_000, memo))
      tx_hex = build_tempo_tx(calls: [call], chain_id: @chain_id)

      stub_broadcast_and_receipt(success_receipt(logs: [transfer_with_memo_log(memo: memo)]))

      conn =
        submit_challenge_expect_success!(config, challenge, %{
          "type" => "transaction",
          "signature" => tx_hex
        })

      assert conn.assigns[:mpp_receipt].status == "success"
    end
  end

  # ============================================================================
  # Test 5: Fee-payer malformed client transaction rejection
  # ============================================================================

  describe "fee-payer malformed transaction rejection" do
    test "rejects transaction missing fee_payer_signature placeholder" do
      config = init_tempo_config(fee_payer_config())

      # Build a normal tx (fee_payer: false → no placeholder) with otherwise-valid
      # gas economics, so the placeholder check is what rejects it.
      call = build_call(@token_address, transfer_calldata(@recipient, 1_000_000))

      tx_hex =
        build_tempo_tx(
          calls: [call],
          chain_id: @chain_id,
          fee_payer: false,
          gas_limit: 51_299,
          max_fee_per_gas: 1_000_000_000,
          max_priority_fee_per_gas: 1_000_000_000,
          nonce_key: expiring_nonce_key(),
          valid_before: future_valid_before()
        )

      body =
        submit_credential!(config, %{"type" => "transaction", "signature" => tx_hex})

      assert body["type"] =~ "verification-failed"
      assert body["detail"] =~ "placeholder"
    end

    test "rejects transaction with non-empty fee_token" do
      config = init_tempo_config(fee_payer_config())

      # A signed sponsor-shaped envelope (placeholder, expiring nonce, in-window
      # valid_before) whose only defect is a NON-EMPTY fee_token.
      call = build_call(@token_address, transfer_calldata(@recipient, 1_000_000))

      tx_hex =
        build_tempo_tx(calls: [call], chain_id: @chain_id, fee_payer: true, fee_token: decode_address(@token_address))

      body =
        submit_credential!(config, %{"type" => "transaction", "signature" => tx_hex})

      assert body["type"] =~ "verification-failed"
      assert body["detail"] =~ "fee_token"
    end
  end

  # ============================================================================
  # Test 6: Transaction replay/dedup through Plug
  # ============================================================================

  describe "transaction dedup through Plug flow" do
    test "the identical transaction returns its original receipt once" do
      start_supervised!(TempoMemoryStore)

      config = init_tempo_config(method_config: %{"store" => TempoMemoryStore})
      challenge = request_challenge!(config)
      memo = bound_memo(challenge)

      call = build_call(@token_address, transfer_with_memo_calldata(@recipient, 1_000_000, memo))
      tx_hex = build_tempo_tx(calls: [call], chain_id: @chain_id)
      payload = %{"type" => "transaction", "signature" => tx_hex}

      stub_broadcast_and_receipt(success_receipt(logs: [transfer_with_memo_log(memo: memo)]))

      # First: succeeds
      conn = submit_challenge_expect_success!(config, challenge, payload)

      assert conn.assigns[:mpp_receipt].status == "success"

      assert conn.assigns.mpp_payer == test_sender_address()
      recovered = submit_challenge_expect_success!(config, challenge, payload)
      assert recovered.assigns.mpp_payer == test_sender_address()
      assert recovered.assigns.mpp_receipt == conn.assigns.mpp_receipt

      body = submit_challenge!(config, challenge, payload)

      assert body["type"] =~ "invalid-challenge"
      assert body["detail"] =~ "already used"
    end
  end

  # ============================================================================
  # Test 7: Optimistic multicall pre-broadcast simulation
  # ============================================================================

  describe "optimistic multicall simulates the full transaction before broadcast" do
    test "simulates via eth_simulateV1, then broadcasts" do
      config = init_tempo_config_with_store(%{"wait_for_confirmation" => false})
      challenge = request_challenge!(config)
      memo = bound_memo(challenge)

      # Build 3-call tx: [approve(dex), swap(dex), transfer(token)]. The full tx is
      # simulated via eth_simulateV1 — there is no per-call eth_call to mis-target.
      dex = dex_address()
      approve_call = build_call(@token_address, approve_calldata(dex, 1_000_000))
      swap_call = build_call(dex, swap_calldata(@token_address, @token_address, 1_000_000, 1_000_000))
      transfer_call = build_call(@token_address, transfer_with_memo_calldata(@recipient, 1_000_000, memo))
      tx_hex = build_tempo_tx(calls: [approve_call, swap_call, transfer_call], chain_id: @chain_id)

      test_pid = self()

      Req.Test.stub(TempoFullFlow, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        request = Jason.decode!(body)
        send(test_pid, {:rpc_call, request["method"]})

        case request["method"] do
          # Asked before the send: the chain does not hold the transaction yet.
          "eth_getTransactionReceipt" ->
            Req.Test.json(conn, %{"jsonrpc" => "2.0", "result" => nil, "id" => 1})

          "eth_simulateV1" ->
            Req.Test.json(conn, simulate_success_body())

          "eth_sendRawTransaction" ->
            Req.Test.json(conn, %{"jsonrpc" => "2.0", "result" => keccak256_hex(hd(request["params"])), "id" => 1})
        end
      end)

      conn =
        submit_challenge_expect_success!(config, challenge, %{
          "type" => "transaction",
          "signature" => tx_hex
        })

      assert conn.assigns[:mpp_receipt].status == "success"

      # The full tx is simulated before broadcast.
      assert_received {:rpc_call, "eth_simulateV1"}
      assert_received {:rpc_call, "eth_sendRawTransaction"}
    end
  end

  # ============================================================================
  # Test 8: Fee-payer replay/dedup
  # ============================================================================

  describe "fee-payer dedup" do
    test "a co-signed transaction recovers one receipt" do
      start_supervised!(TempoMemoryStore)

      fee_payer_mc = Keyword.fetch!(fee_payer_config(), :method_config)

      config =
        init_tempo_config(method_config: Map.put(fee_payer_mc, "store", TempoMemoryStore))

      challenge = request_challenge!(config)
      memo = bound_memo(challenge)
      call = build_call(@token_address, transfer_with_memo_calldata(@recipient, 1_000_000, memo))

      {:ok, signed_tx} =
        TempoTxBuilder.build_fee_payer_multicall(
          private_key: @client_private_key,
          calls: [typed_call(call)],
          chain_id: @chain_id,
          rpc_url: @rpc_url,
          # Pin gas so the builder skips eth_estimateGas — this suite is offline
          # (stubbed RPC); an omitted gas_limit would make a real network call.
          gas_limit: 1_000_000,
          nonce: 0,
          nonce_key: expiring_nonce_key_int(),
          valid_before: future_valid_before()
        )

      payload = %{"type" => "transaction", "signature" => signed_tx}
      stub_broadcast_and_receipt(success_receipt(logs: [transfer_with_memo_log(memo: memo)]))

      # First: co-signed and broadcast succeeds
      conn = submit_challenge_expect_success!(config, challenge, payload)

      assert conn.assigns[:mpp_receipt].status == "success"

      recovered = submit_challenge_expect_success!(config, challenge, payload)
      assert recovered.assigns.mpp_receipt == conn.assigns.mpp_receipt

      body = submit_challenge!(config, challenge, payload)

      assert body["type"] =~ "invalid-challenge"
      assert body["detail"] =~ "already used"
    end
  end

  describe "recovering a lost Tempo charge response" do
    setup do
      start_supervised!(TempoMemoryStore)
      :ok
    end

    test "binds the original credential, URL, method and available resource on GET" do
      config = recovery_config(resource_check: fn conn -> conn.assigns[:availability] || :ok end)
      {challenge, credential} = hash_payment(config)

      request = fn method, path, credential, availability ->
        method
        |> Plug.Test.conn(path)
        |> Plug.Conn.assign(:availability, availability)
        |> Plug.Conn.put_req_header("authorization", Headers.format_credential(credential))
        |> PaymentPlug.call(config)
      end

      url = "/data?item=1"
      receipt = request.(:get, url, credential, :ok).assigns.mpp_receipt
      other_source = %{credential | source: "did:pkh:eip155:42431:" <> @recipient}
      extra_payload = put_in(credential.payload["extra"], "other")
      wrong_id = %{credential | challenge: %{challenge | id: "wrong"}}

      for {method, path, other} <- [
            {:get, "/data?item=2", credential},
            {:head, url, credential},
            {:get, url, other_source},
            {:get, url, extra_payload},
            {:get, url, wrong_id}
          ] do
        assert request.(method, path, other, :ok).status == 402
      end

      assert request.(:get, url, credential, :gone).status == 410
      assert request.(:get, url, credential, :ok).assigns.mpp_receipt == receipt
      assert request.(:get, url, credential, :ok).status == 402
    end

    test "only one concurrent HEAD retry receives the original receipt" do
      config = recovery_config()
      {_challenge, credential} = hash_payment(config)

      retry = fn ->
        :head
        |> Plug.Test.conn("/api/data")
        |> Plug.Conn.put_req_header("authorization", Headers.format_credential(credential))
        |> PaymentPlug.call(config)
      end

      receipt = retry.().assigns.mpp_receipt
      results = 1..12 |> Task.async_stream(fn _ -> retry.() end) |> Enum.map(fn {:ok, conn} -> conn end)
      assert [winner] = Enum.reject(results, & &1.halted)
      assert winner.assigns.mpp_receipt == receipt

      for rejected <- Enum.filter(results, & &1.halted) do
        assert rejected.status == 402
        assert rejected.resp_body == ""
      end
    end

    test "a POST bound to a body digest recovers only when the body matches" do
      body = "item=1"
      config = recovery_config(digest: MPP.BodyDigest.compute(body))
      {_challenge, credential} = hash_payment(config)

      submit = fn bytes ->
        :post
        |> Plug.Test.conn("/api/data", bytes)
        |> Plug.Conn.put_req_header("authorization", Headers.format_credential(credential))
        |> PaymentPlug.call(config)
      end

      receipt = submit.(body).assigns.mpp_receipt
      assert submit.("item=2").status == 402
      assert submit.(body).assigns.mpp_receipt == receipt
      assert submit.(body).status == 402
    end

    for method <- [:post, :put] do
      test "a #{method |> to_string() |> String.upcase()} without a bound digest cannot recover a charge" do
        config = recovery_config()
        {_challenge, credential} = hash_payment(config)

        retry = fn method ->
          method
          |> Plug.Test.conn("/api/data")
          |> Plug.Conn.put_req_header("authorization", Headers.format_credential(credential))
          |> PaymentPlug.call(config)
        end

        assert %Receipt{} = retry.(unquote(method)).assigns.mpp_receipt
        assert retry.(unquote(method)).status == 402
        assert retry.(:get).status == 402
      end
    end

    test "two distinct settled credentials share the challenge's one recovery on a fixed-TTL store" do
      config = init_tempo_config(method_config: %{"store" => FixedTTLStore})
      {challenge, first} = hash_payment(config)
      other_hash = "0x" <> String.duplicate("cd", 32)
      second = put_in(first.payload["hash"], other_hash)

      assert submit_challenge_conn(config, challenge, first.payload).assigns.mpp_receipt.reference == @tx_hash
      log = Map.put(transfer_with_memo_log(memo: bound_memo(challenge)), "transactionHash", other_hash)
      stub_receipt(Map.put(success_receipt(logs: [log]), "transactionHash", other_hash))
      paid = submit_challenge_conn(config, challenge, second.payload).assigns.mpp_receipt
      assert paid.reference == other_hash
      assert submit_challenge_conn(config, challenge, second.payload).assigns.mpp_receipt == paid
      assert submit_challenge!(config, challenge, first.payload)["detail"] =~ "already used"
      assert submit_challenge!(config, challenge, second.payload)["detail"] =~ "already used"
      refute_received {:write_with_ttl, _key, _opts}
    end

    test "a legacy recovery record never supplies a payer from the credential source" do
      config = recovery_config()
      {_challenge, credential} = hash_payment(config)
      credential = %{credential | source: "did:pkh:eip155:42431:" <> @recipient}
      conn = Plug.Test.conn(:get, "/api/data")
      [entry] = config.method_entries
      replay = Tempo.PaymentReplay.prepare(entry, credential, conn)
      receipt = Receipt.new(method: "tempo", reference: @tx_hash)
      :ok = TempoMemoryStore.put(replay.receipt_key, {replay.request, receipt})

      recovered =
        conn
        |> Plug.Conn.put_req_header("authorization", Headers.format_credential(credential))
        |> PaymentPlug.call(config)

      assert recovered.assigns.mpp_receipt == receipt
      refute Map.has_key?(recovered.assigns, :mpp_payer)
    end

    test "a backend retaining a settled record past expiry plus five minutes cannot recover it" do
      config = recovery_config()
      {challenge, credential} = hash_payment(%{config | expires_in: -301})
      conn = Plug.Test.conn(:get, "/api/data")
      [entry] = config.method_entries
      replay = Tempo.PaymentReplay.prepare(entry, credential, conn)
      {:ok, expiry, _offset} = DateTime.from_iso8601(challenge.expires)
      assert DateTime.diff(replay.expires, expiry, :millisecond) == 300_000

      receipt = Receipt.new(method: "tempo", reference: @tx_hash)
      :ok = TempoMemoryStore.put(replay.receipt_key, {replay.request, receipt})
      assert submit_challenge!(config, challenge, credential.payload)["type"] =~ "payment-expired"
    end

    test "after expiry a failed resource check leaves the one recovery available" do
      config = recovery_config(expires_in: 1)
      {_challenge, credential} = hash_payment(config)
      submit = fn config -> submit_challenge_conn(config, credential.challenge, credential.payload) end
      receipt = submit.(config).assigns.mpp_receipt
      {:ok, at, _offset} = DateTime.from_iso8601(credential.challenge.expires)
      Process.sleep(max(0, DateTime.diff(at, DateTime.utc_now(), :millisecond) + 1))

      assert submit.(%{config | resource_check: fn _ -> :not_found end}).status == 404
      assert submit.(config).assigns.mpp_receipt == receipt
      last = submit.(config)
      assert last.status == 402
      assert Jason.decode!(last.resp_body)["type"] =~ "payment-expired"
    end

    test "expired settlement without a cached receipt fails expired and store faults never fail settlement" do
      config = recovery_config()
      {_challenge, credential} = hash_payment(config)
      conn = Plug.Test.conn(:get, "/api/data")
      [entry] = config.method_entries
      replay = Tempo.PaymentReplay.prepare(entry, credential, conn)

      assert {:error, %MPP.Errors{type: type}} =
               Tempo.PaymentReplay.settle(replay, :expired, fn -> flunk("must not verify expired") end)

      assert type =~ "payment-expired"

      defmodule RaisingStore do
        @moduledoc false
        def get(_key), do: raise("boom")
        def put(_key, _value), do: exit(:store_down)
        def check_and_mark(_key, _value), do: :ok
      end

      failing = %{replay | store: RaisingStore}
      receipt = Receipt.new(method: "tempo", reference: @tx_hash)

      assert {:ok, ^receipt, @recipient} =
               Tempo.PaymentReplay.settle(failing, :current, fn -> {:ok, receipt, @recipient} end)
    end
  end

  defp recovery_config(opts \\ []) do
    init_tempo_config(Keyword.put(opts, :method_config, %{"store" => TempoMemoryStore}))
  end

  defp hash_payment(config) do
    challenge = request_challenge!(config)
    stub_receipt(success_receipt(logs: [transfer_with_memo_log(memo: bound_memo(challenge))]))
    {challenge, %Credential{challenge: challenge, payload: %{"type" => "hash", "hash" => @tx_hash}}}
  end

  # --- Config builders ---

  defp init_tempo_config_with_store(extra \\ %{}) do
    start_supervised!(TempoMemoryStore)

    init_tempo_config(method_config: Map.merge(%{"store" => TempoMemoryStore}, extra))
  end

  # Challenge-bound attribution memo (tag || version || realm fingerprint ||
  # zero client fingerprint || challenge-id nonce). Matches `MPP.Methods.Tempo`.
  defp bound_memo(challenge) do
    tag = binary_part(Onchain.Hash.keccak("mpp"), 0, 4)
    server = binary_part(Onchain.Hash.keccak(challenge.realm), 0, 10)
    client = <<0::80>>
    nonce = binary_part(Onchain.Hash.keccak(challenge.id), 0, 7)

    "0x" <> Base.encode16(tag <> <<1>> <> server <> client <> nonce, case: :lower)
  end

  defp init_tempo_config(overrides) do
    extra_method_config = Keyword.get(overrides, :method_config, %{})

    method_config =
      Map.merge(
        %{"rpc_url" => @rpc_url, "chain_id" => @chain_id, "req_options" => [plug: {Req.Test, TempoFullFlow}]},
        extra_method_config
      )

    PaymentPlug.init(
      secret_key: @hmac_secret,
      realm: @realm,
      method: Tempo,
      amount: Keyword.get(overrides, :amount, @amount),
      digest: Keyword.get(overrides, :digest),
      expires_in: Keyword.get(overrides, :expires_in, 300),
      resource_check: Keyword.get(overrides, :resource_check),
      currency: Keyword.get(overrides, :currency, @token_address),
      recipient: Keyword.get(overrides, :recipient, @recipient),
      method_config: method_config
    )
  end

  defp fee_payer_config do
    [
      method_config: %{
        "fee_payer" => true,
        "fee_payer_private_key" => @fee_payer_private_key,
        "fee_token" => @token_address,
        "store" => MPP.Tempo.ConCacheStore
      }
    ]
  end

  # --- Plug flow helpers ---

  # Sends a bare GET through the Plug, asserts 402, parses challenge.
  defp request_challenge!(config) do
    conn =
      :get
      |> Plug.Test.conn("/api/data")
      |> PaymentPlug.call(config)

    assert conn.status == 402
    assert [challenge_header] = Plug.Conn.get_resp_header(conn, "www-authenticate")
    assert {:ok, challenge} = Headers.parse_challenge(challenge_header)
    challenge
  end

  # Gets fresh challenge, builds credential, submits. Asserts 402, returns decoded error body.
  defp submit_credential!(config, payload) do
    challenge = request_challenge!(config)

    credential = %Credential{challenge: challenge, payload: payload}
    auth_header = Headers.format_credential(credential)

    conn =
      :get
      |> Plug.Test.conn("/api/data")
      |> Plug.Conn.put_req_header("authorization", auth_header)
      |> PaymentPlug.call(config)

    assert conn.status == 402, "Expected 402, got #{conn.status || "nil (pass-through)"}"
    Jason.decode!(conn.resp_body)
  end

  defp submit_challenge!(config, challenge, payload) do
    conn = submit_challenge_conn(config, challenge, payload)
    assert conn.status == 402, "Expected 402, got #{conn.status || "nil (pass-through)"}"
    Jason.decode!(conn.resp_body)
  end

  defp submit_challenge_expect_success!(config, challenge, payload) do
    conn = submit_challenge_conn(config, challenge, payload)

    assert conn.status == nil,
           "Expected pass-through, got #{conn.status}: #{conn.resp_body}"

    conn
  end

  defp submit_challenge_conn(config, challenge, payload) do
    credential = %Credential{challenge: challenge, payload: payload}
    auth_header = Headers.format_credential(credential)

    :get
    |> Plug.Test.conn("/api/data")
    |> Plug.Conn.put_req_header("authorization", auth_header)
    |> PaymentPlug.call(config)
  end

  # --- Stub helpers ---

  # Stubs eth_getTransactionReceipt to return the given receipt.
  defp stub_receipt(receipt) do
    Req.Test.stub(TempoFullFlow, fn conn ->
      Req.Test.json(conn, %{"jsonrpc" => "2.0", "result" => receipt, "id" => 1})
    end)
  end

  # Stubs the confirmation flow: pre-broadcast eth_simulateV1 succeeds, then
  # eth_sendRawTransactionSync returns the given receipt. Dispatches by method.
  defp stub_broadcast_and_receipt(receipt) do
    Req.Test.stub(TempoFullFlow, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      request = Jason.decode!(body)

      case request["method"] do
        # Asked before the send: the chain does not hold the transaction yet.
        "eth_getTransactionReceipt" ->
          Req.Test.json(conn, %{"jsonrpc" => "2.0", "result" => nil, "id" => 1})

        "eth_simulateV1" ->
          Req.Test.json(conn, simulate_success_body())

        "eth_sendRawTransactionSync" ->
          [raw] = request["params"]
          hash = keccak256_hex(raw)
          logs = Enum.map(receipt["logs"], &Map.put(&1, "transactionHash", hash))
          receipt = %{receipt | "transactionHash" => hash, "logs" => logs}
          Req.Test.json(conn, %{"jsonrpc" => "2.0", "result" => receipt, "id" => 1})

        # The sponsored simulation of a fee-payer transaction.
        "eth_call" ->
          Req.Test.json(conn, %{"jsonrpc" => "2.0", "result" => "0x", "id" => 1})

        _other ->
          Req.Test.json(conn, %{"jsonrpc" => "2.0", "result" => nil, "id" => 1})
      end
    end)
  end

  # eth_simulateV1 success response body: one block, one call with status 0x1.
  defp simulate_success_body do
    %{"jsonrpc" => "2.0", "result" => [%{"calls" => [%{"status" => "0x1"}]}], "id" => 1}
  end

  # --- Receipt/log builders ---

  # Builds a successful receipt with a matching Transfer log.
  defp success_receipt(opts \\ []) do
    amount = Keyword.get(opts, :amount, 1_000_000)
    to = Keyword.get(opts, :to, @recipient)
    token = Keyword.get(opts, :token, @token_address)

    default_logs = [transfer_log(amount: amount, to: to, token: token)]
    logs = Keyword.get(opts, :logs, default_logs)

    %{
      "status" => "0x1",
      "transactionHash" => @tx_hash,
      "blockNumber" => "0x1a",
      "blockHash" => "0x" <> String.duplicate("00", 32),
      "logs" => logs
    }
  end

  # Builds a raw ERC-20 Transfer log entry.
  defp transfer_log(opts) do
    amount = Keyword.get(opts, :amount, 1_000_000)
    from = Keyword.get(opts, :from, "0x" <> String.duplicate("00", 20))
    to = Keyword.get(opts, :to, @recipient)
    token = Keyword.get(opts, :token, @token_address)

    from_padded = "0x" <> String.pad_leading(strip_0x(from), 64, "0")
    to_padded = "0x" <> String.pad_leading(strip_0x(to), 64, "0")
    data = "0x" <> String.pad_leading(Integer.to_string(amount, 16), 64, "0")

    %{
      "address" => token,
      "topics" => [@transfer_topic, from_padded, to_padded],
      "data" => data,
      "blockNumber" => "0x1a",
      "transactionHash" => @tx_hash,
      "logIndex" => "0x0"
    }
  end

  # Builds a raw TIP-20 TransferWithMemo log entry matching real Moderato format.
  # The memo is indexed, so it appears in topics[3]; data contains only the amount.
  defp transfer_with_memo_log(opts) do
    amount = Keyword.get(opts, :amount, 1_000_000)
    from = Keyword.get(opts, :from, "0x" <> String.duplicate("00", 20))
    to = Keyword.get(opts, :to, @recipient)
    token = Keyword.get(opts, :token, @token_address)
    memo = Keyword.get(opts, :memo, @test_memo)

    from_padded = "0x" <> String.pad_leading(strip_0x(from), 64, "0")
    to_padded = "0x" <> String.pad_leading(strip_0x(to), 64, "0")

    memo_topic = "0x" <> String.pad_leading(strip_0x(memo), 64, "0")
    amount_hex = String.pad_leading(Integer.to_string(amount, 16), 64, "0")
    data = "0x" <> amount_hex

    %{
      "address" => token,
      "topics" => [@transfer_with_memo_topic, from_padded, to_padded, memo_topic],
      "data" => data,
      "blockNumber" => "0x1a",
      "transactionHash" => @tx_hash,
      "logIndex" => "0x0"
    }
  end

  # --- Transaction builders ---
end
