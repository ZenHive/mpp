defmodule MPP.Methods.TempoIntegrationTest do
  @moduledoc """
  Integration tests for the Tempo payment method against Tempo's Moderato testnet.

  Tests both credential types:

    * `type="hash"` — Client broadcasts a TIP-20 transfer, sends the tx hash as credential.
      Server fetches receipt via RPC and verifies Transfer events.

    * `type="transaction"` — Client builds and signs a 0x76 Tempo Transaction, sends the
      raw signed bytes as credential. Server deserializes, verifies payment call, broadcasts
      via `eth_sendRawTransactionSync`, and verifies the receipt.

  Run with: `mix test test/mpp/methods/tempo_integration_test.exs --include integration`
  """

  use ExUnit.Case, async: false

  alias MPP.Client.Providers.Tempo, as: TempoProvider
  alias MPP.Credential
  alias MPP.Headers
  alias MPP.Intents.Charge
  alias MPP.Methods.Tempo
  alias MPP.Methods.Tempo.Proof
  alias MPP.Receipt
  alias MPP.Tempo.ConCacheStore
  alias MPP.Test.FaucetWallet
  alias MPP.Test.SubscriptionHelpers
  alias MPP.Test.TempoAccessKey
  alias MPP.Test.TempoMemoryStore
  alias MPP.Test.TempoTestHelpers
  alias Onchain.Signer.Secp256k1
  alias Onchain.Tempo.Transaction
  alias Onchain.Tempo.Transaction.Builder, as: TempoTxBuilder

  @moduletag :integration

  # --- Testnet constants ---
  @default_rpc_url "https://rpc.moderato.tempo.xyz"
  @default_hosted_fee_payer_url "https://sponsor.moderato.tempo.xyz"
  @chain_id 42_431
  @path_usd "0x20c0000000000000000000000000000000000000"
  # OpenUSD (OUSD), refs/mpp-rs/src/protocol/methods/tempo/mod.rs:183.
  @open_usd "0x20c0000000000000000000006a37DA5C996874BE"

  # Deterministic testnet-only recipient key (no value on mainnet) — used only
  # to derive a stable recipient address. Sender and fee-payer wallets are
  # minted fresh per test via `MPP.Test.FaucetWallet.tempo!/1`.
  #
  # NOT an Anvil/Hardhat well-known key: Moderato blocklists the standard test
  # EOAs (e.g. Anvil acct #1, 0x70997970…), redirecting TIP-20 transfers to a
  # block sentinel (0xB10C…0000) so no Transfer event reaches the intended
  # recipient — which silently fails every `find_matching_transfer` assertion.
  # This key derives to 0x19E7E376…, a plain address transfers land on cleanly.
  @recipient_key "0x1111111111111111111111111111111111111111111111111111111111111111"

  # 1 pathUSD (6 decimals)
  @transfer_amount 1_000_000
  @test_memo "0x" <> String.duplicate("ab", 32)
  @attribution_memo_version 1
  @attribution_server_fingerprint_length 10
  @attribution_client_fingerprint_length 10
  @attribution_nonce_length 7

  # Plug config
  @hmac_secret "test-hmac-secret-for-tempo-integration"
  @realm "tempo-integration-test.example.com"

  # Polling config for tx confirmation
  @confirmation_poll_interval_ms 2_000
  @confirmation_max_attempts 30
  @sponsor_budget_gas_limit 1_000_000
  @sponsor_budget_max_fee_per_gas 25_000_000_000
  @sponsor_budget_total_fee @sponsor_budget_gas_limit * @sponsor_budget_max_fee_per_gas

  setup_all do
    if !Code.ensure_loaded?(Onchain) do
      flunk("""
      Missing `onchain` dependency!

      Add it to your mix.exs:
        {:onchain, "~> 0.10"}

      Then run: mix deps.get
      """)
    end

    rpc_url = System.get_env("TEMPO_RPC_URL") || @default_rpc_url

    # Recipient is a fixed address (never broadcasts), so we derive once from a
    # known key for stability across tests.
    {:ok, recipient_address} = Onchain.Signer.address_from_key(@recipient_key)

    # Mint a fresh, funded fixture wallet used only to seed the shared
    # `tx_hash` and `memo_tx_hash` fixtures below. Fresh per suite run → nonce
    # starts at 0, no persistent address to collide with other runs.
    fixture_wallet = FaucetWallet.tempo!(rpc_url)

    # Seed tx 1: pathUSD transfer from fixture wallet → recipient (nonce 0).
    # Use the 0x76 Tempo transaction builder (TIP-20 `transfer` call) — the path
    # real MPP clients use, exercised by every transaction-credential test below.
    # `gas_limit` is omitted so the builder auto-estimates each call via
    # `eth_estimateGas` (onchain_tempo ≥ 0.4.0, 1.25× headroom): a cold TIP-20
    # transfer on Moderato costs ~560k–810k (the chain charges a protocol fee on
    # the transfer path), which the old static 500k default OOG-reverted.
    # `broadcast_..._sync!` asserts the receipt status is 0x1, so a revert
    # surfaces loudly here.
    {:ok, seed_tx} =
      TempoTxBuilder.build_signed_transfer(
        private_key: fixture_wallet.private_key,
        token: @path_usd,
        recipient: recipient_address,
        amount: @transfer_amount,
        chain_id: @chain_id,
        rpc_url: rpc_url,
        fee_token: @path_usd,
        nonce: 0
      )

    tx_hash = broadcast_raw_transaction_sync!(seed_tx, rpc_url)

    # Seed tx 2: transferWithMemo from fixture wallet → recipient (nonce 1).
    memo_call =
      TempoTestHelpers.build_call(
        @path_usd,
        TempoTestHelpers.transfer_with_memo_calldata(recipient_address, @transfer_amount, @test_memo)
      )

    {:ok, memo_tx} =
      TempoTxBuilder.build_signed_multicall(
        private_key: fixture_wallet.private_key,
        calls: typed_calls([memo_call]),
        chain_id: @chain_id,
        rpc_url: rpc_url,
        fee_token: @path_usd,
        nonce: 1
      )

    memo_tx_hash = broadcast_raw_transaction_sync!(memo_tx, rpc_url)

    # Build Plug config for 402 handshake tests
    plug_opts = [
      secret_key: @hmac_secret,
      realm: @realm,
      method: Tempo,
      amount: Integer.to_string(@transfer_amount),
      currency: @path_usd,
      recipient: recipient_address,
      method_config: %{
        "rpc_url" => rpc_url,
        "chain_id" => @chain_id,
        "fee_payer" => false
      }
    ]

    config = MPP.Plug.init(plug_opts)

    {:ok, config: config, tx_hash: tx_hash, memo_tx_hash: memo_tx_hash, recipient: recipient_address, rpc_url: rpc_url}
  end

  describe "full 402 handshake" do
    test "built-in provider pays a no-static-memo route with bound attribution", %{
      config: config,
      rpc_url: rpc_url
    } do
      challenge = request_challenge!(config)
      refute get_in(challenge_request(challenge), ["methodDetails", "memo"])
      sender = FaucetWallet.tempo!(rpc_url)

      assert {:ok, credential} =
               TempoProvider.pay(challenge, %{
                 private_key: sender.private_key,
                 rpc_url: rpc_url,
                 expected_chain_id: @chain_id,
                 client_id: "mpp-elixir-integration"
               })

      conn_200 =
        :get
        |> Plug.Test.conn("/api/data")
        |> Plug.Conn.put_req_header("authorization", Headers.format_credential(credential))
        |> MPP.Plug.call(config)

      assert conn_200.status == nil,
             "Attribution-bound provider transaction should pass — got #{inspect(conn_200.resp_body)}"

      assert %Receipt{method: "tempo", status: "success"} = conn_200.assigns[:mpp_receipt]
    end

    test "built-in provider rejects an advertised chain that differs from live Moderato", %{
      config: config,
      rpc_url: rpc_url
    } do
      challenge = config |> request_challenge!() |> put_challenge_chain_id(1)

      assert {:error, {:rpc_chain_id_mismatch, 1, @chain_id}} =
               TempoProvider.pay(challenge, %{
                 private_key: @recipient_key,
                 rpc_url: rpc_url
               })
    end

    test "happy path: 402 → hash credential → receipt", %{
      config: config,
      recipient: recipient_address,
      rpc_url: rpc_url
    } do
      # Step 1: Request without credentials → 402 with challenge
      challenge = request_challenge!(config)
      assert challenge.method == "tempo"
      assert challenge.intent == "charge"
      assert challenge.realm == @realm

      sender = FaucetWallet.tempo!(rpc_url)
      tx_hash = broadcast_bound_transfer!(sender, recipient_address, @transfer_amount, rpc_url, challenge)

      # Step 2: Build credential with tx hash + echoed challenge
      credential = %Credential{
        challenge: challenge,
        payload: %{"type" => "hash", "hash" => tx_hash}
      }

      auth_header = Headers.format_credential(credential)

      # Step 3: Retry with credential → success with receipt
      conn_200 =
        :get
        |> Plug.Test.conn("/api/data")
        |> Plug.Conn.put_req_header("authorization", auth_header)
        |> MPP.Plug.call(config)

      assert conn_200.status == nil, "Plug should pass through (not send response) on valid credential"
      assert %Receipt{} = conn_200.assigns[:mpp_receipt]

      receipt = conn_200.assigns[:mpp_receipt]
      assert receipt.status == "success"
      assert receipt.method == "tempo"
      assert receipt.reference == tx_hash
      assert receipt.timestamp

      # Verify Payment-Receipt header is set
      conn_200 = Plug.Conn.send_resp(conn_200, 200, "ok")
      assert [receipt_header] = Plug.Conn.get_resp_header(conn_200, "payment-receipt")
      assert {:ok, parsed_receipt} = Headers.parse_receipt(receipt_header)
      assert parsed_receipt.reference == receipt.reference
    end
  end

  describe "dedup store" do
    test "hash credential recovers the stored receipt once", %{
      config: config,
      recipient: recipient_address,
      rpc_url: rpc_url
    } do
      # Start an in-memory store and inject it into the config's method_config
      start_supervised!(TempoMemoryStore)

      [entry] = config.method_entries
      updated_entry = %{entry | method_config: Map.put(entry.method_config, "store", TempoMemoryStore)}
      config_with_store = %{config | method_entries: [updated_entry]}

      # First request: 402 → credential → success
      challenge1 = request_challenge!(config_with_store)
      sender1 = FaucetWallet.tempo!(rpc_url)
      tx_hash = broadcast_bound_transfer!(sender1, recipient_address, @transfer_amount, rpc_url, challenge1)

      credential1 = %Credential{
        challenge: challenge1,
        payload: %{"type" => "hash", "hash" => tx_hash}
      }

      conn1 =
        :get
        |> Plug.Test.conn("/api/data")
        |> Plug.Conn.put_req_header("authorization", Headers.format_credential(credential1))
        |> MPP.Plug.call(config_with_store)

      assert conn1.status == nil, "First request should pass through"
      assert %Receipt{} = conn1.assigns[:mpp_receipt]

      credential2 = %Credential{
        challenge: challenge1,
        payload: %{"type" => "hash", "hash" => tx_hash}
      }

      conn2 =
        :get
        |> Plug.Test.conn("/api/data")
        |> Plug.Conn.put_req_header("authorization", Headers.format_credential(credential2))
        |> MPP.Plug.call(config_with_store)

      assert conn2.assigns[:mpp_receipt] == conn1.assigns[:mpp_receipt]
      body = submit_credential!(config_with_store, challenge1, credential2.payload)
      assert body["type"] =~ "invalid-challenge"
      assert body["detail"] =~ "already used"

      # Moderato resolves the receipt for an unprefixed / uppercase hash too, so
      # each alternate spelling must hit the same dedup key.
      "0x" <> hex = tx_hash

      for spelling <- [hex, String.upcase(hex), "0x" <> String.upcase(hex)] do
        credential = %Credential{challenge: challenge1, payload: %{"type" => "hash", "hash" => spelling}}

        conn =
          :get
          |> Plug.Test.conn("/api/data")
          |> Plug.Conn.put_req_header("authorization", Headers.format_credential(credential))
          |> MPP.Plug.call(config_with_store)

        assert conn.status == 402, "spelling #{inspect(spelling)} was redeemed twice"
        assert Jason.decode!(conn.resp_body)["detail"] =~ "already used"
      end
    end
  end

  describe "challenge-bound attribution on Moderato" do
    test "rejects a pre-seeded static-memo hash that is not bound to the challenge", %{
      recipient: recipient_address,
      rpc_url: rpc_url,
      memo_tx_hash: memo_tx_hash
    } do
      config = tempo_config(recipient_address, rpc_url, %{})
      body = submit_credential!(config, %{"type" => "hash", "hash" => memo_tx_hash})
      assert body["type"] =~ "verification-failed"
      assert body["detail"] =~ "No matching Transfer"
    end

    test "rejects a plain transfer hash", %{
      recipient: recipient_address,
      rpc_url: rpc_url,
      tx_hash: tx_hash
    } do
      config = tempo_config(recipient_address, rpc_url, %{})
      body = submit_credential!(config, %{"type" => "hash", "hash" => tx_hash})
      assert body["type"] =~ "verification-failed"
      assert body["detail"] =~ "No matching Transfer"
    end
  end

  describe "presenter binding (hash credential path)" do
    test "full handshake: sender-signed presenter binding succeeds and is advertised", %{
      recipient: recipient_address,
      rpc_url: rpc_url
    } do
      start_supervised!(TempoMemoryStore)

      config =
        tempo_config(recipient_address, rpc_url, %{
          "store" => TempoMemoryStore,
          "require_presenter_binding" => true
        })

      challenge = request_challenge!(config)

      # The requirement is advertised in the challenge's method details.
      assert {:ok, request_json} = Base.url_decode64(challenge.request, padding: false)
      assert {:ok, request_map} = Jason.decode(request_json)
      assert request_map["methodDetails"]["presenterBinding"] == true

      sender = FaucetWallet.tempo!(rpc_url)
      tx_hash = broadcast_bound_transfer!(sender, recipient_address, @transfer_amount, rpc_url, challenge)

      digest =
        Proof.hash(%{
          account: sender.address_hex,
          chain_id: @chain_id,
          challenge_id: challenge.id,
          realm: @realm
        })

      presenter_signature = sign_proof_payload!(digest, sender.private_key, sender.address_hex)

      credential = %Credential{
        challenge: challenge,
        source: "did:pkh:eip155:#{@chain_id}:#{sender.address_hex}",
        payload: %{"type" => "hash", "hash" => tx_hash, "presenterSignature" => presenter_signature}
      }

      conn =
        :get
        |> Plug.Test.conn("/api/data")
        |> Plug.Conn.put_req_header("authorization", Headers.format_credential(credential))
        |> MPP.Plug.call(config)

      assert conn.status == nil, "Plug should pass through on presenter-bound hash credential"
      assert %Receipt{} = receipt = conn.assigns[:mpp_receipt]
      assert receipt.reference == tx_hash
    end

    test "regression (GHSA-34g7-vx6g-82mq residual): third party cannot claim an observed transfer", %{
      recipient: recipient_address,
      rpc_url: rpc_url,
      memo_tx_hash: memo_tx_hash
    } do
      # An attacker who merely observed the suite's fixture transfer (a static
      # memo, sent by the fixture wallet) cannot claim it against their own
      # challenge: presenter binding requires their signature to match the
      # transfer sender, and the memo is not bound to this challenge.
      start_supervised!(TempoMemoryStore)

      config =
        tempo_config(recipient_address, rpc_url, %{
          "store" => TempoMemoryStore,
          "require_presenter_binding" => true
        })

      challenge = request_challenge!(config)
      attacker = FaucetWallet.tempo!(rpc_url)

      digest =
        Proof.hash(%{
          account: attacker.address_hex,
          chain_id: @chain_id,
          challenge_id: challenge.id,
          realm: @realm
        })

      presenter_signature = sign_proof_payload!(digest, attacker.private_key, attacker.address_hex)

      credential = %Credential{
        challenge: challenge,
        source: "did:pkh:eip155:#{@chain_id}:#{attacker.address_hex}",
        payload: %{"type" => "hash", "hash" => memo_tx_hash, "presenterSignature" => presenter_signature}
      }

      conn =
        :get
        |> Plug.Test.conn("/api/data")
        |> Plug.Conn.put_req_header("authorization", Headers.format_credential(credential))
        |> MPP.Plug.call(config)

      assert conn.status == 402
      body = Jason.decode!(conn.resp_body)
      assert body["type"] =~ "verification-failed"
      assert body["detail"] =~ "No matching Transfer"
    end

    test "rejects a hash credential without presenterSignature when binding is required", %{
      recipient: recipient_address,
      rpc_url: rpc_url,
      memo_tx_hash: memo_tx_hash
    } do
      start_supervised!(TempoMemoryStore)

      config =
        tempo_config(recipient_address, rpc_url, %{
          "store" => TempoMemoryStore,
          "require_presenter_binding" => true
        })

      body = submit_credential!(config, %{"type" => "hash", "hash" => memo_tx_hash})
      assert body["type"] =~ "invalid-payload"
      assert body["detail"] =~ "Presenter binding is required"
    end
  end

  describe "transferWithMemo transaction credential path" do
    test "happy path: 402 -> signed challenge-bound transferWithMemo -> server broadcasts -> receipt", %{
      recipient: recipient_address,
      rpc_url: rpc_url
    } do
      sender = FaucetWallet.tempo!(rpc_url)
      start_supervised!(TempoMemoryStore)

      config = tempo_config(recipient_address, rpc_url, %{"store" => TempoMemoryStore})
      challenge = request_challenge!(config)

      {:ok, signed_tx} = build_bound_signed_tx(sender, recipient_address, @transfer_amount, rpc_url, challenge)

      credential = %Credential{
        challenge: challenge,
        payload: %{"type" => "transaction", "signature" => signed_tx}
      }

      conn =
        :get
        |> Plug.Test.conn("/api/data")
        |> Plug.Conn.put_req_header("authorization", Headers.format_credential(credential))
        |> MPP.Plug.call(config)

      assert conn.status == nil, "Plug should pass through on valid memo transaction credential"
      assert %Receipt{} = receipt = conn.assigns[:mpp_receipt]
      assert receipt.status == "success"
      assert receipt.method == "tempo"
      assert String.starts_with?(receipt.reference, "0x")
    end
  end

  describe "memo rules of the charge draft on Moderato" do
    test "an unsponsored pull payment requires the challenge memo", %{
      recipient: recipient_address,
      rpc_url: rpc_url
    } do
      sender = FaucetWallet.tempo!(rpc_url)
      start_supervised!(TempoMemoryStore)
      config = tempo_config(recipient_address, rpc_url, %{"store" => TempoMemoryStore})
      challenge = request_challenge!(config)

      {:ok, signed_tx} =
        TempoTxBuilder.build_signed_transfer(
          private_key: sender.private_key,
          token: @path_usd,
          recipient: recipient_address,
          amount: @transfer_amount,
          chain_id: @chain_id,
          rpc_url: rpc_url,
          fee_token: @path_usd,
          nonce: 0
        )

      payload = %{"type" => "transaction", "signature" => signed_tx}
      body = submit_credential!(config, challenge, payload)
      assert body["type"] =~ "verification-failed"
      assert body["detail"] == "Payment memo is not bound to this challenge"
      assert :not_found = TempoMemoryStore.get("mpp:charge:" <> TempoTestHelpers.keccak256_hex(signed_tx))
    end

    test "the built-in provider sends exactly methodDetails.memo, and Moderato emits it", %{
      config: config,
      recipient: recipient_address,
      rpc_url: rpc_url
    } do
      sender = FaucetWallet.tempo!(rpc_url)
      memo = "0x" <> Base.encode16(:crypto.strong_rand_bytes(32), case: :lower)

      request = config |> request_challenge!() |> challenge_request() |> put_in(["methodDetails", "memo"], memo)
      challenge = %{request_challenge!(config) | request: request |> Jason.encode!() |> Base.url_encode64(padding: false)}

      assert {:ok, credential} =
               TempoProvider.pay(challenge, %{
                 private_key: sender.private_key,
                 rpc_url: rpc_url,
                 expected_chain_id: @chain_id
               })

      tx_hash = broadcast_raw_transaction_sync!(credential.payload["signature"], rpc_url)
      assert [memo] == logged_memos!(tx_hash, recipient_address, rpc_url)
    end
  end

  describe "challenge details" do
    test "challenge contains Tempo method details", %{config: config} do
      challenge = request_challenge!(config)
      assert challenge.method == "tempo"

      # Method details are embedded in the base64url-encoded request field
      assert {:ok, request_json} = Base.url_decode64(challenge.request, padding: false)
      assert {:ok, request_map} = Jason.decode(request_json)

      assert request_map["methodDetails"]["chainId"] == @chain_id
      assert request_map["methodDetails"]["feePayer"] == false
    end
  end

  describe "error cases" do
    test "rejects valid tx hash when challenge amount does not match on-chain transfer", %{
      tx_hash: tx_hash,
      recipient: recipient_address
    } do
      wrong_config =
        MPP.Plug.init(
          secret_key: @hmac_secret,
          realm: @realm,
          method: Tempo,
          amount: Integer.to_string(@transfer_amount + 1),
          currency: @path_usd,
          recipient: recipient_address,
          method_config: %{
            "rpc_url" => System.get_env("TEMPO_RPC_URL") || @default_rpc_url,
            "chain_id" => @chain_id,
            "fee_payer" => false
          }
        )

      body = submit_credential!(wrong_config, %{"type" => "hash", "hash" => tx_hash})
      assert body["type"] =~ "verification-failed"
      assert body["detail"] =~ "No matching Transfer"
    end

    # An unmined hash is retryable (mpp-rs `VerificationError::pending`), so it
    # is not answered with a fresh challenge.
    test "reports a non-existent transaction hash as an internal payment error", %{config: config} do
      fake_hash = "0x" <> String.duplicate("ab", 32)
      conn = submit_credential_conn(config, request_challenge!(config), %{"type" => "hash", "hash" => fake_hash})
      assert conn.status == 500
      assert Jason.decode!(conn.resp_body)["type"] =~ "internal-payment-error"
    end

    test "rejects malformed hash", %{config: config} do
      body = submit_credential!(config, %{"type" => "hash", "hash" => "not-a-hash"})
      assert body["type"] =~ "invalid-payload"
    end

    test "rejects credential with missing type field", %{config: config} do
      body = submit_credential!(config, %{})
      assert body["type"] =~ "invalid-payload"
    end

    test "rejects malformed transaction credential", %{config: config} do
      body = submit_credential!(config, %{"type" => "transaction", "signature" => "0xdead"})
      assert body["type"] =~ "verification-failed"
      assert body["detail"] =~ "Not a Tempo transaction"
    end

    test "error responses follow RFC 9457 Problem Details structure", %{config: config} do
      body = submit_credential!(config, %{"type" => "hash", "hash" => "not-a-hash"})

      # RFC 9457 requires type (URI), title, status, detail
      assert body["type"] == "https://paymentauth.org/problems/invalid-payload"
      assert is_binary(body["title"])
      assert body["status"] == 402
      assert is_binary(body["detail"])
    end
  end

  describe "optimistic broadcast (wait_for_confirmation: false)" do
    test "happy path: simulation passes, async broadcast returns optimistic receipt", %{
      recipient: recipient_address,
      rpc_url: rpc_url
    } do
      sender = FaucetWallet.tempo!(rpc_url)
      # Build optimistic config — same as standard but with wait_for_confirmation: false
      optimistic_config =
        MPP.Plug.init(
          secret_key: @hmac_secret,
          realm: @realm,
          method: Tempo,
          amount: Integer.to_string(@transfer_amount),
          currency: @path_usd,
          recipient: recipient_address,
          method_config: %{
            "rpc_url" => rpc_url,
            "chain_id" => @chain_id,
            "fee_payer" => false,
            "wait_for_confirmation" => false
          }
        )

      # Get challenge and submit credential
      challenge = request_challenge!(optimistic_config)
      assert challenge.method == "tempo"

      {:ok, signed_tx} = build_bound_signed_tx(sender, recipient_address, @transfer_amount, rpc_url, challenge)

      credential = %Credential{
        challenge: challenge,
        payload: %{"type" => "transaction", "signature" => signed_tx}
      }

      auth_header = Headers.format_credential(credential)

      conn =
        :get
        |> Plug.Test.conn("/api/data")
        |> Plug.Conn.put_req_header("authorization", auth_header)
        |> MPP.Plug.call(optimistic_config)

      # Should succeed with an optimistic receipt
      assert conn.status == nil, "Plug should pass through on valid optimistic credential"
      assert %Receipt{} = receipt = conn.assigns[:mpp_receipt]
      assert receipt.status == "success"
      assert receipt.method == "tempo"
      assert is_binary(receipt.reference)
      assert String.starts_with?(receipt.reference, "0x")

      # Verify Payment-Receipt header is set
      conn = Plug.Conn.send_resp(conn, 200, "ok")
      assert [receipt_header] = Plug.Conn.get_resp_header(conn, "payment-receipt")
      assert {:ok, parsed_receipt} = Headers.parse_receipt(receipt_header)
      assert parsed_receipt.reference == receipt.reference

      # The real proof: the returned tx hash should eventually confirm on-chain.
      # Poll until the tx lands in a block — this proves the optimistic broadcast
      # actually submitted a valid transaction, not just returned a fake hash.
      rpc_opts = [rpc_url: rpc_url]
      on_chain_receipt = wait_for_receipt!(receipt.reference, rpc_opts)
      assert on_chain_receipt.status == 1, "Optimistically broadcast tx should confirm on-chain"
    end

    test "simulation catches revert before broadcasting", %{
      recipient: recipient_address,
      rpc_url: rpc_url
    } do
      sender = FaucetWallet.tempo!(rpc_url)
      # Use an absurdly large amount that the sender cannot cover.
      # The eth_simulateV1 pre-broadcast simulation should detect the revert and
      # return verification-failed WITHOUT broadcasting.
      impossible_amount = 999_999_999_999_999

      optimistic_config =
        MPP.Plug.init(
          secret_key: @hmac_secret,
          realm: @realm,
          method: Tempo,
          amount: Integer.to_string(impossible_amount),
          currency: @path_usd,
          recipient: recipient_address,
          method_config: %{
            "rpc_url" => rpc_url,
            "chain_id" => @chain_id,
            "fee_payer" => false,
            "wait_for_confirmation" => false
          }
        )

      challenge = request_challenge!(optimistic_config)

      # Build a tx with the impossible amount — it will pass local parsing
      # (find_payment_call matches) but should fail simulation on Moderato.
      {:ok, signed_tx} =
        build_bound_signed_tx(sender, recipient_address, impossible_amount, rpc_url, challenge, gas_limit: 100_000)

      body = submit_credential!(optimistic_config, challenge, %{"type" => "transaction", "signature" => signed_tx})
      assert body["type"] =~ "verification-failed"

      detail = body["detail"]

      assert detail =~ "Pre-broadcast simulation rejected" or detail =~ "Pre-broadcast simulation failed",
             "Expected pre-broadcast simulation to reject the transaction, got: #{inspect(detail)}"
    end

    test "multicall: full transaction is simulated before broadcast", %{
      recipient: recipient_address,
      rpc_url: rpc_url
    } do
      sender = FaucetWallet.tempo!(rpc_url)
      impossible_amount = 999_999_999_999_999

      optimistic_config =
        tempo_config(
          recipient_address,
          rpc_url,
          %{"wait_for_confirmation" => false},
          impossible_amount
        )

      challenge = request_challenge!(optimistic_config)
      memo = attribution_memo(challenge)

      harmless_call =
        TempoTestHelpers.build_call(
          @path_usd,
          TempoTestHelpers.transfer_calldata(recipient_address, 1)
        )

      payment_call =
        TempoTestHelpers.build_call(
          @path_usd,
          TempoTestHelpers.transfer_with_memo_calldata(recipient_address, impossible_amount, memo)
        )

      {:ok, signed_tx} =
        TempoTxBuilder.build_signed_multicall(
          private_key: sender.private_key,
          calls: typed_calls([harmless_call, payment_call]),
          chain_id: @chain_id,
          rpc_url: rpc_url,
          fee_token: @path_usd,
          # Pin gas_limit — the payment call is deliberately unaffordable, so
          # auto-estimation (eth_estimateGas) would revert at build time before
          # the tx reaches the simulation step under test. See sibling test above.
          gas_limit: 100_000,
          nonce: 0
        )

      body = submit_credential!(optimistic_config, challenge, %{"type" => "transaction", "signature" => signed_tx})
      assert body["type"] =~ "verification-failed"

      detail = body["detail"]

      assert detail =~ "Pre-broadcast simulation rejected" or detail =~ "Pre-broadcast simulation failed",
             "Expected pre-broadcast simulation to reject the transaction, got: #{inspect(detail)}"
    end
  end

  describe "transaction credential path" do
    test "happy path: 402 → signed tx credential → server broadcasts → receipt", %{
      config: config,
      recipient: recipient_address,
      rpc_url: rpc_url
    } do
      sender = FaucetWallet.tempo!(rpc_url)
      # Step 1: Get a 402 challenge
      challenge = request_challenge!(config)
      assert challenge.method == "tempo"

      # Build and sign a 0x76 Tempo Transaction with a matching TIP-20 transfer.
      {:ok, signed_tx} = build_bound_signed_tx(sender, recipient_address, @transfer_amount, rpc_url, challenge)

      # Step 2: Submit credential with signed transaction
      credential = %Credential{
        challenge: challenge,
        payload: %{"type" => "transaction", "signature" => signed_tx}
      }

      auth_header = Headers.format_credential(credential)

      # Step 3: Server deserializes, verifies call, broadcasts, checks receipt
      conn =
        :get
        |> Plug.Test.conn("/api/data")
        |> Plug.Conn.put_req_header("authorization", auth_header)
        |> MPP.Plug.call(config)

      assert conn.status == nil, "Plug should pass through on valid transaction credential"
      assert %Receipt{} = receipt = conn.assigns[:mpp_receipt]
      assert receipt.status == "success"
      assert receipt.method == "tempo"
      # Reference is the on-chain tx hash from broadcast (not the input hex)
      assert is_binary(receipt.reference)
      assert String.starts_with?(receipt.reference, "0x")
      assert receipt.timestamp

      # Verify Payment-Receipt header
      conn = Plug.Conn.send_resp(conn, 200, "ok")
      assert [receipt_header] = Plug.Conn.get_resp_header(conn, "payment-receipt")
      assert {:ok, parsed_receipt} = Headers.parse_receipt(receipt_header)
      assert parsed_receipt.reference == receipt.reference
    end

    test "rejects transaction with wrong recipient", %{
      config: config,
      rpc_url: rpc_url
    } do
      sender = FaucetWallet.tempo!(rpc_url)
      # Build tx transferring to a different address than the challenge expects
      wrong_recipient = "0x3C44CdDdB6a900fa2b585dd299e03d12FA4293BC"

      {:ok, signed_tx} =
        TempoTxBuilder.build_signed_transfer(
          private_key: sender.private_key,
          token: @path_usd,
          recipient: wrong_recipient,
          amount: @transfer_amount,
          chain_id: @chain_id,
          rpc_url: rpc_url,
          fee_token: @path_usd
        )

      body = submit_credential!(config, %{"type" => "transaction", "signature" => signed_tx})
      assert body["type"] =~ "verification-failed"
      assert body["detail"] =~ "No matching transfer call"
    end

    test "rejects transaction with wrong amount", %{
      config: config,
      recipient: recipient_address,
      rpc_url: rpc_url
    } do
      sender = FaucetWallet.tempo!(rpc_url)
      # Build tx with a different amount than the challenge expects
      wrong_amount = @transfer_amount + 1

      {:ok, signed_tx} =
        TempoTxBuilder.build_signed_transfer(
          private_key: sender.private_key,
          token: @path_usd,
          recipient: recipient_address,
          amount: wrong_amount,
          chain_id: @chain_id,
          rpc_url: rpc_url,
          fee_token: @path_usd
        )

      body = submit_credential!(config, %{"type" => "transaction", "signature" => signed_tx})
      assert body["type"] =~ "verification-failed"
      assert body["detail"] =~ "No matching transfer call"
    end

    test "same signed transaction recovers its receipt once when the store is enabled", %{
      recipient: recipient_address,
      rpc_url: rpc_url
    } do
      sender = FaucetWallet.tempo!(rpc_url)
      start_supervised!(TempoMemoryStore)

      config = tempo_config(recipient_address, rpc_url, %{"store" => TempoMemoryStore})

      challenge = request_challenge!(config)
      {:ok, signed_tx} = build_bound_signed_tx(sender, recipient_address, @transfer_amount, rpc_url, challenge)

      credential = %Credential{
        challenge: challenge,
        payload: %{"type" => "transaction", "signature" => signed_tx}
      }

      conn =
        :get
        |> Plug.Test.conn("/api/data")
        |> Plug.Conn.put_req_header("authorization", Headers.format_credential(credential))
        |> MPP.Plug.call(config)

      assert conn.status == nil, "First transaction submission should pass through"
      assert %Receipt{} = conn.assigns[:mpp_receipt]

      assert submit_credential_conn(config, challenge, credential.payload).assigns[:mpp_receipt] ==
               conn.assigns[:mpp_receipt]

      body = submit_credential!(config, challenge, credential.payload)
      assert body["type"] =~ "invalid-challenge"
      assert body["detail"] =~ "already used"
    end

    test "definitive pre-broadcast RPC failure then successful retry of the same signed tx", %{
      recipient: recipient_address,
      rpc_url: rpc_url
    } do
      sender = FaucetWallet.tempo!(rpc_url)
      start_supervised!(TempoMemoryStore)

      dead_config =
        tempo_config(recipient_address, "http://127.0.0.1:9", %{
          "store" => TempoMemoryStore,
          "req_options" => [retry: false, connect_options: [timeout: 250], receive_timeout: 250]
        })

      live_config = tempo_config(recipient_address, rpc_url, %{"store" => TempoMemoryStore})
      challenge = request_challenge!(live_config)
      {:ok, signed_tx} = build_bound_signed_tx(sender, recipient_address, @transfer_amount, rpc_url, challenge)
      payload = %{"type" => "transaction", "signature" => signed_tx}
      expected_key = "mpp:charge:" <> TempoTestHelpers.keccak256_hex(signed_tx)

      conn = submit_credential_conn(dead_config, challenge, payload)
      assert conn.status == 500
      assert Jason.decode!(conn.resp_body)["type"] =~ "internal-payment-error"
      assert :not_found = TempoMemoryStore.get(expected_key)

      conn = submit_credential_conn(live_config, challenge, payload)

      assert conn.status == nil,
             "Retry after released pre-broadcast failure should pass through, got #{inspect(conn.resp_body)}"

      assert %Receipt{} = conn.assigns[:mpp_receipt]
      assert {:ok, _} = TempoMemoryStore.get(expected_key)
    end

    # Task 162: the server's own send of an already-included transaction gets
    # "nonce too low" (regular nonce) or "expiring nonce transaction already
    # included" (expiring nonce) from Moderato, and settles by its receipt.
    for {label, nonce_opts} <- [
          {"regular", Macro.escape([])},
          {"expiring",
           quote(
             do: [
               nonce_key: TempoTestHelpers.expiring_nonce_key_int(),
               valid_before: TempoTestHelpers.future_valid_before()
             ]
           )}
        ] do
      test "a transaction already included before the server sends it is a replay, and pays by its hash (#{label} nonce)",
           %{
             recipient: recipient_address,
             rpc_url: rpc_url
           } do
        sender = FaucetWallet.tempo!(rpc_url)
        start_supervised!(TempoMemoryStore)

        config = tempo_config(recipient_address, rpc_url, %{"store" => TempoMemoryStore})
        challenge = request_challenge!(config)

        {:ok, signed_tx} =
          build_bound_signed_tx(sender, recipient_address, @transfer_amount, rpc_url, challenge, unquote(nonce_opts))

        tx_hash = broadcast_raw_transaction_sync!(signed_tx, rpc_url)

        # The server did not send it, so the signed transaction is a replayed credential.
        body = submit_credential!(config, challenge, %{"type" => "transaction", "signature" => signed_tx})
        assert body["type"] =~ "invalid-challenge"
        assert body["detail"] =~ "already used"

        # Its transfer carries this challenge's memo, so the client pays with the hash.
        conn = submit_credential_conn(config, challenge, %{"type" => "hash", "hash" => tx_hash})
        assert conn.status == nil, "Expected the bound transfer to pay by hash, got #{inspect(conn.resp_body)}"
        assert %Receipt{reference: ^tx_hash} = conn.assigns[:mpp_receipt]

        payload = Credential.hash_payload(tx_hash)
        assert submit_credential_conn(config, challenge, payload).assigns[:mpp_receipt] == conn.assigns[:mpp_receipt]
        body = submit_credential!(config, challenge, payload)
        assert body["type"] =~ "invalid-challenge"
        assert body["detail"] =~ "already used"
      end
    end

    test "an included transaction whose resend fails simulation is a replay, and pays by its hash", %{
      recipient: recipient_address,
      rpc_url: rpc_url
    } do
      sender = FaucetWallet.tempo!(rpc_url)
      start_supervised!(TempoMemoryStore)

      # More than half the balance: once included, the payer cannot cover it again.
      amount = div(fee_token_balance!(sender.address_hex, rpc_url) * 3, 4)
      config = tempo_config(recipient_address, rpc_url, %{"store" => TempoMemoryStore}, amount)
      challenge = request_challenge!(config)
      {:ok, signed_tx} = build_bound_signed_tx(sender, recipient_address, amount, rpc_url, challenge)
      payload = %{"type" => "transaction", "signature" => signed_tx}
      key = "mpp:charge:" <> TempoTestHelpers.keccak256_hex(signed_tx)

      tx_hash = broadcast_raw_transaction_sync!(signed_tx, rpc_url)
      assert {:ok, {:revert, _detail}} = Onchain.Tempo.RPC.simulate(signed_tx, rpc_url)

      # The store holds no mark for the hash; without a store there is none either.
      for config <- [tempo_config(recipient_address, rpc_url, %{"store" => false}, amount), config] do
        body = submit_credential!(config, challenge, payload)
        assert body["type"] =~ "invalid-challenge"
        assert body["detail"] =~ "already used"
        refute Map.has_key?(body, "fundingUrl")
        assert :not_found = TempoMemoryStore.get(key)
      end

      hash_payload = %{"type" => "hash", "hash" => tx_hash}
      conn = submit_credential_conn(config, challenge, hash_payload)
      assert conn.status == nil, "Expected the bound transfer to pay by hash, got #{inspect(conn.resp_body)}"
      assert %Receipt{reference: ^tx_hash} = conn.assigns[:mpp_receipt]
    end

    test "same signed transaction under two encodings yields one receipt", %{
      recipient: recipient_address,
      rpc_url: rpc_url
    } do
      sender = FaucetWallet.tempo!(rpc_url)
      start_supervised!(TempoMemoryStore)

      config = tempo_config(recipient_address, rpc_url, %{"store" => TempoMemoryStore})
      challenge = request_challenge!(config)
      {:ok, canonical_tx} = build_bound_signed_tx(sender, recipient_address, @transfer_amount, rpc_url, challenge)
      raw_tx = TempoTestHelpers.to_raw_recovery_id(canonical_tx)
      canonical_hash = TempoTestHelpers.keccak256_hex(canonical_tx)

      refute String.downcase(raw_tx) == String.downcase(canonical_tx)
      refute canonical_hash == TempoTestHelpers.keccak256_hex(raw_tx)

      conn = submit_credential_conn(config, challenge, %{"type" => "transaction", "signature" => raw_tx})

      assert conn.status == nil,
             "First encoding should pass through, got #{conn.status}: #{conn.resp_body}"

      assert %Receipt{reference: reference} = conn.assigns[:mpp_receipt]
      assert String.downcase(reference) == canonical_hash

      body = submit_credential!(config, challenge, %{"type" => "transaction", "signature" => canonical_tx})
      assert body["type"] =~ "invalid-challenge"
      assert body["detail"] =~ "already used"

      alternate_tx = TempoTestHelpers.with_alternate_signature_encoding(canonical_tx)
      refute String.downcase(alternate_tx) == String.downcase(canonical_tx)
      refute canonical_hash == TempoTestHelpers.keccak256_hex(alternate_tx)

      alternate_body =
        submit_credential!(config, challenge, %{"type" => "transaction", "signature" => alternate_tx})

      assert alternate_body["type"] =~ "invalid-challenge"
      assert alternate_body["detail"] =~ "already used"
    end

    test "Moderato rejects the alternate signature encoding of a signed transaction", %{
      recipient: recipient_address,
      rpc_url: rpc_url
    } do
      sender = FaucetWallet.tempo!(rpc_url)
      config = tempo_config(recipient_address, rpc_url, %{"store" => false})
      challenge = request_challenge!(config)
      {:ok, canonical_tx} = build_bound_signed_tx(sender, recipient_address, @transfer_amount, rpc_url, challenge)
      alternate_tx = TempoTestHelpers.with_alternate_signature_encoding(canonical_tx)

      refute String.downcase(alternate_tx) == String.downcase(canonical_tx)

      response = post_raw_transaction_sync(alternate_tx, rpc_url)

      assert %{
               "error" => %{"code" => -32_602, "message" => "invalid transaction signature"},
               "id" => 1,
               "jsonrpc" => "2.0"
             } = response
    end
  end

  describe "fee payer co-signing" do
    test "happy path: single transfer with fee payer co-signing", %{
      recipient: recipient_address,
      rpc_url: rpc_url
    } do
      sender = FaucetWallet.tempo!(rpc_url)
      fee_payer_key_hex = fresh_fee_payer_hex!(rpc_url)

      fee_payer_config =
        MPP.Plug.init(
          secret_key: @hmac_secret,
          realm: @realm,
          method: Tempo,
          amount: Integer.to_string(@transfer_amount),
          currency: @path_usd,
          recipient: recipient_address,
          method_config: %{
            "rpc_url" => rpc_url,
            "chain_id" => @chain_id,
            "fee_payer" => true,
            "fee_payer_private_key" => fee_payer_key_hex,
            "fee_token" => @path_usd,
            "store" => ConCacheStore
          }
        )

      # 402 → credential → server co-signs → broadcasts → receipt
      challenge = request_challenge!(fee_payer_config)

      # Build a fee-payer transfer (placeholder sig, empty fee_token, expiring
      # nonce + future valid_before so it satisfies the sponsor policy)
      {:ok, signed_tx} =
        build_bound_fee_payer_tx(sender, recipient_address, @transfer_amount, rpc_url, challenge,
          nonce: 0,
          nonce_key: TempoTestHelpers.expiring_nonce_key_int(),
          valid_before: TempoTestHelpers.future_valid_before()
        )

      credential = %Credential{
        challenge: challenge,
        payload: %{"type" => "transaction", "signature" => signed_tx}
      }

      auth_header = Headers.format_credential(credential)

      conn =
        :get
        |> Plug.Test.conn("/api/data")
        |> Plug.Conn.put_req_header("authorization", auth_header)
        |> MPP.Plug.call(fee_payer_config)

      assert conn.status == nil,
             "Expected plug passthrough, got status #{conn.status}: #{conn.resp_body}"

      assert %Receipt{} = receipt = conn.assigns[:mpp_receipt]
      assert receipt.status == "success"
      assert receipt.method == "tempo"
      assert String.starts_with?(receipt.reference, "0x")
    end

    # mppx `defaultAllowedFeeTokens` lists OUSD first
    # (refs/mppx/src/tempo/internal/fee-token.ts:81-87, fee-payer.ts:108-110).
    test "local sponsor paying gas in OUSD settles with the default fee-token allowlist", %{
      recipient: recipient_address,
      rpc_url: rpc_url
    } do
      sender = FaucetWallet.tempo!(rpc_url)
      sponsor = FaucetWallet.tempo!(rpc_url)
      ousd_before = token_balance!(@open_usd, sponsor.address_hex, rpc_url)

      # No credentials: the public Moderato faucet funds the sponsor. The test
      # needs that grant to include OUSD.
      if ousd_before == 0 do
        flunk("""
        The Moderato faucet (tempo_fundAddress) granted no OUSD (#{@open_usd}) to the
        sponsor wallet #{sponsor.address_hex}, so it cannot pay gas in OUSD.

        Point the test at a Moderato RPC whose faucet grants OUSD:
          export TEMPO_RPC_URL=https://rpc.moderato.tempo.xyz
        """)
      end

      path_usd_before = token_balance!(@path_usd, sponsor.address_hex, rpc_url)

      config =
        MPP.Plug.init(
          secret_key: @hmac_secret,
          realm: @realm,
          method: Tempo,
          amount: Integer.to_string(@transfer_amount),
          currency: @path_usd,
          recipient: recipient_address,
          method_config: %{
            "rpc_url" => rpc_url,
            "chain_id" => @chain_id,
            "fee_payer" => true,
            "fee_payer_private_key" => Base.encode16(sponsor.private_key, case: :lower),
            "fee_token" => @open_usd,
            "store" => ConCacheStore
          }
        )

      [entry] = config.method_entries
      refute Map.has_key?(entry.method_config, "fee_payer_allowed_fee_tokens")

      challenge = request_challenge!(config)

      {:ok, signed_tx} =
        build_bound_fee_payer_tx(sender, recipient_address, @transfer_amount, rpc_url, challenge, [])

      assert_sponsored_settles!(config, challenge, signed_tx, rpc_url)

      # The sponsor paid the gas, in OUSD and nothing else.
      assert token_balance!(@open_usd, sponsor.address_hex, rpc_url) < ousd_before
      assert token_balance!(@path_usd, sponsor.address_hex, rpc_url) == path_usd_before
    end

    test "rogue call rejected before broadcast", %{
      recipient: recipient_address,
      rpc_url: rpc_url
    } do
      sender = FaucetWallet.tempo!(rpc_url)
      fee_payer_key_hex = fresh_fee_payer_hex!(rpc_url)

      fee_payer_config =
        MPP.Plug.init(
          secret_key: @hmac_secret,
          realm: @realm,
          method: Tempo,
          amount: Integer.to_string(@transfer_amount),
          currency: @path_usd,
          recipient: recipient_address,
          method_config: %{
            "rpc_url" => rpc_url,
            "chain_id" => @chain_id,
            "fee_payer" => true,
            "fee_payer_private_key" => fee_payer_key_hex,
            "fee_token" => @path_usd,
            "store" => ConCacheStore
          }
        )

      challenge = request_challenge!(fee_payer_config)

      # Build a multicall with valid payment + rogue extra call
      valid_call = bound_payment_call(recipient_address, @transfer_amount, challenge)
      token_bytes = TempoTestHelpers.decode_address(@path_usd)
      rogue_call = [token_bytes, <<>>, <<0xDE, 0xAD, 0xBE, 0xEF>> <> :binary.copy(<<0>>, 64)]

      {:ok, signed_tx} =
        TempoTxBuilder.build_fee_payer_multicall(
          private_key: sender.private_key,
          calls: typed_calls([valid_call, rogue_call]),
          chain_id: @chain_id,
          rpc_url: rpc_url,
          # Pin gas_limit — the rogue (0xDEADBEEF) call reverts under
          # eth_estimateGas, so auto-estimation would fail the build before the
          # call-scope check (which is what rejects this tx) can run.
          gas_limit: 200_000,
          nonce: 0,
          nonce_key: TempoTestHelpers.expiring_nonce_key_int(),
          valid_before: TempoTestHelpers.future_valid_before()
        )

      body = submit_credential!(fee_payer_config, challenge, %{"type" => "transaction", "signature" => signed_tx})
      assert body["type"] =~ "verification-failed"
      assert body["detail"] =~ "disallowed call pattern"
    end
  end

  describe "fee-payer validation" do
    defp fee_payer_config(recipient_address, rpc_url, fee_payer_key_hex, extra \\ %{}) do
      tempo_config(
        recipient_address,
        rpc_url,
        Map.merge(
          %{
            "fee_payer" => true,
            "fee_payer_private_key" => fee_payer_key_hex,
            "fee_token" => @path_usd,
            "store" => ConCacheStore
          },
          extra
        )
      )
    end

    test "a sponsored swap covers only the shortfall and pays the full charge", %{
      recipient: recipient,
      rpc_url: rpc_url
    } do
      funder = FaucetWallet.tempo!(rpc_url)
      {:ok, sender} = Faucet.EVM.fresh_wallet()
      shortfall = 500_000
      max_in = 510_000
      alpha_usd = "0x20c0000000000000000000000000000000000001"
      dex = TempoTestHelpers.dex_address()

      # The faucet supplies pathUSD. Give the payer half the charge and enough AlphaUSD to buy the rest.
      funding_calls = [
        TempoTestHelpers.build_call(@path_usd, TempoTestHelpers.approve_calldata(dex, @transfer_amount)),
        TempoTestHelpers.build_call(dex, TempoTestHelpers.swap_calldata(@path_usd, alpha_usd, max_in, @transfer_amount)),
        TempoTestHelpers.build_call(alpha_usd, TempoTestHelpers.transfer_calldata(sender.address_hex, max_in)),
        TempoTestHelpers.build_call(
          @path_usd,
          TempoTestHelpers.transfer_calldata(sender.address_hex, @transfer_amount - shortfall)
        )
      ]

      {:ok, funding_tx} =
        TempoTxBuilder.build_signed_multicall(
          private_key: funder.private_key,
          calls: typed_calls(funding_calls),
          chain_id: @chain_id,
          rpc_url: rpc_url,
          fee_token: @path_usd,
          gas_limit: 3_000_000,
          nonce: 0
        )

      broadcast_raw_transaction_sync!(funding_tx, rpc_url)
      assert token_balance!(@path_usd, sender.address_hex, rpc_url) == @transfer_amount - shortfall

      config = fee_payer_config(recipient, rpc_url, fresh_fee_payer_hex!(rpc_url))
      challenge = request_challenge!(config)

      calls = [
        TempoTestHelpers.build_call(alpha_usd, TempoTestHelpers.approve_calldata(dex, max_in)),
        TempoTestHelpers.build_call(dex, TempoTestHelpers.swap_calldata(alpha_usd, @path_usd, shortfall, max_in)),
        bound_payment_call(recipient, @transfer_amount, challenge)
      ]

      {:ok, signed_tx} =
        TempoTxBuilder.build_fee_payer_multicall(
          private_key: sender.private_key,
          calls: typed_calls(calls),
          chain_id: @chain_id,
          rpc_url: rpc_url,
          gas_limit: @sponsor_budget_gas_limit,
          nonce: 0,
          nonce_key: TempoTestHelpers.expiring_nonce_key_int(),
          valid_before: TempoTestHelpers.future_valid_before()
        )

      assert_sponsored_settles!(config, challenge, signed_tx, rpc_url)
      assert token_balance!(@path_usd, sender.address_hex, rpc_url) == 0
    end

    test "rejects hash credential when feePayer is true", %{
      recipient: recipient_address,
      rpc_url: rpc_url,
      tx_hash: tx_hash
    } do
      fee_payer_key_hex = fresh_fee_payer_hex!(rpc_url)
      config = fee_payer_config(recipient_address, rpc_url, fee_payer_key_hex)

      body = submit_credential!(config, %{"type" => "hash", "hash" => tx_hash})
      assert body["type"] =~ "invalid-payload"
      assert body["detail"] =~ "feePayer"
    end

    test "rejects transaction missing fee_payer_signature placeholder", %{
      recipient: recipient_address,
      rpc_url: rpc_url
    } do
      sender = FaucetWallet.tempo!(rpc_url)
      fee_payer_key_hex = fresh_fee_payer_hex!(rpc_url)
      config = fee_payer_config(recipient_address, rpc_url, fee_payer_key_hex)

      # build_signed_transfer sets fee_payer_signature = <<>> (absent), NOT <<0x00>> (placeholder).
      # Expiring nonce + future valid_before so the tx clears the economics/validity
      # gate and the missing-placeholder check is what rejects it.
      {:ok, non_fp_tx} =
        TempoTxBuilder.build_signed_transfer(
          private_key: sender.private_key,
          token: @path_usd,
          recipient: recipient_address,
          amount: @transfer_amount,
          chain_id: @chain_id,
          rpc_url: rpc_url,
          fee_token: @path_usd,
          nonce_key: TempoTestHelpers.expiring_nonce_key_int(),
          valid_before: TempoTestHelpers.future_valid_before()
        )

      body = submit_credential!(config, %{"type" => "transaction", "signature" => non_fp_tx})
      assert body["type"] =~ "verification-failed"
      assert body["detail"] =~ "placeholder"
    end

    test "rejects transaction with non-empty fee_token in fee-payer mode", %{
      recipient: recipient_address,
      rpc_url: rpc_url
    } do
      fee_payer_key_hex = fresh_fee_payer_hex!(rpc_url)
      config = fee_payer_config(recipient_address, rpc_url, fee_payer_key_hex)

      # A signed 0x76 envelope with the fee-payer placeholder, sponsor-valid
      # economics and validity window, but a NON-EMPTY fee_token — so the
      # fee_token check is the one that rejects it.
      token_bytes = TempoTestHelpers.decode_address(@path_usd)
      calldata = TempoTestHelpers.transfer_calldata(recipient_address, @transfer_amount)

      tx_hex =
        TempoTestHelpers.build_tempo_tx(
          calls: [[token_bytes, <<>>, calldata]],
          chain_id: @chain_id,
          fee_payer: true,
          fee_token: token_bytes
        )

      body = submit_credential!(config, %{"type" => "transaction", "signature" => tx_hex})
      assert body["type"] =~ "verification-failed"
      assert body["detail"] =~ "fee_token"
    end

    test "rejects a sponsored tx with a non-expiring nonce key before broadcast", %{
      recipient: recipient_address,
      rpc_url: rpc_url
    } do
      sender = FaucetWallet.tempo!(rpc_url)
      fee_payer_key_hex = fresh_fee_payer_hex!(rpc_url)
      config = fee_payer_config(recipient_address, rpc_url, fee_payer_key_hex)

      # nonce_key omitted → defaults to 0 (a fixed, non-expiring nonce). valid_before
      # is in-window so the expiring-nonce check is the one that must fire.
      {:ok, signed_tx} =
        TempoTxBuilder.build_fee_payer_transfer(
          private_key: sender.private_key,
          token: @path_usd,
          recipient: recipient_address,
          amount: @transfer_amount,
          chain_id: @chain_id,
          rpc_url: rpc_url,
          nonce: 0,
          valid_before: TempoTestHelpers.future_valid_before()
        )

      body = submit_credential!(config, %{"type" => "transaction", "signature" => signed_tx})
      assert body["type"] =~ "verification-failed"
      assert body["detail"] =~ "expiring nonce key"
    end

    test "rejects a sponsored tx carrying an authorization list before the sponsor pays anything", %{
      recipient: recipient_address,
      rpc_url: rpc_url
    } do
      fee_payer_key_hex = fresh_fee_payer_hex!(rpc_url)
      config = fee_payer_config(recipient_address, rpc_url, fee_payer_key_hex)
      {:ok, fee_payer_address} = Onchain.Signer.address_from_key("0x" <> fee_payer_key_hex)
      balance_before = fee_token_balance!(fee_payer_address, rpc_url)

      challenge = request_challenge!(config)
      entries = TempoTestHelpers.authorization_list_field(7)

      tx_hex =
        TempoTestHelpers.build_tempo_tx(
          calls: [bound_payment_call(recipient_address, @transfer_amount, challenge)],
          chain_id: @chain_id,
          fee_payer: true,
          authorization_list: entries
        )

      body = submit_credential!(config, challenge, %{"type" => "transaction", "signature" => tx_hex})
      assert body["type"] =~ "verification-failed"
      assert body["detail"] =~ "authorization list (7 entries)"

      # Nothing was co-signed or broadcast: the sponsor's fee-token balance is untouched.
      assert fee_token_balance!(fee_payer_address, rpc_url) == balance_before
    end

    test "rejects a sponsored tx carrying a key authorization before the sponsor pays anything", %{
      recipient: recipient_address,
      rpc_url: rpc_url
    } do
      fee_payer_key_hex = fresh_fee_payer_hex!(rpc_url)
      config = fee_payer_config(recipient_address, rpc_url, fee_payer_key_hex)
      {:ok, fee_payer_address} = Onchain.Signer.address_from_key("0x" <> fee_payer_key_hex)
      balance_before = fee_token_balance!(fee_payer_address, rpc_url)

      challenge = request_challenge!(config)

      {_serialized, authorization, _rpc} =
        SubscriptionHelpers.signed_authorization(SubscriptionHelpers.subscription())

      tx_hex =
        TempoTestHelpers.build_tempo_tx(
          calls: [bound_payment_call(recipient_address, @transfer_amount, challenge)],
          chain_id: @chain_id,
          fee_payer: true,
          key_authorization: authorization.field
        )

      body = submit_credential!(config, challenge, %{"type" => "transaction", "signature" => tx_hex})
      assert body["type"] =~ "verification-failed"
      assert body["detail"] =~ "must not carry a key authorization"

      assert fee_token_balance!(fee_payer_address, rpc_url) == balance_before
    end

    test "rejects a sponsored tx whose validity window exceeds the policy", %{
      recipient: recipient_address,
      rpc_url: rpc_url
    } do
      sender = FaucetWallet.tempo!(rpc_url)
      fee_payer_key_hex = fresh_fee_payer_hex!(rpc_url)
      config = fee_payer_config(recipient_address, rpc_url, fee_payer_key_hex)

      # Expiring nonce but valid_before a full day out — far beyond the 15-min
      # default window, so the server must refuse to co-sign a long-lived sponsorship.
      {:ok, signed_tx} =
        TempoTxBuilder.build_fee_payer_transfer(
          private_key: sender.private_key,
          token: @path_usd,
          recipient: recipient_address,
          amount: @transfer_amount,
          chain_id: @chain_id,
          rpc_url: rpc_url,
          nonce: 0,
          nonce_key: TempoTestHelpers.expiring_nonce_key_int(),
          valid_before: System.os_time(:second) + 86_400
        )

      body = submit_credential!(config, %{"type" => "transaction", "signature" => signed_tx})
      assert body["type"] =~ "verification-failed"
      assert body["detail"] =~ "validity window"
    end
  end

  describe "fee-payer dedup" do
    test "co-signed transaction recovers its receipt once", %{
      recipient: recipient_address,
      rpc_url: rpc_url
    } do
      sender = FaucetWallet.tempo!(rpc_url)
      fee_payer_key_hex = fresh_fee_payer_hex!(rpc_url)

      start_supervised!(TempoMemoryStore)

      config =
        tempo_config(
          recipient_address,
          rpc_url,
          %{
            "fee_payer" => true,
            "fee_payer_private_key" => fee_payer_key_hex,
            "fee_token" => @path_usd,
            "store" => TempoMemoryStore
          }
        )

      # First: co-signed and broadcast succeeds
      challenge = request_challenge!(config)

      {:ok, signed_tx} =
        build_bound_fee_payer_tx(sender, recipient_address, @transfer_amount, rpc_url, challenge,
          nonce: 0,
          nonce_key: TempoTestHelpers.expiring_nonce_key_int(),
          valid_before: TempoTestHelpers.future_valid_before()
        )

      credential = %Credential{
        challenge: challenge,
        payload: %{"type" => "transaction", "signature" => signed_tx}
      }

      conn =
        :get
        |> Plug.Test.conn("/api/data")
        |> Plug.Conn.put_req_header("authorization", Headers.format_credential(credential))
        |> MPP.Plug.call(config)

      assert conn.status == nil,
             "First submission should pass through, got #{conn.status}: #{conn.resp_body}"

      assert %Receipt{} = conn.assigns[:mpp_receipt]

      assert submit_credential_conn(config, challenge, credential.payload).assigns[:mpp_receipt] ==
               conn.assigns[:mpp_receipt]

      body = submit_credential!(config, challenge, credential.payload)
      assert body["type"] =~ "invalid-challenge"
      assert body["detail"] =~ "already used"
    end
  end

  describe "sponsored simulation bills the fee payer" do
    # Tempo nodes v1.18+ bill the fee payer recovered from `feePayerSignature`
    # in eth_call, and the sender when it is absent (mppx #1179, mpp-rs #691).
    # The sender here holds pathUSD to pay with but none of the sponsor's fee
    # token (AlphaUSD), so the payment settles only if the simulation carries
    # the sponsor's signature.
    @alpha_usd "0x20c0000000000000000000000000000000000001"

    setup %{recipient: recipient_address, rpc_url: rpc_url} do
      funder = FaucetWallet.tempo!(rpc_url)
      {:ok, sender} = Faucet.EVM.fresh_wallet()

      {:ok, funding_tx} =
        TempoTxBuilder.build_signed_transfer(
          private_key: funder.private_key,
          token: @path_usd,
          recipient: sender.address_hex,
          amount: @transfer_amount * 2,
          chain_id: @chain_id,
          rpc_url: rpc_url,
          fee_token: @path_usd,
          nonce: 0
        )

      broadcast_raw_transaction_sync!(funding_tx, rpc_url)
      assert token_balance!(@alpha_usd, sender.address_hex, rpc_url) == 0
      start_supervised!(TempoMemoryStore)

      config =
        tempo_config(recipient_address, rpc_url, %{
          "fee_payer" => true,
          "fee_payer_private_key" => fresh_fee_payer_hex!(rpc_url),
          "fee_token" => @alpha_usd,
          "fee_payer_allowed_fee_tokens" => [@path_usd, @alpha_usd],
          "store" => TempoMemoryStore
        })

      {:ok, sender: sender, config: config}
    end

    test "a sender without the sponsor's fee token passes simulation and settles", %{
      sender: sender,
      config: config,
      recipient: recipient_address,
      rpc_url: rpc_url
    } do
      challenge = request_challenge!(config)
      {:ok, signed_tx} = build_bound_fee_payer_tx(sender, recipient_address, @transfer_amount, rpc_url, challenge, [])

      assert_sponsored_settles!(config, challenge, signed_tx, rpc_url)
      assert token_balance!(@alpha_usd, sender.address_hex, rpc_url) == 0
    end

    test "a sponsored transaction with a validAfter settles", %{
      sender: sender,
      config: config,
      recipient: recipient_address,
      rpc_url: rpc_url
    } do
      challenge = request_challenge!(config)

      {:ok, signed_tx} =
        build_bound_fee_payer_tx(sender, recipient_address, @transfer_amount, rpc_url, challenge,
          valid_after: System.os_time(:second) - 60
        )

      assert {:ok, %{valid_after: valid_after}} = Transaction.deserialize(signed_tx)
      assert valid_after > 0
      assert_sponsored_settles!(config, challenge, signed_tx, rpc_url)
    end

    test "a sponsored transaction signed by an access key settles", %{
      config: config,
      recipient: recipient_address,
      rpc_url: rpc_url
    } do
      root = FaucetWallet.tempo!(rpc_url)

      %{access_private_key: access_key, access_key_address: access_address, root_address: root_address} =
        TempoAccessKey.authorize!(root.private_key, rpc_url: rpc_url, chain_id: @chain_id)

      challenge = request_challenge!(config)
      # The builder estimates gas for the root key; keychain verification costs more.
      {:ok, root_tx} =
        build_bound_fee_payer_tx(root, recipient_address, @transfer_amount, rpc_url, challenge, gas_limit: 300_000)

      {:ok, root_bytes} = Onchain.Address.validate(root_address)
      {:ok, access_bytes} = Onchain.Address.validate(access_address)
      signed_tx = keychain_resign!(root_tx, access_key, access_bytes, root_bytes)

      assert {:ok, %{signature: {:keychain, 2, ^root_bytes, _inner}}} = Transaction.deserialize(signed_tx)
      assert_sponsored_settles!(config, challenge, signed_tx, rpc_url)
    end

    test "an under-gassed sponsored transaction is rejected before broadcast", %{
      sender: sender,
      config: config,
      recipient: recipient_address,
      rpc_url: rpc_url
    } do
      challenge = request_challenge!(config)

      {:ok, signed_tx} =
        build_bound_fee_payer_tx(sender, recipient_address, @transfer_amount, rpc_url, challenge, gas_limit: 30_000)

      body = submit_credential!(config, challenge, %{"type" => "transaction", "signature" => signed_tx})
      assert body["type"] =~ "verification-failed"
      assert body["detail"] =~ "Pre-broadcast simulation rejected"
    end
  end

  describe "fee payer + optimistic broadcast" do
    test "fee payer co-signs and optimistically broadcasts transfer", %{
      recipient: recipient_address,
      rpc_url: rpc_url
    } do
      sender = FaucetWallet.tempo!(rpc_url)
      fee_payer_key_hex = fresh_fee_payer_hex!(rpc_url)

      start_supervised!(TempoMemoryStore)

      config =
        tempo_config(
          recipient_address,
          rpc_url,
          %{
            "fee_payer" => true,
            "fee_payer_private_key" => fee_payer_key_hex,
            "fee_token" => @path_usd,
            "wait_for_confirmation" => false,
            "store" => TempoMemoryStore
          }
        )

      challenge = request_challenge!(config)

      {:ok, signed_tx} =
        build_bound_fee_payer_tx(sender, recipient_address, @transfer_amount, rpc_url, challenge,
          nonce: 0,
          # Fee-payer txs MUST carry the expiring nonce key + a valid_before
          # window, or MPP.Methods.Tempo.FeePayerPolicy rejects them before
          # co-signing (anti-replay). Every other fee-payer build below sets these.
          nonce_key: TempoTestHelpers.expiring_nonce_key_int(),
          valid_before: TempoTestHelpers.future_valid_before()
        )

      credential = %Credential{
        challenge: challenge,
        payload: %{"type" => "transaction", "signature" => signed_tx}
      }

      conn =
        :get
        |> Plug.Test.conn("/api/data")
        |> Plug.Conn.put_req_header("authorization", Headers.format_credential(credential))
        |> MPP.Plug.call(config)

      assert conn.status == nil,
             "Fee payer + optimistic should pass through, got #{conn.status}: #{conn.resp_body}"

      receipt = conn.assigns[:mpp_receipt]
      assert %Receipt{} = receipt
      assert receipt.status == "success"
      assert receipt.reference

      # Confirm the co-signed tx actually landed on-chain
      on_chain_receipt = wait_for_receipt!(receipt.reference, rpc_url: rpc_url)
      assert on_chain_receipt.status == 1
    end

    test "enforces live capacity and reconciles a confirmed async reservation", %{
      recipient: recipient_address,
      rpc_url: rpc_url
    } do
      start_supervised!(TempoMemoryStore)
      fee_payer_key_hex = fresh_fee_payer_hex!(rpc_url)

      method_config = %{
        "fee_payer" => true,
        "fee_payer_private_key" => fee_payer_key_hex,
        "fee_token" => @path_usd,
        "wait_for_confirmation" => false,
        "store" => TempoMemoryStore,
        "fee_payer_policy" => %{
          "max_total_fee" => @sponsor_budget_total_fee,
          "max_in_flight_total_fee" => @sponsor_budget_total_fee,
          "max_in_flight_reservations" => 1
        }
      }

      config = tempo_config(recipient_address, rpc_url, method_config)
      first_sender = FaucetWallet.tempo!(rpc_url)
      first_challenge = request_challenge!(config)

      {:ok, first_tx} =
        build_bound_fee_payer_tx(
          first_sender,
          recipient_address,
          @transfer_amount,
          rpc_url,
          first_challenge,
          gas_limit: @sponsor_budget_gas_limit
        )

      first_conn =
        submit_credential_conn(config, first_challenge, %{"type" => "transaction", "signature" => first_tx})

      assert first_conn.status == nil,
             "First async sponsorship should pass through, got #{first_conn.status}: #{first_conn.resp_body}"

      assert %Receipt{} = first_receipt = first_conn.assigns[:mpp_receipt]

      second_sender = FaucetWallet.tempo!(rpc_url)
      second_challenge = request_challenge!(config)

      {:ok, second_tx} =
        build_bound_fee_payer_tx(
          second_sender,
          recipient_address,
          @transfer_amount,
          rpc_url,
          second_challenge,
          gas_limit: @sponsor_budget_gas_limit
        )

      second_conn =
        submit_credential_conn(config, second_challenge, %{"type" => "transaction", "signature" => second_tx})

      assert second_conn.status == 402
      assert [retry_after] = Plug.Conn.get_resp_header(second_conn, "retry-after")
      assert {seconds, ""} = Integer.parse(retry_after)
      assert seconds > 0

      capacity_problem = Jason.decode!(second_conn.resp_body)
      assert capacity_problem["type"] == "https://zenhive.github.io/mpp/problems/sponsor-capacity-exhausted"
      refute capacity_problem["detail"] =~ Integer.to_string(@sponsor_budget_total_fee)

      confirmed = wait_for_receipt!(first_receipt.reference, rpc_url: rpc_url)
      assert confirmed.status == 1

      reconcile_config =
        tempo_config(recipient_address, rpc_url, Map.put(method_config, "sponsor_budget_reconcile", true))

      third_sender = FaucetWallet.tempo!(rpc_url)
      third_challenge = request_challenge!(reconcile_config)

      {:ok, third_tx} =
        build_bound_fee_payer_tx(
          third_sender,
          recipient_address,
          @transfer_amount,
          rpc_url,
          third_challenge,
          gas_limit: @sponsor_budget_gas_limit
        )

      third_conn =
        submit_credential_conn(
          reconcile_config,
          third_challenge,
          %{"type" => "transaction", "signature" => third_tx}
        )

      assert third_conn.status == nil,
             "Reconciled sponsorship should pass through, got #{third_conn.status}: #{third_conn.resp_body}"

      assert %Receipt{} = third_conn.assigns[:mpp_receipt]
    end
  end

  describe "optimistic broadcast + dedup store" do
    test "optimistic broadcast recovers the original receipt once", %{
      recipient: recipient_address,
      rpc_url: rpc_url
    } do
      sender = FaucetWallet.tempo!(rpc_url)
      start_supervised!(TempoMemoryStore)

      config =
        tempo_config(
          recipient_address,
          rpc_url,
          %{
            "wait_for_confirmation" => false,
            "store" => TempoMemoryStore
          }
        )

      # First submission: optimistic pass-through
      challenge = request_challenge!(config)

      {:ok, signed_tx} = build_bound_signed_tx(sender, recipient_address, @transfer_amount, rpc_url, challenge)

      credential = %Credential{
        challenge: challenge,
        payload: %{"type" => "transaction", "signature" => signed_tx}
      }

      conn =
        :get
        |> Plug.Test.conn("/api/data")
        |> Plug.Conn.put_req_header("authorization", Headers.format_credential(credential))
        |> MPP.Plug.call(config)

      assert conn.status == nil,
             "First optimistic submission should pass through, got #{conn.status}: #{conn.resp_body}"

      assert %Receipt{} = conn.assigns[:mpp_receipt]

      assert submit_credential_conn(config, challenge, credential.payload).assigns[:mpp_receipt] ==
               conn.assigns[:mpp_receipt]

      body = submit_credential!(config, challenge, credential.payload)
      assert body["type"] =~ "invalid-challenge"
      assert body["detail"] =~ "already used"
    end
  end

  describe "challenge expiration" do
    @tag :late_hash_grace
    @tag timeout: 120_000
    test "late hash grace checks the inclusion block on Moderato", %{recipient: recipient, rpc_url: rpc_url} do
      sender = FaucetWallet.tempo!(rpc_url)

      config =
        MPP.Plug.init(
          secret_key: @hmac_secret,
          realm: @realm,
          method: Tempo,
          amount: "1",
          currency: @path_usd,
          recipient: recipient,
          expires_in: 15,
          method_config: %{"rpc_url" => rpc_url, "chain_id" => @chain_id, "credential_grace_ms" => 60_000}
        )

      early = request_challenge!(config)
      late = request_challenge!(config)
      {:ok, early_expiry, _} = DateTime.from_iso8601(early.expires)
      {:ok, late_expiry, _} = DateTime.from_iso8601(late.expires)

      {:ok, signed_early} = build_bound_signed_tx(sender, recipient, 1, rpc_url, early)
      {early_hash, early_inclusion} = broadcast_with_inclusion!(signed_early, rpc_url)
      assert DateTime.before?(early_inclusion, early_expiry)

      Process.sleep(max(0, DateTime.diff(late_expiry, DateTime.utc_now(), :millisecond) + 1_000))
      assert DateTime.after?(DateTime.utc_now(), early_expiry)
      accepted = submit_credential_conn(config, early, Credential.hash_payload(early_hash))
      assert %Receipt{status: "success", reference: ^early_hash} = accepted.assigns[:mpp_receipt]

      {:ok, signed_late} = build_bound_signed_tx(sender, recipient, 1, rpc_url, late, nonce: 1)
      {late_hash, late_inclusion} = broadcast_with_inclusion!(signed_late, rpc_url)
      assert DateTime.after?(late_inclusion, late_expiry)

      body = submit_credential!(config, late, Credential.hash_payload(late_hash))
      assert body["type"] =~ "payment-expired"
      assert DateTime.before?(DateTime.utc_now(), DateTime.shift(late_expiry, minute: 1))
    end

    test "expired challenge rejected before method verification", %{
      recipient: recipient_address,
      rpc_url: rpc_url,
      tx_hash: tx_hash
    } do
      # 2-second TTL — short enough to expire during the sleep
      config =
        MPP.Plug.init(
          secret_key: @hmac_secret,
          realm: @realm,
          method: Tempo,
          amount: Integer.to_string(@transfer_amount),
          currency: @path_usd,
          recipient: recipient_address,
          expires_in: 2,
          method_config: %{
            "rpc_url" => rpc_url,
            "chain_id" => @chain_id,
            "fee_payer" => false
          }
        )

      challenge = request_challenge!(config)

      # Wait for the challenge to expire
      Process.sleep(3_000)

      # Submit with the now-expired challenge — should be rejected at the
      # expiration check, before method.verify/2 is ever called
      credential = %Credential{
        challenge: challenge,
        payload: %{"type" => "hash", "hash" => tx_hash}
      }

      conn =
        :get
        |> Plug.Test.conn("/api/data")
        |> Plug.Conn.put_req_header("authorization", Headers.format_credential(credential))
        |> MPP.Plug.call(config)

      assert conn.status == 402
      body = Jason.decode!(conn.resp_body)
      assert body["type"] =~ "payment-expired"
    end
  end

  describe "memo in challenge details" do
    test "a configured static memo is rejected at init", %{
      recipient: recipient_address,
      rpc_url: rpc_url
    } do
      assert_raise ArgumentError, ~r/the static "memo" option was removed/, fn ->
        tempo_config(recipient_address, rpc_url, %{"memo" => @test_memo})
      end
    end

    test "challenge omits memo when not configured", %{config: config} do
      challenge = request_challenge!(config)
      assert {:ok, request_json} = Base.url_decode64(challenge.request, padding: false)
      assert {:ok, request_map} = Jason.decode(request_json)

      refute request_map["methodDetails"]["memo"]
    end
  end

  # --- Private helpers ---

  # Requests a 402 challenge from the Plug and parses it.
  defp request_challenge!(config) do
    conn =
      :get
      |> Plug.Test.conn("/api/data")
      |> MPP.Plug.call(config)

    assert conn.status == 402
    assert [challenge_header] = Plug.Conn.get_resp_header(conn, "www-authenticate")
    assert {:ok, challenge} = Headers.parse_challenge(challenge_header)
    challenge
  end

  defp challenge_request(challenge) do
    {:ok, json} = Base.url_decode64(challenge.request, padding: false)
    Jason.decode!(json)
  end

  defp put_challenge_chain_id(challenge, chain_id) do
    request = challenge |> challenge_request() |> put_in(["methodDetails", "chainId"], chain_id)
    encoded = request |> Jason.encode!() |> Base.url_encode64(padding: false)
    %{challenge | request: encoded}
  end

  # Submits a credential payload against a config and returns the parsed error body.
  # Gets a fresh challenge, builds credential, submits, asserts 402, returns decoded body.
  defp submit_credential!(config, payload) do
    challenge = request_challenge!(config)
    submit_credential!(config, challenge, payload)
  end

  defp submit_credential!(config, challenge, payload) do
    conn = submit_credential_conn(config, challenge, payload)
    assert conn.status == 402
    Jason.decode!(conn.resp_body)
  end

  defp submit_credential_conn(config, challenge, payload) do
    credential = %Credential{
      challenge: challenge,
      payload: payload
    }

    auth_header = Headers.format_credential(credential)

    :get
    |> Plug.Test.conn("/api/data")
    |> Plug.Conn.put_req_header("authorization", auth_header)
    |> MPP.Plug.call(config)
  end

  defp broadcast_bound_transfer!(sender, recipient_address, amount, rpc_url, challenge) do
    {:ok, signed_tx} = build_bound_signed_tx(sender, recipient_address, amount, rpc_url, challenge)
    broadcast_raw_transaction_sync!(signed_tx, rpc_url)
  end

  defp build_bound_signed_tx(sender, recipient_address, amount, rpc_url, challenge, opts \\ []) do
    [
      private_key: sender.private_key,
      calls: typed_calls([bound_payment_call(recipient_address, amount, challenge)]),
      chain_id: @chain_id,
      rpc_url: rpc_url,
      fee_token: @path_usd,
      nonce: 0
    ]
    |> Keyword.merge(opts)
    |> TempoTxBuilder.build_signed_multicall()
  end

  defp build_bound_fee_payer_tx(sender, recipient_address, amount, rpc_url, challenge, opts) do
    [
      private_key: sender.private_key,
      calls: typed_calls([bound_payment_call(recipient_address, amount, challenge)]),
      chain_id: @chain_id,
      rpc_url: rpc_url,
      nonce: 0,
      nonce_key: TempoTestHelpers.expiring_nonce_key_int(),
      valid_before: TempoTestHelpers.future_valid_before()
    ]
    |> Keyword.merge(opts)
    |> TempoTxBuilder.build_fee_payer_multicall()
  end

  defp assert_sponsored_settles!(config, challenge, signed_tx, rpc_url) do
    credential = %Credential{challenge: challenge, payload: %{"type" => "transaction", "signature" => signed_tx}}

    conn =
      :get
      |> Plug.Test.conn("/api/data")
      |> Plug.Conn.put_req_header("authorization", Headers.format_credential(credential))
      |> MPP.Plug.call(config)

    assert conn.status == nil, "Sponsored payment should pass through, got #{conn.status}: #{conn.resp_body}"
    assert %Receipt{status: "success", reference: tx_hash} = conn.assigns[:mpp_receipt]
    assert wait_for_receipt!(tx_hash, rpc_url: rpc_url).status == 1
  end

  # Re-signs a client transaction as a V2 keychain signature: the access key
  # signs keccak256(0x04 || sig_hash || user_address) on behalf of the root.
  defp keychain_resign!(raw, access_key, access_address, root_address) do
    {:ok, tx} = Transaction.deserialize(raw)
    {:ok, sig_hash} = Transaction.signing_hash(tx)
    digest = Onchain.Hash.keccak(<<0x04>> <> sig_hash <> root_address)
    {:ok, sig} = Secp256k1.sign_payload(digest, access_key)
    sig = Onchain.Recover.normalize_low_s(sig)
    {:ok, recid} = Onchain.Recover.find_recid_from_digest(digest, sig, access_address)
    inner = {:secp256k1, %{r: sig.r, s: sig.s, y_parity: recid}}
    {:ok, signed} = Transaction.serialize(%{tx | signature: {:keychain, 2, root_address, inner}})
    signed
  end

  defp typed_calls(calls), do: Enum.map(calls, &TempoTestHelpers.typed_call/1)

  defp bound_payment_call(recipient_address, amount, challenge) do
    TempoTestHelpers.build_call(
      @path_usd,
      TempoTestHelpers.transfer_with_memo_calldata(recipient_address, amount, attribution_memo(challenge))
    )
  end

  defp attribution_memo(challenge) do
    tag = binary_part(Onchain.Hash.keccak("mpp"), 0, 4)
    server = binary_part(Onchain.Hash.keccak(challenge.realm), 0, @attribution_server_fingerprint_length)
    client = <<0::size(@attribution_client_fingerprint_length * 8)>>
    nonce = binary_part(Onchain.Hash.keccak(challenge.id), 0, @attribution_nonce_length)

    "0x" <> Base.encode16(tag <> <<@attribution_memo_version>> <> server <> client <> nonce, case: :lower)
  end

  # Builds a Tempo Plug config with common test defaults plus method_config overrides.
  defp tempo_config(recipient_address, rpc_url, method_config_overrides) do
    tempo_config(recipient_address, rpc_url, method_config_overrides, @transfer_amount)
  end

  defp tempo_config(recipient_address, rpc_url, method_config_overrides, amount) do
    MPP.Plug.init(
      secret_key: @hmac_secret,
      realm: @realm,
      method: Tempo,
      amount: Integer.to_string(amount),
      currency: @path_usd,
      recipient: recipient_address,
      method_config:
        Map.merge(
          %{
            "rpc_url" => rpc_url,
            "chain_id" => @chain_id,
            "fee_payer" => false,
            # Dedup is on by default now; verification-logic tests opt out so the
            # app-started shared default store doesn't interfere. Dedup describes
            # override this with an explicit TempoMemoryStore.
            "store" => false
          },
          method_config_overrides
        )
    )
  end

  # Reads the pathUSD balance of `address_hex` via `eth_call balanceOf`.
  defp fee_token_balance!(address_hex, rpc_url), do: token_balance!(@path_usd, address_hex, rpc_url)

  defp token_balance!(token, address_hex, rpc_url) do
    {:ok, address_bin} = Onchain.Address.validate(address_hex)
    data = "0x" <> Base.encode16(Onchain.Tempo.TIP20.balance_of_calldata(address_bin), case: :lower)

    case Onchain.RPC.eth_call(token, data, rpc_url: rpc_url) do
      {:ok, "0x" <> hex} -> String.to_integer(hex, 16)
      {:error, reason} -> flunk("Failed to read fee-payer balance: #{inspect(reason)}")
    end
  end

  # Mints a fresh, funded wallet and returns its private key as lowercase hex
  # (the format `MPP.Methods.Tempo`'s `fee_payer_private_key` method_config expects).
  defp fresh_fee_payer_hex!(rpc_url) do
    wallet = FaucetWallet.tempo!(rpc_url)
    Base.encode16(wallet.private_key, case: :lower)
  end

  # The memo topics of the TransferWithMemo logs paying `recipient_address` in a mined transaction.
  defp logged_memos!(tx_hash, recipient_address, rpc_url) do
    body = %{"jsonrpc" => "2.0", "method" => "eth_getTransactionReceipt", "params" => [tx_hash], "id" => 1}
    padded = String.downcase("0x" <> String.duplicate("0", 24) <> String.trim_leading(recipient_address, "0x"))

    case Req.post(rpc_url, json: body) do
      {:ok, %Req.Response{status: 200, body: %{"result" => %{"status" => "0x1", "logs" => logs}}}} ->
        for %{"topics" => [_topic, _from, to, memo]} <- logs, String.downcase(to) == padded, do: String.downcase(memo)

      other ->
        flunk("No successful receipt for #{tx_hash} on #{rpc_url}: #{inspect(other)}")
    end
  end

  # Broadcasts a prebuilt signed Tempo transaction via the sync RPC and returns its tx hash.
  defp broadcast_raw_transaction_sync!(raw_tx, rpc_url) do
    case post_raw_transaction_sync(raw_tx, rpc_url) do
      %{"result" => receipt} when is_map(receipt) ->
        tx_hash = receipt["transactionHash"]

        if receipt["status"] != "0x1" do
          flunk("Broadcasted raw transaction reverted (tx: #{tx_hash || inspect(receipt)})")
        end

        tx_hash

      %{"error" => error} ->
        flunk("Failed to broadcast raw transaction: #{inspect(error)}")

      other ->
        flunk("Unexpected response broadcasting raw transaction: #{inspect(other)}")
    end
  end

  defp post_raw_transaction_sync(raw_tx, rpc_url) do
    body =
      Jason.encode!(%{
        "jsonrpc" => "2.0",
        "method" => "eth_sendRawTransactionSync",
        "params" => [raw_tx],
        "id" => 1
      })

    case Req.post(rpc_url, headers: [{"content-type", "application/json"}], body: body) do
      {:ok, %Req.Response{status: status, body: resp_body}} when status in 200..299 and is_map(resp_body) ->
        resp_body

      {:ok, %Req.Response{status: status, body: resp_body}} ->
        flunk("Unexpected response posting raw transaction: status=#{status}, body=#{inspect(resp_body)}")

      {:error, exception} ->
        flunk("Failed to post raw transaction: #{Exception.message(exception)}")
    end
  end

  defp broadcast_with_inclusion!(signed_tx, rpc_url) do
    assert %{"result" => %{"status" => "0x1", "transactionHash" => hash, "blockHash" => block_hash}} =
             post_raw_transaction_sync(signed_tx, rpc_url)

    assert {:ok, %{"hash" => ^block_hash, "timestampMillis" => millis, "number" => number}} =
             Onchain.RPC.send_rpc("eth_getBlockByHash", [block_hash, false], rpc_url: rpc_url)

    included = DateTime.from_unix!(Onchain.Hex.decode_hex_number!(millis), :millisecond)
    IO.puts("Moderato transaction #{hash} included in block #{Onchain.Hex.decode_hex_number!(number)} at #{included}")
    {hash, included}
  end

  # Polls for transaction receipt until confirmed or max attempts reached.
  defp wait_for_receipt!(tx_hash, rpc_opts) do
    wait_for_receipt!(tx_hash, rpc_opts, 0)
  end

  defp wait_for_receipt!(tx_hash, rpc_opts, attempt) when attempt >= @confirmation_max_attempts do
    rpc_url = Keyword.get(rpc_opts, :rpc_url, @default_rpc_url)

    flunk("""
    Transaction not confirmed after #{@confirmation_max_attempts} attempts.

    Tx hash: #{tx_hash}
    RPC URL: #{rpc_url}

    The Tempo Moderato testnet may be slow or the transaction may have failed.
    """)
  end

  defp wait_for_receipt!(tx_hash, rpc_opts, attempt) do
    case Onchain.RPC.get_transaction_receipt(tx_hash, rpc_opts) do
      {:ok, nil} ->
        Process.sleep(@confirmation_poll_interval_ms)
        wait_for_receipt!(tx_hash, rpc_opts, attempt + 1)

      {:ok, receipt} ->
        receipt

      {:error, reason} ->
        flunk("Failed to get transaction receipt: #{inspect(reason)}")
    end
  end

  describe "proof credentials (zero-amount auth)" do
    @tag :integration
    test "verifies wallet-bound proof credential without on-chain settlement", %{rpc_url: rpc_url} do
      wallet = FaucetWallet.tempo!(rpc_url)
      {:ok, address} = Onchain.Signer.address_from_key(wallet.private_key)
      challenge_id = "integration-proof-#{System.unique_integer([:positive])}"
      realm = @realm
      source = "did:pkh:eip155:#{@chain_id}:#{address}"

      digest =
        Proof.hash(%{
          account: address,
          chain_id: @chain_id,
          challenge_id: challenge_id,
          realm: realm
        })

      signature = sign_proof_payload!(digest, wallet.private_key, address)

      charge = %Charge{
        amount: "0",
        currency: @path_usd,
        recipient: address,
        method_details: %{
          "rpc_url" => rpc_url,
          "chain_id" => @chain_id,
          "challenge_id" => challenge_id,
          "realm" => realm,
          "credential_source" => source
        }
      }

      payload = %{"type" => "proof", "signature" => signature}

      assert {:ok, %Receipt{reference: ^challenge_id}} = TempoTestHelpers.verify_nonced(payload, charge)
    end

    @tag :integration
    test "verifies proof signed by an authorized access key for the root source", %{rpc_url: rpc_url} do
      root = FaucetWallet.tempo!(rpc_url)

      %{access_private_key: access_key, access_key_address: access_address, root_address: root_address} =
        TempoAccessKey.authorize!(root.private_key, rpc_url: rpc_url, chain_id: @chain_id)

      challenge_id = "integration-proof-access-key-#{System.unique_integer([:positive])}"
      realm = @realm
      source = "did:pkh:eip155:#{@chain_id}:#{root_address}"

      digest =
        Proof.hash(%{
          account: root_address,
          chain_id: @chain_id,
          challenge_id: challenge_id,
          realm: realm
        })

      access_bytes = Onchain.Hex.decode_hex!(String.replace_prefix(access_address, "0x", ""))
      signature = TempoAccessKey.sign_proof!(digest, access_key, access_bytes)

      charge = %Charge{
        amount: "0",
        currency: @path_usd,
        recipient: root_address,
        method_details: %{
          "rpc_url" => rpc_url,
          "chain_id" => @chain_id,
          "challenge_id" => challenge_id,
          "realm" => realm,
          "credential_source" => source
        }
      }

      payload = %{"type" => "proof", "signature" => signature}
      assert {:ok, %Receipt{reference: ^challenge_id}} = TempoTestHelpers.verify_nonced(payload, charge)
    end

    @tag :integration
    test "rejects proof signed by a revoked access key for the root source", %{rpc_url: rpc_url} do
      root = FaucetWallet.tempo!(rpc_url)

      %{access_private_key: access_key, access_key_address: access_address, root_address: root_address} =
        TempoAccessKey.authorize_and_revoke!(root.private_key, rpc_url: rpc_url, chain_id: @chain_id)

      challenge_id = "integration-proof-revoked-key-#{System.unique_integer([:positive])}"
      realm = @realm
      source = "did:pkh:eip155:#{@chain_id}:#{root_address}"

      digest =
        Proof.hash(%{
          account: root_address,
          chain_id: @chain_id,
          challenge_id: challenge_id,
          realm: realm
        })

      access_bytes = Onchain.Hex.decode_hex!(String.replace_prefix(access_address, "0x", ""))
      signature = TempoAccessKey.sign_proof!(digest, access_key, access_bytes)

      charge = %Charge{
        amount: "0",
        currency: @path_usd,
        recipient: root_address,
        method_details: %{
          "rpc_url" => rpc_url,
          "chain_id" => @chain_id,
          "challenge_id" => challenge_id,
          "realm" => realm,
          "credential_source" => source
        }
      }

      payload = %{"type" => "proof", "signature" => signature}

      assert {:error, %MPP.Errors{} = error} = TempoTestHelpers.verify_nonced(payload, charge)
      assert error.detail =~ "Proof signature does not match source"
    end
  end

  describe "hosted fee payer fill" do
    @rogue_token "0x1111111111111111111111111111111111111111"

    @tag :integration
    test "happy path: delegates co-signing to Moderato hosted fee payer", %{
      recipient: recipient_address,
      rpc_url: rpc_url
    } do
      sender = FaucetWallet.tempo!(rpc_url)

      config =
        MPP.Plug.init(
          secret_key: @hmac_secret,
          realm: @realm,
          method: Tempo,
          amount: Integer.to_string(@transfer_amount),
          currency: @path_usd,
          recipient: recipient_address,
          method_config: %{
            "rpc_url" => rpc_url,
            "chain_id" => @chain_id,
            "fee_payer_url" => @default_hosted_fee_payer_url,
            "sponsor_budget_id" => "moderato-hosted-fee-payer",
            # The hosted service picks the fee token it charges; observed on
            # Moderato 2026-11-16 it fills OpenUSD, which the default sponsor
            # allowlist (OUSD, chain default currency, pathUSD) accepts.
            "store" => ConCacheStore
          }
        )

      challenge = request_challenge!(config)

      {:ok, signed_tx} =
        build_bound_fee_payer_tx(sender, recipient_address, @transfer_amount, rpc_url, challenge,
          nonce: 0,
          nonce_key: TempoTestHelpers.expiring_nonce_key_int(),
          valid_before: TempoTestHelpers.future_valid_before()
        )

      credential = %Credential{
        challenge: challenge,
        payload: %{"type" => "transaction", "signature" => signed_tx}
      }

      auth_header = Headers.format_credential(credential)

      conn =
        :get
        |> Plug.Test.conn("/api/data")
        |> Plug.Conn.put_req_header("authorization", auth_header)
        |> MPP.Plug.call(config)

      assert conn.status == nil,
             "Expected plug passthrough, got status #{conn.status}: #{conn.resp_body}"

      assert %Receipt{} = receipt = conn.assigns[:mpp_receipt]
      assert receipt.status == "success"
      assert receipt.method == "tempo"
      assert String.starts_with?(receipt.reference, "0x")
    end

    @tag :integration
    test "rejects hosted fill when returned feeToken is outside configured allowlist", %{
      recipient: recipient_address,
      rpc_url: rpc_url
    } do
      sender = FaucetWallet.tempo!(rpc_url)

      config =
        MPP.Plug.init(
          secret_key: @hmac_secret,
          realm: @realm,
          method: Tempo,
          amount: Integer.to_string(@transfer_amount),
          currency: @path_usd,
          recipient: recipient_address,
          method_config: %{
            "rpc_url" => rpc_url,
            "chain_id" => @chain_id,
            "fee_payer_url" => @default_hosted_fee_payer_url,
            "sponsor_budget_id" => "moderato-hosted-fee-payer",
            "store" => ConCacheStore,
            "fee_payer_allowed_fee_tokens" => [@rogue_token]
          }
        )

      challenge = request_challenge!(config)

      {:ok, signed_tx} =
        build_bound_fee_payer_tx(sender, recipient_address, @transfer_amount, rpc_url, challenge,
          nonce: 0,
          nonce_key: TempoTestHelpers.expiring_nonce_key_int(),
          valid_before: TempoTestHelpers.future_valid_before()
        )

      body = submit_credential!(config, challenge, %{"type" => "transaction", "signature" => signed_tx})
      assert body["detail"] =~ "not allowed"
    end
  end

  describe "fee payer token allowlist" do
    @tag :integration
    test "rejects sponsored transaction when configured fee_token is not allowlisted", %{
      rpc_url: rpc_url,
      recipient: recipient_address
    } do
      sender = FaucetWallet.tempo!(rpc_url)
      fee_payer_key_hex = fresh_fee_payer_hex!(rpc_url)
      rogue_token = "0x1111111111111111111111111111111111111111"

      charge = %Charge{
        amount: Integer.to_string(@transfer_amount),
        currency: @path_usd,
        recipient: recipient_address,
        method_details: %{
          "rpc_url" => rpc_url,
          "chain_id" => @chain_id,
          "fee_payer" => true,
          "fee_payer_private_key" => fee_payer_key_hex,
          "fee_token" => rogue_token,
          "store" => ConCacheStore
        }
      }

      {:ok, signed_tx} =
        TempoTxBuilder.build_fee_payer_transfer(
          private_key: sender.private_key,
          token: @path_usd,
          recipient: recipient_address,
          amount: @transfer_amount,
          chain_id: @chain_id,
          rpc_url: rpc_url,
          nonce: 0,
          nonce_key: TempoTestHelpers.expiring_nonce_key_int(),
          valid_before: TempoTestHelpers.future_valid_before()
        )

      payload = %{"type" => "transaction", "signature" => signed_tx}

      assert {:error, %MPP.Errors{} = error} = TempoTestHelpers.verify_nonced(payload, charge)
      assert error.detail =~ "not allowed"
    end
  end

  defp sign_proof_payload!(digest, private_key, address) do
    addr_bytes = Onchain.Hex.decode_hex!(String.replace_prefix(address, "0x", ""))

    {:ok, sig} = Secp256k1.sign_payload(digest, private_key)
    sig = Onchain.Recover.normalize_low_s(sig)
    {:ok, recid} = Onchain.Recover.find_recid_from_digest(digest, sig, addr_bytes)

    r = sig.r |> Onchain.Hex.encode_bytes(32) |> Base.encode16(case: :lower)
    s = sig.s |> Onchain.Hex.encode_bytes(32) |> Base.encode16(case: :lower)
    "0x" <> r <> s <> Base.encode16(<<27 + recid>>, case: :lower)
  end
end
