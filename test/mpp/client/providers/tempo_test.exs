defmodule MPP.Client.Providers.TempoTest do
  use ExUnit.Case, async: true

  alias MPP.Challenge
  alias MPP.Client.MultiProvider
  alias MPP.Client.Providers.Tempo
  alias MPP.Client.Providers.Tempo.Simulation
  alias MPP.Client.Spend
  alias MPP.Client.Transport
  alias MPP.Expires
  alias MPP.Intents.Charge
  alias MPP.Intents.Subscription
  alias MPP.Methods.Tempo.MachineToken
  alias MPP.Methods.Tempo.Proof
  alias MPP.Test.SubscriptionHelpers
  alias Onchain.Tempo.Transaction

  @chain_id 42_431
  @private_key String.duplicate("11", 32)
  @token "0x20c0000000000000000000000000000000000001"
  @recipient "0x2222222222222222222222222222222222222222"
  @split_recipient "0x3333333333333333333333333333333333333333"
  @mixed_recipient "0xAaaABbBbCcCcDdDdEeEeFfFf0000111122223333"
  @lower_recipient "0xaaaabbbbccccddddeeeeffff0000111122223333"
  @realm "payments.example.com"
  @challenge_id "challenge-attribution-123"
  @client_id "mpp-elixir-test-client"
  @gas_limit 100_000
  @attribution_tag Base.decode16!("EF1ED712")

  setup do
    stub_chain_id(@chain_id)
    :ok
  end

  describe "supports?/3" do
    test "supports Tempo charge and subscription challenges" do
      assert Tempo.supports?("tempo", "charge", %{})
      assert Tempo.supports?("tempo", "subscription", %{})
      refute Tempo.supports?("stripe", "charge", %{})
      refute Tempo.supports?("tempo", "session", %{})
    end
  end

  describe "supports_challenge?/2" do
    test "selection skips push-only and split offers and pays the next charge" do
      multi = MultiProvider.new([{Tempo, provider_config()}])
      push = challenge(method_details: %{"supportedModes" => ["push"]})
      splits = challenge(method_details: %{"splits" => [%{"recipient" => @split_recipient, "amount" => "1"}]})
      pull = challenge(method_details: %{"supportedModes" => ["pull"]})

      assert {:ok, ^pull} = Transport.select_challenge([push, splits, pull], multi)
      assert {:ok, %{challenge: ^pull, payload: %{"type" => "transaction"}}} = MultiProvider.pay(multi, pull)
      assert {:error, :no_supported_challenge} = Transport.select_challenge([splits, push], multi)
      assert {:error, :unsupported_payment_method} = MultiProvider.pay(multi, splits)
    end

    test "checks charge terms without RPC and keeps zero-amount proofs eligible" do
      Req.Test.stub(__MODULE__, fn _conn -> flunk("offer selection contacted the RPC") end)
      cfg = allowlist_config([@recipient])
      proof = challenge(amount: "00", method_details: %{"supportedModes" => ["push"]})
      assert Tempo.supports_challenge?(proof, cfg)
      assert Tempo.supports_challenge?(subscription_challenge(), wallet_provider_config())

      for unsupported <- [
            challenge(expires: Expires.seconds(-1)),
            challenge(expires: Expires.seconds(1), method_details: %{"feePayer" => true}),
            challenge(method_details: %{"chainId" => 1}),
            challenge(recipient: @split_recipient),
            challenge(method_details: %{"splits" => "malformed"}),
            challenge(method_details: %{"memo" => "malformed"}),
            challenge_with_amount(Integer.to_string(2 ** 256)),
            %{challenge() | request: Base.url_encode64("[]", padding: false)},
            %{challenge() | request: "bad-request"},
            %{challenge() | method: "stripe"}
          ] do
        refute Tempo.supports_challenge?(unsupported, cfg)
      end
    end

    test "an expired offer is skipped and its settled credential still identifies the transaction" do
      multi = MultiProvider.new([{Tempo, provider_config()}])
      expired = challenge(expires: Expires.seconds(-1))
      fresh = challenge()
      hash = "0x" <> String.duplicate("ab", 32)
      settled = %MPP.Credential{challenge: expired, payload: %{"type" => "hash", "hash" => hash}}

      assert {:ok, ^fresh} = Transport.select_challenge([expired, fresh], multi)
      assert MultiProvider.transaction_hash(multi, settled) == hash
    end

    test "the spending gate selects the direct transfer route it will sign" do
      cfg = Map.put(provider_config(), :expected_chain_id, 100)
      multi = MultiProvider.new([{Tempo, cfg}])
      offer = challenge(method_details: %{"chainId" => 100, "machineTokenEnabled" => true})

      refute MultiProvider.supports_challenge?(multi, offer)
      assert MultiProvider.supports_challenge?(Spend.selection_provider(%Spend{}, multi), offer)
      stub_chain_id(100)
      assert {:ok, credential} = MultiProvider.pay(multi, offer, %{spend_checked: true})
      assert {:ok, %Transaction{calls: [_transfer]}} = Transaction.deserialize(credential.payload["signature"])
    end
  end

  describe "rejection_reason/2" do
    test "is nil for an offer the provider pays and never contacts the RPC" do
      Req.Test.stub(__MODULE__, fn _conn -> flunk("describing a rejection contacted the RPC") end)

      assert Tempo.rejection_reason(challenge(), provider_config()) == nil
      assert Tempo.rejection_reason(subscription_challenge(), wallet_provider_config()) == nil
    end

    test "names the mismatch for each declined offer" do
      base = provider_config()
      pinned = Map.put(base, :currencies, [@token])
      split = %{"recipient" => @split_recipient, "amount" => "1"}

      for {offer, config, reason} <- [
            {%{challenge() | method: "stripe"}, base, "the Tempo provider does not pay stripe.charge"},
            {%{challenge() | intent: "session"}, base, "the Tempo provider does not pay tempo.session"},
            {challenge(method_details: %{"chainId" => 1}), base, "chain ID mismatch: expected 42431, got 1"},
            {challenge(method_details: %{}), Map.delete(base, :expected_chain_id),
             "the challenge names no chain and the client pins none"},
            {challenge(method_details: %{}), Map.put(base, :spend_checked, true),
             "the challenge names no chain, which a spending limit requires"},
            {challenge(currency: @recipient), pinned,
             "currency #{@recipient} is not one of the client's currencies: #{@token}"},
            {challenge(), %{pinned | currencies: []}, "currency #{@token} is not one of the client's currencies: none"},
            {challenge(), Map.put(pinned, :max_atomic_amount, 1249),
             "amount 1250 exceeds the client's max atomic amount 1249"},
            {challenge(), Map.merge(pinned, %{max_amount: "0.001249", decimals: 6}),
             "amount 1250 (base units) exceeds the client's max amount 0.001249 (6 decimals)"},
            {challenge(method_details: %{"splits" => [split]}), base, "this client does not pay split transfers"},
            {challenge(method_details: %{"supportedModes" => ["push"]}), base,
             "the server does not accept a pull payment, the only mode this client sends"},
            {challenge(recipient: @split_recipient), allowlist_config([@recipient]),
             "unexpected primary recipient: #{inspect(@split_recipient)}"},
            {challenge(method_details: %{"splits" => [split]}), allowlist_config([@recipient]),
             "unexpected split recipient: #{inspect(@split_recipient)}"},
            {challenge(method_details: %{"chainId" => 100, "machineTokenEnabled" => true}),
             %{base | expected_chain_id: 100}, "machine-token payment is not available for this chain and currency"},
            {challenge(expires: Expires.seconds(-1)), base, "the challenge has expired"},
            {challenge(expires: Expires.seconds(1), method_details: %{"chainId" => @chain_id, "feePayer" => true}), base,
             "too little validity is left for a sponsored payment"},
            {%{challenge() | request: "bad-request"}, base, "the challenge's charge terms are invalid"}
          ] do
        refute Tempo.supports_challenge?(offer, config)
        assert Tempo.rejection_reason(offer, config) == reason
      end
    end

    test "names an invalid chain ID instead of blaming the client's configuration" do
      base = provider_config()

      for config <- [base, Map.delete(base, :expected_chain_id), Map.put(base, :spend_checked, true)],
          chain_id <- ["42431", -1] do
        offer = challenge(method_details: %{"chainId" => chain_id})

        refute Tempo.supports_challenge?(offer, config)

        assert Tempo.rejection_reason(offer, config) ==
                 "the challenge's chain ID #{inspect(chain_id)} is invalid"
      end
    end

    test "names a configuration problem without the configured value" do
      reason = Tempo.rejection_reason(challenge(), %{provider_config() | private_key: "not-a-key"})
      assert reason == "the Tempo provider has no valid :private_key configured"
    end
  end

  describe "pay/2" do
    test "signs a transfer with the reference-compatible attribution memo" do
      challenge = challenge()

      assert {:ok, credential} = Tempo.pay(challenge, provider_config())
      assert credential.challenge == challenge
      assert %{"type" => "transaction", "signature" => signature} = credential.payload
      assert {:ok, tx} = Transaction.deserialize(signature)
      assert tx.chain_id == @chain_id

      assert {:ok, %{memo: memo_hex}} =
               Transaction.find_payment_call(tx, @token,
                 amount: "1250",
                 recipient: @recipient
               )

      assert {:ok, memo} = Base.decode16(String.trim_leading(memo_hex, "0x"), case: :mixed)
      tag = @attribution_tag

      # refs/mppx/src/tempo/Attribution.ts and
      # refs/mpp-rs/src/tempo/attribution.rs independently define this 32-byte layout.
      assert <<^tag::binary-size(4), 1, server::binary-size(10), client::binary-size(10), nonce::binary-size(7)>> = memo

      assert server == fingerprint(@realm, 10)
      assert client == fingerprint(@client_id, 10)
      assert nonce == fingerprint(@challenge_id, 7)
    end

    # refs/mppx/src/tempo/client/Charge.ts `transactionHash`.
    test "transaction_hash/2 is the hash of a sender-signed transaction and nil while a fee payer must sign" do
      assert {:ok, credential} = Tempo.pay(challenge(), provider_config())
      raw = credential.payload["signature"]
      assert {:ok, tx} = Transaction.deserialize(raw)
      assert {:ok, hash} = Transaction.hash(tx)

      assert Tempo.transaction_hash(credential, provider_config()) == "0x" <> Base.encode16(hash, case: :lower)

      # Bytes after the transaction never identify an on-chain transaction.
      padded = %{credential | payload: %{credential.payload | "signature" => raw <> "00"}}
      assert Tempo.transaction_hash(padded, provider_config()) == nil

      sponsored = challenge(method_details: %{"chainId" => @chain_id, "feePayer" => true})
      assert {:ok, awaiting} = Tempo.pay(sponsored, provider_config())
      assert Tempo.transaction_hash(awaiting, provider_config()) == nil

      pushed_hash = "0x" <> String.duplicate("aB", 32)
      pushed = %{credential | payload: %{"type" => "hash", "hash" => pushed_hash}}
      assert Tempo.transaction_hash(pushed, provider_config()) == pushed_hash

      # refs/mppx/src/tempo/Methods.ts: the payload schema is `z.hash()`.
      for malformed <- ["0xfeed", "0x" <> String.duplicate("zz", 32), String.duplicate("ab", 33)] do
        assert Tempo.transaction_hash(%{pushed | payload: %{"type" => "hash", "hash" => malformed}}, %{}) == nil
      end

      assert Tempo.transaction_hash(%{credential | payload: %{"type" => "proof", "signature" => "0x00"}}, %{}) == nil
    end

    test "builds approve + swapTo when the challenge advertises machineTokenEnabled" do
      challenge = challenge(method_details: %{"chainId" => @chain_id, "machineTokenEnabled" => true})

      assert {:ok, credential} = Tempo.pay(challenge, provider_config())
      assert {:ok, tx} = Transaction.deserialize(credential.payload["signature"])
      assert tx.chain_id == @chain_id

      assert {:ok, route} = MachineToken.match_route(tx.calls, @chain_id, @token, "1250", @recipient, nil)
      assert route.settlement_sender == "0xd05f8EdFBB54Da0d765C9fE9b2B3f7d2E3a8C466"

      assert {:ok, memo} = Base.decode16(String.trim_leading(route.memo, "0x"), case: :mixed)
      tag = @attribution_tag

      assert <<^tag::binary-size(4), 1, server::binary-size(10), client::binary-size(10), nonce::binary-size(7)>> = memo
      assert server == fingerprint(@realm, 10)
      assert client == fingerprint(@client_id, 10)
      assert nonce == fingerprint(@challenge_id, 7)

      assert {:error, reason} =
               Transaction.find_payment_call(tx, @token,
                 amount: "1250",
                 recipient: @recipient
               )

      assert reason =~ "No matching transfer"
    end

    # refs/mppx/src/tempo/client/Charge.ts: spending limits counted the charge
    # currency, so the payment debits only that currency, never MACH.
    test "pays a machineTokenEnabled charge as a plain transfer under client spending limits" do
      challenge = challenge(method_details: %{"chainId" => @chain_id, "machineTokenEnabled" => true})

      assert {:ok, credential} = Tempo.pay(challenge, Map.put(provider_config(), :spend_checked, true))
      assert {:ok, tx} = Transaction.deserialize(credential.payload["signature"])

      assert [%{}] = tx.calls
      assert {:ok, _call} = Transaction.find_payment_call(tx, @token, amount: "1250", recipient: @recipient)
      assert MachineToken.match_route(tx.calls, @chain_id, @token, "1250", @recipient, nil) == :error
    end

    test "refuses a charge that names no chain under client spending limits" do
      chainless = challenge(method_details: %{})
      checked = Map.put(provider_config(), :spend_checked, true)

      for details <- [%{}, %{"chainId" => nil}, %{"chainId" => 0}, %{"chainId" => "#{@chain_id}"}] do
        assert Tempo.pay(challenge(method_details: details), checked) == {:error, :chain_id_required}
      end

      assert {:ok, _credential} = Tempo.pay(chainless, provider_config())
    end

    test "reports a MACH shortfall on Tempo mainnet before signing" do
      stub_mainnet_mach_balance(500)
      challenge = challenge(method_details: %{"chainId" => 4217, "machineTokenEnabled" => true})
      config = Map.put(provider_config(), :expected_chain_id, 4217)

      assert {:error, {:insufficient_balance, shortfall}} = Tempo.pay(challenge, config)
      assert shortfall.reason == "requested 0.00125 MACH, available 0.0005 MACH"
      assert shortfall.shortfall == 750

      {:ok, address} = Onchain.Signer.address_from_key(Base.decode16!(@private_key))

      assert shortfall.funding_url ==
               "https://wallet.tempo.xyz/agent?action=fund&intent=mach&chainId=4217" <>
                 "&address=#{Onchain.Address.checksum!(address)}&amount=0.01"

      assert MachineToken.funding_url?(shortfall.funding_url)
    end

    test "pays a machine-token charge on Tempo mainnet when the MACH balance covers it" do
      stub_mainnet_mach_balance(1250)
      challenge = challenge(method_details: %{"chainId" => 4217, "machineTokenEnabled" => true})
      config = Map.put(provider_config(), :expected_chain_id, 4217)

      assert {:ok, credential} = Tempo.pay(challenge, config)
      assert {:ok, tx} = Transaction.deserialize(credential.payload["signature"])
      assert {:ok, _route} = MachineToken.match_route(tx.calls, 4217, @token, "1250", @recipient, nil)
    end

    test "does not read the MACH balance for the machineUSD route or a plain transfer" do
      stub_mainnet_mach_balance(0, fn -> flunk("no balance read expected") end)
      config = Map.put(provider_config(), :expected_chain_id, 4217)

      legacy = challenge(method_details: %{"chainId" => 4217, "machineTokenEnabled" => true})
      assert {:ok, _} = Tempo.pay(legacy, Map.put(config, :machine_token_deployment, :machine_usd))
      assert {:ok, _} = Tempo.pay(challenge(method_details: %{"chainId" => 4217}), config)
    end

    test "supports the machineUSD route for legacy servers" do
      challenge = challenge(method_details: %{"chainId" => @chain_id, "machineTokenEnabled" => true})
      config = Map.put(provider_config(), :machine_token_deployment, :machine_usd)
      assert {:ok, credential} = Tempo.pay(challenge, config)
      assert {:ok, tx} = Transaction.deserialize(credential.payload["signature"])
      assert {:ok, route} = MachineToken.match_route(tx.calls, @chain_id, @token, "1250", @recipient, nil)
      assert route.settlement_sender == MachineToken.settlement_sender(@chain_id)
    end

    test "rejects unknown machine-token deployment configuration" do
      assert {:error, {:invalid_config, :machine_token_deployment}} =
               Tempo.pay(challenge(), Map.put(provider_config(), :machine_token_deployment, :unknown))
    end

    test "sends the memo the challenge sets on the machine-token route and pins the chain" do
      memo = "0x" <> String.duplicate("ab", 32)

      challenge =
        challenge(method_details: %{"chainId" => @chain_id, "machineTokenEnabled" => true, "memo" => memo})

      assert {:ok, credential} = Tempo.pay(challenge, provider_config())
      assert {:ok, tx} = Transaction.deserialize(credential.payload["signature"])

      assert {:ok, route} = MachineToken.match_route(tx.calls, @chain_id, @token, "1250", @recipient, nil)
      assert String.downcase(route.memo) == memo

      assert {:error, {:chain_id_mismatch, @chain_id, 1}} =
               Tempo.pay(
                 challenge(method_details: %{"chainId" => 1, "machineTokenEnabled" => true}),
                 provider_config()
               )
    end

    test "builds a fee-payer machine-token route when both are advertised" do
      challenge =
        challenge(method_details: %{"chainId" => @chain_id, "machineTokenEnabled" => true, "feePayer" => true})

      assert {:ok, credential} = Tempo.pay(challenge, provider_config())
      assert {:ok, tx} = Transaction.deserialize(credential.payload["signature"])
      assert Transaction.has_fee_payer_placeholder?(tx)
      assert Transaction.fee_token_empty?(tx)
      assert {:ok, _route} = MachineToken.match_route(tx.calls, @chain_id, @token, "1250", @recipient, nil)
    end

    test "rejects machineTokenEnabled on a chain with no first-party deployment" do
      stub_chain_id(1)

      assert {:error, :unsupported_machine_token_chain} =
               Tempo.pay(
                 challenge(method_details: %{"chainId" => 1, "machineTokenEnabled" => true}),
                 Map.put(provider_config(), :expected_chain_id, 1)
               )
    end

    test "still signs a transfer when machineTokenEnabled is not exactly true" do
      challenge = challenge(method_details: %{"chainId" => @chain_id, "machineTokenEnabled" => false})

      assert {:ok, credential} = Tempo.pay(challenge, provider_config())
      assert {:ok, _payment} = payment_call(credential)
    end

    test "sends exactly the memo the challenge sets in methodDetails.memo" do
      for advertised <- [
            "0x" <> String.duplicate("ab", 32),
            "0x" <> String.duplicate("AB", 32),
            "0x" <> String.duplicate("00", 32)
          ] do
        challenge = challenge(method_details: %{"chainId" => @chain_id, "memo" => advertised})

        assert {:ok, credential} = Tempo.pay(challenge, provider_config())
        assert {:ok, %{memo: memo_hex}} = payment_call(credential)
        assert String.downcase(memo_hex) == String.downcase(advertised)
      end
    end

    test "sends the attribution memo when the challenge sets none" do
      for details <- [%{"chainId" => @chain_id}, %{"chainId" => @chain_id, "memo" => nil}] do
        assert {:ok, credential} = Tempo.pay(challenge(method_details: details), provider_config())
        assert {:ok, %{memo: memo_hex}} = payment_call(credential)
        assert {:ok, memo} = Base.decode16(String.trim_leading(memo_hex, "0x"), case: :mixed)
        tag = @attribution_tag

        assert <<^tag::binary-size(4), 1, server::binary-size(10), client::binary-size(10), nonce::binary-size(7)>> =
                 memo

        assert server == fingerprint(@realm, 10)
        assert client == fingerprint(@client_id, 10)
        assert nonce == fingerprint(@challenge_id, 7)
      end
    end

    test "the attribution memo matches the charge draft's layout vector" do
      # draft-tempo-charge-00 "Attribution Memo": tag, version, server, client, nonce.
      assert @attribution_tag == binary_part(Onchain.Hash.keccak("mpp"), 0, 4)
      assert @attribution_tag == <<0xEF, 0x1E, 0xD7, 0x12>>
    end

    test "builds a fee-payer transaction when advertised by the challenge" do
      challenge = challenge(method_details: %{"chainId" => @chain_id, "feePayer" => true})

      assert {:ok, credential} = Tempo.pay(challenge, provider_config())
      assert {:ok, tx} = Transaction.deserialize(credential.payload["signature"])
      assert Transaction.has_fee_payer_placeholder?(tx)
      assert Transaction.fee_token_empty?(tx)
    end

    test "refuses to sign a fee-payer transaction under the remaining-validity floor" do
      sponsored = %{"chainId" => @chain_id, "feePayer" => true}

      expiring = challenge(expires: Expires.seconds(10), method_details: sponsored)
      assert {:error, :sponsored_challenge_expiring} = Tempo.pay(expiring, provider_config())

      short_window = Map.put(provider_config(), :valid_before, System.os_time(:second) + 10)

      assert {:error, :sponsored_validity_too_short} =
               Tempo.pay(challenge(method_details: sponsored), short_window)

      # Without sponsorship nobody else must broadcast, so a short window is signed.
      unsponsored = challenge(expires: Expires.seconds(10))
      assert {:ok, _credential} = Tempo.pay(unsponsored, provider_config())
    end

    test "adds a presenter signature when advertised by the challenge" do
      challenge = challenge(method_details: %{"chainId" => @chain_id, "presenterBinding" => true})

      assert {:ok, credential} = Tempo.pay(challenge, provider_config())
      assert %{"presenterSignature" => signature} = credential.payload
      assert {:ok, %{address: address}} = MPP.DID.parse_evm_did(credential.source)

      assert :ok =
               Proof.verify_signature(
                 %{
                   account: address,
                   challenge_id: challenge.id,
                   realm: challenge.realm,
                   chain_id: @chain_id
                 },
                 signature,
                 address
               )
    end

    test "creates a signed proof for a zero-amount machine-token challenge" do
      challenge = challenge(amount: "0", method_details: %{"chainId" => @chain_id, "machineTokenEnabled" => true})

      assert {:ok, credential} = Tempo.pay(challenge, provider_config())
      assert %{"type" => "proof", "signature" => signature} = credential.payload
      assert {:ok, %{address: address}} = MPP.DID.parse_evm_did(credential.source)

      assert :ok =
               Proof.verify_signature(
                 %{
                   account: address,
                   challenge_id: challenge.id,
                   realm: challenge.realm,
                   chain_id: @chain_id
                 },
                 signature,
                 address
               )
    end

    test "creates a signed proof for a zero-amount challenge" do
      challenge = challenge(amount: "0")

      assert {:ok, credential} = Tempo.pay(challenge, provider_config())
      assert %{"type" => "proof", "signature" => signature} = credential.payload
      assert {:ok, %{address: address}} = MPP.DID.parse_evm_did(credential.source)

      assert :ok =
               Proof.verify_signature(
                 %{
                   account: address,
                   challenge_id: challenge.id,
                   realm: challenge.realm,
                   chain_id: @chain_id
                 },
                 signature,
                 address
               )
    end

    test "caps a caller-supplied valid_before at the second after the challenge expiry" do
      challenge = challenge(expires: Expires.seconds(5))
      {:ok, expires_dt, _offset} = DateTime.from_iso8601(challenge.expires)
      expires_unix = DateTime.to_unix(expires_dt)

      config = Map.put(provider_config(), :valid_before, expires_unix + 600)

      assert {:ok, credential} = Tempo.pay(challenge, config)
      assert {:ok, tx} = Transaction.deserialize(credential.payload["signature"])
      assert tx_valid_before(tx) == expires_unix + 1
    end

    # The offsets of refs/mpp-rs/src/client/tempo/charge/mod.rs
    # `test_valid_before_caps_at_second_after_challenge_expires` ("expiry
    # inside the window" 00:10 -> +11, "fractional expiry" 00:10.5 -> +11,
    # "millisecond expiry" 00:00.999 -> +1), which mppx
    # `Math.floor(new Date(expires).getTime() / 1000) + 1` yields as well,
    # on a base instant that stays in the future: 2100-01-01T00:00:00Z.
    test "validBefore for a fractional expiry is the next whole second, as in the reference SDKs" do
      base = 4_102_444_800

      for {expires, expected} <- [
            {"2100-01-01T00:00:10Z", base + 11},
            {"2100-01-01T00:00:10.5Z", base + 11},
            {"2100-01-01T00:00:00.999Z", base + 1}
          ],
          requested <- [0, base + 600] do
        config = Map.put(provider_config(), :valid_before, requested)

        assert {:ok, credential} = Tempo.pay(challenge(expires: expires), config)
        assert {:ok, tx} = Transaction.deserialize(credential.payload["signature"])
        assert {expires, requested, tx_valid_before(tx)} == {expires, requested, expected}
      end
    end

    test "keeps a caller-supplied valid_before inside the challenge expiry" do
      requested = System.os_time(:second) + 12
      config = Map.put(provider_config(), :valid_before, requested)

      assert {:ok, credential} = Tempo.pay(challenge(), config)
      assert {:ok, tx} = Transaction.deserialize(credential.payload["signature"])
      assert tx_valid_before(tx) == requested
    end

    test "treats valid_before 0 as the second after the challenge expiry" do
      challenge = challenge(expires: Expires.seconds(30))
      {:ok, expires_dt, _offset} = DateTime.from_iso8601(challenge.expires)
      expires_unix = DateTime.to_unix(expires_dt)

      config = Map.put(provider_config(), :valid_before, 0)

      assert {:ok, credential} = Tempo.pay(challenge, config)
      assert {:ok, tx} = Transaction.deserialize(credential.payload["signature"])
      assert tx_valid_before(tx) == expires_unix + 1
    end

    test "declines a non-zero challenge whose supportedModes omit pull" do
      challenge = challenge(method_details: %{"chainId" => @chain_id, "supportedModes" => ["push"]})

      assert {:error, :unsupported_pull_mode} = Tempo.pay(challenge, provider_config())
    end

    test "declines a non-zero challenge whose supportedModes is empty" do
      challenge = challenge(method_details: %{"chainId" => @chain_id, "supportedModes" => []})

      assert {:error, :unsupported_pull_mode} = Tempo.pay(challenge, provider_config())
    end

    test "declines a non-zero challenge whose supportedModes is not a list" do
      challenge = challenge(method_details: %{"chainId" => @chain_id, "supportedModes" => "pull"})

      assert {:error, :unsupported_pull_mode} = Tempo.pay(challenge, provider_config())
    end

    test "pays a non-zero challenge whose supportedModes includes pull" do
      challenge = challenge(method_details: %{"chainId" => @chain_id, "supportedModes" => ["pull"]})

      assert {:ok, credential} = Tempo.pay(challenge, provider_config())
      assert credential.payload["type"] == "transaction"
    end

    test "pays a zero-amount challenge even when supportedModes is push-only" do
      for amount <- ["0", "00", "000"] do
        challenge =
          challenge(amount: amount, method_details: %{"chainId" => @chain_id, "supportedModes" => ["push"]})

        assert {:ok, credential} = Tempo.pay(challenge, provider_config())
        assert credential.payload["type"] == "proof"
      end
    end

    test "rejects an advertised chain that disagrees with the explicit pin" do
      challenge = challenge(method_details: %{"chainId" => 1})

      assert {:error, {:chain_id_mismatch, @chain_id, 1}} =
               Tempo.pay(challenge, provider_config())
    end

    test "rejects an RPC serving a different chain before signing" do
      stub_chain_id(1)

      assert {:error, {:rpc_chain_id_mismatch, @chain_id, 1}} =
               Tempo.pay(challenge(), provider_config())
    end

    test "propagates an RPC transport error before signing" do
      Req.Test.stub(__MODULE__, fn conn -> Req.Test.transport_error(conn, :econnrefused) end)

      config =
        Map.put(provider_config(), :req_options,
          plug: {Req.Test, __MODULE__},
          retry: false
        )

      assert {:error, message} = Tempo.pay(challenge(), config)
      assert message =~ "econnrefused"
    end

    test "accepts the advertised chain or the explicit pin as the chain source" do
      raw_key = Base.decode16!(@private_key, case: :mixed)

      advertised_config =
        provider_config()
        |> Map.delete(:expected_chain_id)
        |> Map.put(:private_key, raw_key)
        |> Map.delete(:client_id)

      advertised_challenge = %{challenge() | expires: nil}
      assert {:ok, credential} = Tempo.pay(advertised_challenge, advertised_config)
      assert {:ok, %{memo: memo}} = payment_call(credential)
      assert {:ok, memo_bytes} = Base.decode16(String.trim_leading(memo, "0x"), case: :mixed)

      assert <<_tag::binary-size(4), 1, _server::binary-size(10), client::binary-size(10), _nonce::binary-size(7)>> =
               memo_bytes

      assert client == <<0::80>>

      pinned_config = Map.put(provider_config(), :private_key, "0x" <> @private_key)
      assert {:ok, _credential} = Tempo.pay(challenge(method_details: nil, amount: "0"), pinned_config)
    end

    test "rejects malformed payment details" do
      assert {:error, :invalid_method_details} =
               Tempo.pay(
                 challenge(method_details: "invalid"),
                 provider_config() |> Map.delete(:req_options) |> Map.delete(:client_id)
               )

      for amount <- ["+100", "-5", "1e3", " 100"] do
        assert {:error, :invalid_amount} = Tempo.pay(challenge_with_amount(amount), provider_config()),
               "accepted #{inspect(amount)}"
      end

      # A memo the challenge sets is sent as is, so one that is not 32 bytes is refused.
      for memo <- [
            "0xab",
            12,
            "",
            String.duplicate("ab", 32),
            "0x" <> String.duplicate("zz", 32),
            "0x" <> String.duplicate("ab", 33)
          ] do
        assert {:error, :invalid_memo} =
                 Tempo.pay(challenge(method_details: %{"chainId" => @chain_id, "memo" => memo}), provider_config()),
               "accepted #{inspect(memo)}"
      end
    end

    test "validates all explicit provider config fields" do
      base = %{private_key: @private_key}

      assert {:error, {:invalid_config, :expected_map}} = Tempo.pay(challenge(), [])
      assert {:error, {:missing_config, :rpc_url}} = Tempo.pay(challenge(), base)
      assert {:error, {:invalid_config, :rpc_url}} = Tempo.pay(challenge(), Map.put(base, :rpc_url, 12))

      assert {:error, {:invalid_config, :private_key}} =
               Tempo.pay(challenge(), Map.put(provider_config(), :private_key, String.duplicate("zz", 32)))

      assert {:error, {:invalid_config, :private_key}} =
               Tempo.pay(challenge(), Map.put(provider_config(), :private_key, :invalid))

      assert {:error, {:invalid_config, :expected_chain_id}} =
               Tempo.pay(challenge(), Map.put(provider_config(), :expected_chain_id, -1))

      assert {:error, {:invalid_config, :expected_chain_id}} =
               Tempo.pay(challenge(), %{
                 private_key: @private_key,
                 rpc_url: "https://moderato.invalid",
                 expected_chain_id: -1
               })

      assert {:error, {:invalid_config, :client_id}} =
               Tempo.pay(challenge(), Map.put(provider_config(), :client_id, 12))

      assert {:error, {:invalid_config, :req_options}} =
               Tempo.pay(challenge(), Map.put(provider_config(), :req_options, %{}))
    end

    test "returns explicit config and challenge errors" do
      assert {:error, {:missing_config, :private_key}} = Tempo.pay(challenge(), %{})

      assert {:error, :invalid_chain_id} =
               Tempo.pay(challenge(method_details: %{}), Map.delete(provider_config(), :expected_chain_id))

      assert {:error, :invalid_chain_id} =
               Tempo.pay(challenge(method_details: %{"chainId" => "42431"}), provider_config())

      expired = %{challenge() | expires: Expires.seconds(-1)}
      assert {:error, :payment_expired} = Tempo.pay(expired, provider_config())
    end

    test "calls wallet_authorizeAccessKey with the normative subscription shape" do
      challenge = subscription_challenge()
      {:ok, subscription} = challenge |> decode_challenge_request() |> Subscription.from_request()

      {_serialized, _authorization, rpc_authorization} =
        SubscriptionHelpers.signed_authorization(subscription, challenge_id: challenge.id)

      test_process = self()

      Req.Test.stub(__MODULE__, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        request = Jason.decode!(body)
        send(test_process, {:wallet_request, request})

        Req.Test.json(conn, %{
          "jsonrpc" => "2.0",
          "id" => request["id"],
          "result" => %{"keyAuthorization" => rpc_authorization}
        })
      end)

      assert {:ok, credential} = Tempo.pay(challenge, wallet_provider_config())
      assert credential.payload["type"] == "keyAuthorization"
      assert credential.source =~ SubscriptionHelpers.root_address()

      assert_receive {:wallet_request,
                      %{
                        "method" => "wallet_authorizeAccessKey",
                        "params" => [params]
                      }}

      assert params["address"] == SubscriptionHelpers.access_address()
      assert [%{"selector" => "0xa9059cbb"}, %{"selector" => "0x95777d59"}] = params["scopes"]
      assert [%{"limit" => "0xf4240", "period" => 86_400}] = params["limits"]

      assert params["witness"] ==
               "0x" <> Base.encode16(SubscriptionHelpers.challenge_witness(challenge.id), case: :lower)
    end

    test "honors the explicit chain pin before calling the wallet" do
      config = Map.put(wallet_provider_config(), :expected_chain_id, 1)

      assert {:error, {:chain_id_mismatch, 1, @chain_id}} =
               Tempo.pay(subscription_challenge(), config)
    end

    test "returns wallet errors and rejects malformed subscription challenges" do
      Req.Test.stub(__MODULE__, fn conn ->
        Req.Test.json(conn, %{
          "jsonrpc" => "2.0",
          "id" => 1,
          "error" => %{"code" => -32_602, "message" => "authorization rejected"}
        })
      end)

      assert {:error, {:wallet_authorization_failed, "authorization rejected"}} =
               Tempo.pay(subscription_challenge(), wallet_provider_config())

      assert {:error, {:missing_config, :wallet_rpc_url}} = Tempo.pay(subscription_challenge(), %{})

      missing_access_key = subscription_challenge(method_details: %{"chainId" => @chain_id})
      assert {:error, :missing_access_key} = Tempo.pay(missing_access_key, wallet_provider_config())
    end

    test "returns subscription challenge-shape and wallet transport errors" do
      assert {:error, :missing_method_details} =
               Tempo.pay(subscription_challenge(method_details: nil), wallet_provider_config())

      missing_chain =
        subscription_challenge(
          method_details: %{
            "accessKey" => %{
              "accessKeyAddress" => SubscriptionHelpers.access_address(),
              "keyType" => "secp256k1"
            }
          }
        )

      assert {:error, :invalid_chain_id} = Tempo.pay(missing_chain, wallet_provider_config())

      invalid_key_type =
        subscription_challenge(
          method_details: %{
            "accessKey" => %{
              "accessKeyAddress" => SubscriptionHelpers.access_address(),
              "keyType" => "rsa"
            },
            "chainId" => @chain_id
          }
        )

      assert {:error, :invalid_access_key} = Tempo.pay(invalid_key_type, wallet_provider_config())

      Req.Test.stub(__MODULE__, fn conn ->
        Req.Test.json(conn, %{"jsonrpc" => "2.0", "id" => 1, "result" => %{}})
      end)

      for key_type <- ["p256", "webAuthn"] do
        challenge =
          subscription_challenge(
            method_details: %{
              "accessKey" => %{
                "accessKeyAddress" => SubscriptionHelpers.access_address(),
                "keyType" => key_type
              },
              "chainId" => @chain_id
            }
          )

        assert {:error, {:wallet_authorization_failed, 200}} = Tempo.pay(challenge, wallet_provider_config())
      end

      Req.Test.stub(__MODULE__, fn conn -> Req.Test.transport_error(conn, :econnrefused) end)

      assert {:error, {:wallet_authorization_failed, %Req.TransportError{reason: :econnrefused}}} =
               Tempo.pay(subscription_challenge(), wallet_provider_config())
    end
  end

  # mppx `payerFeeToken` (refs/mppx/src/tempo/internal/fee-token.ts:126-138) over
  # `defaultFeeTokens` (:81-87) with `defaultFeeBudget` 50_000 (:55).
  describe "pay/2 fee token without :fee_token" do
    @path_usd "0x20c0000000000000000000000000000000000000"
    @ousd "0x20c0000000000000000000006a37DA5C996874BE"
    @usdc_e "0x20C000000000000000000000b9537d11c60E8b50"
    @fee_budget 50_000
    @amount 1250

    test "pays gas in the charge currency when the balance covers amount plus the fee budget" do
      stub_balances(@chain_id, %{@path_usd => @amount + @fee_budget, @ousd => 10_000_000})

      assert fee_token_paid(currency: @path_usd) == @path_usd
      assert balance_reads() == [@path_usd]
    end

    test "pays gas in the first default fee token that covers the budget when the balance is one unit short" do
      stub_balances(@chain_id, %{@path_usd => @amount + @fee_budget - 1, @ousd => @fee_budget})

      assert fee_token_paid(currency: @path_usd) == @ousd
      assert balance_reads() == [@path_usd, @ousd]
    end

    test "tries the default fee tokens in order: chain default currency before pathUSD on mainnet" do
      stub_balances(4217, %{@ousd => @amount, @usdc_e => @fee_budget, @path_usd => 10_000_000})

      assert fee_token_paid([currency: @ousd, method_details: %{"chainId" => 4217}], %{expected_chain_id: 4217}) ==
               @usdc_e

      assert balance_reads() == [@ousd, @usdc_e]
    end

    test "skips a fallback token below the fee budget and one whose balance cannot be read" do
      stub_balances(4217, %{@ousd => 0, @usdc_e => @fee_budget - 1, @path_usd => :error})

      assert fee_token_paid([currency: @ousd, method_details: %{"chainId" => 4217}], %{expected_chain_id: 4217}) ==
               @ousd

      assert balance_reads() == [@ousd, @usdc_e, @path_usd]
    end

    test "keeps the charge currency when its balance cannot be read" do
      stub_balances(@chain_id, %{@path_usd => :error, @ousd => 10_000_000})

      assert fee_token_paid(currency: @path_usd) == @path_usd
      assert balance_reads() == [@path_usd]
    end

    test "keeps a charge currency outside the default fee tokens without reading a balance" do
      stub_balances(@chain_id, %{})

      assert fee_token_paid(currency: @token) == @token
      assert balance_reads() == []
    end

    test "an explicit :fee_token is used without reading a balance" do
      stub_balances(@chain_id, %{})

      assert fee_token_paid([currency: @path_usd], %{fee_token: @token}) == @token
      assert balance_reads() == []
    end

    test "the machineUSD route keeps the charge currency without reading a balance" do
      stub_balances(@chain_id, %{})
      details = %{"chainId" => @chain_id, "machineTokenEnabled" => true}

      assert fee_token_paid([currency: @token, method_details: details], %{machine_token_deployment: :machine_usd}) ==
               @token

      assert balance_reads() == []
    end
  end

  # MACH cannot pay fees: refs/mppx/src/tempo/client/Charge.ts (`feeToken`,
  # machine-token branch) with `resolveFeeToken` / `fallbackFeeToken` in
  # refs/mppx/src/tempo/internal/fee-token.ts, and mpp-rs `resolve_fee_token`
  # (refs/mpp-rs/src/client/tempo/charge/mod.rs).
  describe "pay/2 fee token of a MACH-funded charge" do
    @mach "0x20c000000000000000000000f37de3740ADec032"
    @mach_route %{"chainId" => 4217, "machineTokenEnabled" => true}
    @mainnet %{expected_chain_id: 4217}

    test "pays gas in the first default fee token whose balance covers the gas budget" do
      stub_balances(4217, %{@mach => 10_000_000, @ousd => @fee_budget - 1, @usdc_e => @fee_budget})

      assert fee_token_paid([currency: @token, method_details: @mach_route], @mainnet) == @usdc_e
      assert balance_reads() == [@mach, @ousd, @usdc_e]
    end

    # Vectors of refs/mpp-rs/src/client/tempo/charge/mod.rs
    # `test_mach_charge_falls_back_to_largest_funded_token`,
    # `test_mach_charge_skips_path_usd_fallback_read_as_zero` and
    # `test_mach_charge_keeps_funded_token_over_unread_token`.
    test "pays gas in the largest balance below the budget, or an unread token when pathUSD reads as zero" do
      for {ousd, usdc_e, path_usd, expected} <- [
            {1, 0, 5, @path_usd},
            {0, 7, 5, @usdc_e},
            {5, 0, 5, @ousd},
            {:error, 0, 0, @ousd},
            {0, :error, 0, @usdc_e},
            {:error, :error, 0, @ousd},
            {:error, 5, 0, @usdc_e},
            {:error, 0, 1, @path_usd},
            {1, :error, 0, @ousd},
            {1, :error, 1, @ousd},
            {1, :error, 10_000, @path_usd},
            {1, 0, :error, @path_usd},
            {:error, 0, :error, @path_usd},
            {:error, :error, :error, @path_usd}
          ] do
        stub_balances(4217, %{@mach => 10_000_000, @ousd => ousd, @usdc_e => usdc_e, @path_usd => path_usd})

        assert {{ousd, usdc_e, path_usd}, fee_token_paid([currency: @token, method_details: @mach_route], @mainnet)} ==
                 {{ousd, usdc_e, path_usd}, expected}
      end
    end

    test "falls back to pathUSD when no fee token is funded" do
      stub_balances(4217, %{@mach => 10_000_000, @ousd => 0, @usdc_e => 0, @path_usd => 0})

      assert fee_token_paid([currency: @token, method_details: @mach_route], @mainnet) == @path_usd
    end

    test "a charge whose currency is MACH pays gas in a stablecoin, not in MACH" do
      stub_balances(4217, %{@ousd => @fee_budget})

      assert fee_token_paid([currency: @mach, method_details: %{"chainId" => 4217}], @mainnet) == @ousd
      assert balance_reads() == [@ousd]
    end

    test "the MACH address on a chain without a MACH deployment is an ordinary currency" do
      stub_balances(1337, %{})
      config = %{expected_chain_id: 1337}

      assert fee_token_paid([currency: @mach, method_details: %{"chainId" => 1337}], config) == String.downcase(@mach)
      assert balance_reads() == []
    end

    test "an explicit :fee_token wins and a sponsored MACH charge leaves the fee token empty" do
      stub_balances(4217, %{@mach => 10_000_000})

      assert fee_token_paid([currency: @token, method_details: @mach_route], Map.put(@mainnet, :fee_token, @token)) ==
               @token

      sponsored = challenge(currency: @token, method_details: Map.put(@mach_route, "feePayer", true))
      assert {:ok, credential} = Tempo.pay(sponsored, Map.merge(provider_config(), @mainnet))
      assert {:ok, tx} = Transaction.deserialize(credential.payload["signature"])
      assert Transaction.fee_token_empty?(tx)
      assert balance_reads() == [@mach, @mach]
    end
  end

  # refs/mppx/src/tempo/client/Charge.ts `assertChallengePolicy` /
  # `parseMaxAmount`; refs/mpp-rs/src/client/tempo/provider.rs `check_policy`.
  describe "pay/2 spending caps and currency allowlist" do
    setup do
      Req.Test.stub(__MODULE__, fn _conn -> flunk("a refused charge contacted the RPC") end)
      :ok
    end

    defp capped(caps), do: Map.merge(provider_config(), Map.put_new(caps, :currencies, [String.upcase(@token)]))

    test "refuses a charge above max_atomic_amount before any RPC call or signature" do
      assert {:error, :amount_exceeds_max_atomic_amount} = Tempo.pay(challenge(), capped(%{max_atomic_amount: 1249}))
      assert {:error, :amount_exceeds_max_atomic_amount} = Tempo.pay(challenge(), capped(%{max_atomic_amount: "1249"}))
      refute Tempo.supports_challenge?(challenge(), capped(%{max_atomic_amount: 1249}))
    end

    test "refuses a charge above max_amount before any RPC call or signature" do
      config = capped(%{max_amount: "0.001249", decimals: 6})

      assert {:error, :amount_exceeds_max_amount} = Tempo.pay(challenge(), config)
      refute Tempo.supports_challenge?(challenge(), config)
    end

    test "refuses a charge in a currency outside the allowlist, and every charge for an empty list" do
      assert {:error, {:currency_not_allowed, @token}} =
               Tempo.pay(challenge(), capped(%{currencies: [@path_usd]}))

      assert {:error, {:currency_not_allowed, @token}} = Tempo.pay(challenge(), capped(%{currencies: []}))
      refute Tempo.supports_challenge?(challenge(), capped(%{currencies: [@path_usd]}))
    end

    test "reports a chain pin mismatch before the currency, recipient and cap checks" do
      other_chain = challenge(method_details: %{"chainId" => 1})

      config =
        capped(%{currencies: [@path_usd], max_atomic_amount: 1, expected_recipients: [@split_recipient]})

      assert Tempo.pay(other_chain, config) == {:error, {:chain_id_mismatch, @chain_id, 1}}
      assert Tempo.rejection_reason(other_chain, config) == "chain ID mismatch: expected #{@chain_id}, got 1"
    end

    test "bounds integer, string and display-unit caps to uint256" do
      max = 2 ** 256 - 1

      for caps <- [
            %{max_atomic_amount: max},
            %{max_atomic_amount: "#{max}"},
            %{max_amount: "#{max}", decimals: 0}
          ] do
        assert Tempo.supports_challenge?(challenge(), capped(caps))
      end

      for value <- [max + 1, "#{max + 1}"] do
        assert Tempo.pay(challenge(), capped(%{max_atomic_amount: value})) ==
                 {:error, {:invalid_config, :max_atomic_amount}}
      end

      for {value, decimals} <- [{"#{max + 1}", 0}, {"#{max}", 1}] do
        assert Tempo.pay(challenge(), capped(%{max_amount: value, decimals: decimals})) ==
                 {:error, {:invalid_config, :max_amount}}
      end
    end

    test "pays a charge at the caps in an allowlisted currency" do
      stub_chain_id(@chain_id)
      config = capped(%{max_atomic_amount: 1250, max_amount: "0.001250000", decimals: 6})

      assert Tempo.supports_challenge?(challenge(), config)
      assert {:ok, credential} = Tempo.pay(challenge(), config)
      assert {:ok, _call} = payment_call(credential)
    end

    test "rejects caps without a currency allowlist and a max_amount that cannot be parsed exactly" do
      uncapped = provider_config()

      assert {:error, {:missing_config, :currencies}} = Tempo.pay(challenge(), Map.put(uncapped, :max_atomic_amount, 1))

      assert {:error, {:missing_config, :currencies}} =
               Tempo.pay(challenge(), Map.merge(uncapped, %{max_amount: "1", decimals: 6}))

      assert {:error, {:missing_config, :decimals}} = Tempo.pay(challenge(), capped(%{max_amount: "1"}))
      assert {:error, {:invalid_config, :decimals}} = Tempo.pay(challenge(), capped(%{max_amount: "1", decimals: -1}))

      for max_amount <- ["1.0000001", "abc", "-1", 1] do
        assert {:error, {:invalid_config, :max_amount}} =
                 Tempo.pay(challenge(), capped(%{max_amount: max_amount, decimals: 6}))
      end

      for max_atomic_amount <- [-1, "1.5", 1.5] do
        assert {:error, {:invalid_config, :max_atomic_amount}} =
                 Tempo.pay(challenge(), capped(%{max_atomic_amount: max_atomic_amount}))
      end

      for currencies <- ["0x20c0", [:token]] do
        assert {:error, {:invalid_config, :currencies}} = Tempo.pay(challenge(), capped(%{currencies: currencies}))
      end
    end
  end

  # refs/mppx/src/tempo/internal/simulation.ts `toClientError`; revert data as
  # in refs/mppx/src/tempo/internal/simulation.test.ts
  # (`SpendingLimitExceeded()` = 0x8a9e71ea, `InsufficientBalance(487, 20000,
  # token)` = 0x832f98b5…) and as Moderato returns it (JSON-RPC code 3).
  describe "pay/2 pre-signing simulation" do
    @spending_limit_exceeded "0x8a9e71ea"
    @insufficient_balance "0x832f98b5" <>
                            String.pad_leading("1e7", 64, "0") <>
                            String.pad_leading("4e20", 64, "0") <>
                            String.pad_leading("20c0000000000000000000000000000000000001", 64, "0")

    test "the selectors are the hashes of the Tempo error signatures" do
      for {data, signature} <- [
            {@spending_limit_exceeded, "SpendingLimitExceeded()"},
            {@insufficient_balance, "InsufficientBalance(uint256,uint256,address)"}
          ] do
        selector = signature |> Onchain.Hash.keccak() |> binary_part(0, 4) |> Base.encode16(case: :lower)
        assert String.starts_with?(data, "0x" <> selector)
      end
    end

    test "returns spending_limit_exceeded instead of signing when the simulation reverts with SpendingLimitExceeded" do
      stub_simulation(%{"error" => %{"code" => 3, "message" => "execution reverted", "data" => @spending_limit_exceeded}})
      {:ok, address} = Onchain.Signer.address_from_key(Base.decode16!(@private_key))

      assert Tempo.pay(challenge(), provider_config()) == {:error, {:spending_limit_exceeded, %{account: address}}}

      sponsored = challenge(method_details: %{"chainId" => @chain_id, "feePayer" => true})
      assert Tempo.pay(sponsored, provider_config()) == {:error, {:spending_limit_exceeded, %{account: address}}}
    end

    test "returns insufficient_balance instead of signing when the simulation reverts with InsufficientBalance" do
      stub_simulation(%{"error" => %{"code" => 3, "message" => "execution reverted", "data" => @insufficient_balance}})
      {:ok, address} = Onchain.Signer.address_from_key(Base.decode16!(@private_key))

      assert Tempo.pay(challenge(), provider_config()) ==
               {:error,
                {:insufficient_balance,
                 %{
                   reason: "#{address} holds 487 of token #{@token}, but the payment requires 20000",
                   available: 487,
                   required: 20_000,
                   token: @token
                 }}}

      route = challenge(method_details: %{"chainId" => @chain_id, "machineTokenEnabled" => true})
      assert {:error, {:insufficient_balance, %{available: 487}}} = Tempo.pay(route, provider_config())
    end

    test "simulates the payment calls from the payer with zero fee fields and no fee token" do
      test_pid = self()
      stub_simulation(%{"result" => "0x"}, &send(test_pid, {:simulated, &1}))
      {:ok, address} = Onchain.Signer.address_from_key(Base.decode16!(@private_key))

      assert {:ok, credential} = Tempo.pay(challenge(), provider_config())
      assert {:ok, tx} = Transaction.deserialize(credential.payload["signature"])
      assert [%{to: to, input: input}] = tx.calls

      assert_received {:simulated, [request, "latest"]}
      refute_received {:simulated, _again}

      assert request == %{
               "from" => address,
               "calls" => [
                 %{
                   "to" => "0x" <> Base.encode16(to, case: :lower),
                   "value" => "0x0",
                   "input" => "0x" <> Base.encode16(input, case: :lower)
                 }
               ],
               "maxFeePerGas" => "0x0",
               "maxPriorityFeePerGas" => "0x0",
               "nonceKey" => "0x" <> String.duplicate("f", 64),
               "validBefore" => "0x" <> String.downcase(Integer.to_string(tx_valid_before(tx), 16))
             }
    end

    # refs/mppx/src/tempo/internal/simulation.ts `getRevertData` reads
    # `error.data` and `error.data.data`.
    test "reads the revert data nested in error.data.data" do
      {:ok, address} = Onchain.Signer.address_from_key(Base.decode16!(@private_key))

      stub_simulation(%{
        "error" => %{"code" => 3, "message" => "reverted", "data" => %{"data" => @spending_limit_exceeded}}
      })

      assert Tempo.pay(challenge(), provider_config()) == {:error, {:spending_limit_exceeded, %{account: address}}}

      stub_simulation(%{"error" => %{"code" => 3, "message" => "reverted", "data" => %{"data" => @insufficient_balance}}})

      assert {:error, {:insufficient_balance, %{available: 487, required: 20_000, token: @token}}} =
               Tempo.pay(challenge(), provider_config())
    end

    # refs/mppx/src/tempo/internal/simulation.ts `run` rethrows any error it
    # cannot type, so nothing is signed.
    test "any other failed simulation stops the payment with the node's error" do
      for error <- [
            %{"code" => 3, "message" => "execution reverted", "data" => "0xfc1faa65" <> String.duplicate("0", 64)},
            %{"code" => 3, "message" => "execution reverted", "data" => "0x832f98b5"},
            %{"code" => -32_000, "message" => "node busy"},
            %{"code" => 3, "message" => "execution reverted", "data" => %{"data" => 1}}
          ] do
        stub_simulation(%{"error" => error})
        assert Tempo.pay(challenge(), provider_config()) == {:error, {:simulation_failed, error}}

        sponsored = challenge(method_details: %{"chainId" => @chain_id, "feePayer" => true})
        assert Tempo.pay(sponsored, provider_config()) == {:error, {:simulation_failed, error}}
      end
    end

    test "a simulation answer without a result stops the payment" do
      stub_simulation(%{})
      assert Tempo.pay(challenge(), provider_config()) == {:error, {:simulation_failed, 200}}

      Req.Test.stub(__MODULE__, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)

        case Jason.decode!(body) do
          %{"method" => "eth_call"} ->
            conn |> Plug.Conn.put_status(503) |> Req.Test.json(%{"result" => "0x"})

          request ->
            Req.Test.json(conn, %{"jsonrpc" => "2.0", "id" => request["id"], "result" => "0xa5bf"})
        end
      end)

      config = Map.update!(provider_config(), :req_options, &Keyword.put(&1, :retry, false))
      assert Tempo.pay(challenge(), config) == {:error, {:simulation_failed, 503}}
    end

    test "a simulation the node cannot be reached for stops the payment" do
      Req.Test.stub(__MODULE__, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)

        case Jason.decode!(body) do
          %{"method" => "eth_call"} ->
            Req.Test.transport_error(conn, :econnrefused)

          request ->
            Req.Test.json(conn, %{"jsonrpc" => "2.0", "id" => request["id"], "result" => "0xa5bf"})
        end
      end)

      config = Map.update!(provider_config(), :req_options, &Keyword.put(&1, :retry, false))

      assert {:error, {:simulation_failed, %Req.TransportError{reason: :econnrefused}}} =
               Tempo.pay(challenge(), config)
    end

    test "a nonce_key or valid_before that is not a non-negative integer is an error, not a raise" do
      stub_simulation(%{"result" => "0x"}, fn _params -> flunk("simulated with an invalid config") end)

      for key <- [:nonce_key, :valid_before], value <- ["1", 1.5, -1, :max] do
        opts = [{key, value}, rpc_url: "https://moderato.invalid", req_options: [plug: {Req.Test, __MODULE__}]]
        assert Simulation.check([], @recipient, opts) == {:error, {:invalid_config, key}}

        assert Tempo.pay(%{challenge() | expires: nil}, Map.put(provider_config(), key, value)) ==
                 {:error, {:invalid_config, key}}
      end
    end

    test "refuses an unsponsored charge whose challenge expires during the simulation" do
      expires = DateTime.shift(DateTime.utc_now(), second: 1)

      stub_simulation(%{"result" => "0x"}, fn _params ->
        Process.sleep(max(DateTime.diff(expires, DateTime.utc_now(), :millisecond), 0) + 5)
      end)

      assert Tempo.pay(challenge(expires: DateTime.to_iso8601(expires)), provider_config()) ==
               {:error, :payment_expired}
    end

    test "a sponsored charge leaves the fee token empty without reading a balance" do
      stub_balances(@chain_id, %{})
      details = %{"chainId" => @chain_id, "feePayer" => true}

      assert {:ok, credential} = Tempo.pay(challenge(currency: @path_usd, method_details: details), provider_config())
      assert {:ok, tx} = Transaction.deserialize(credential.payload["signature"])
      assert Transaction.fee_token_empty?(tx)
      assert balance_reads() == []
    end
  end

  describe "zero-amount proof realm" do
    test "signs a proof when the realm is the request hostname, ignoring case and port" do
      config = Map.put(provider_config(), :request_url, "https://PAYMENTS.Example.com:8443/resource")

      assert {:ok, %{payload: %{"type" => "proof"}}} = Tempo.pay(challenge(amount: "0"), config)
    end

    test "refuses a proof for a realm that is not the request hostname before any RPC call" do
      Req.Test.stub(__MODULE__, fn conn -> Req.Test.transport_error(conn, :econnrefused) end)
      config = Map.put(provider_config(), :request_url, "https://other.example/resource")

      assert {:error, {:untrusted_proof_realm, @realm, "https://other.example"}} =
               Tempo.pay(challenge(amount: "0"), config)
    end

    test "refuses a realm that names the request host with a port" do
      config = Map.put(provider_config(), :request_url, "http://localhost:4402/resource")

      assert {:error, {:untrusted_proof_realm, "localhost:4402", "http://localhost:4402"}} =
               Tempo.pay(challenge(amount: "0", realm: "localhost:4402"), config)
    end

    test "signs a proof for a realm pinned to the request origin" do
      config =
        Map.merge(provider_config(), %{
          request_url: "https://api.example.com/pay",
          trusted_tempo_proof_realms: %{"https://API.example.com:443/" => "MPP Payment"}
        })

      assert {:ok, %{payload: %{"type" => "proof"}}} = Tempo.pay(challenge(amount: "0", realm: "MPP Payment"), config)
    end

    test "accepts origin pins as a list of tuples" do
      config =
        Map.merge(provider_config(), %{
          request_url: "https://api.example.com/pay",
          trusted_tempo_proof_realms: [{"https://api.example.com", "MPP Payment"}]
        })

      assert {:ok, %{payload: %{"type" => "proof"}}} = Tempo.pay(challenge(amount: "0", realm: "MPP Payment"), config)
    end

    test "refuses a pin for another origin, scheme, port, or realm" do
      for {pins, request_url} <- [
            {%{"https://api.example.com" => "MPP Payment"}, "https://other.example/pay"},
            {%{"http://api.example.com" => "MPP Payment"}, "https://api.example.com/pay"},
            {%{"https://api.example.com:8443" => "MPP Payment"}, "https://api.example.com/pay"},
            {%{"https://api.example.com" => "mpp payment"}, "https://api.example.com/pay"},
            {["MPP Payment"], "https://api.example.com/pay"}
          ] do
        config = Map.merge(provider_config(), %{request_url: request_url, trusted_tempo_proof_realms: pins})
        origin = request_url |> URI.parse() |> Map.put(:path, nil) |> URI.to_string()

        assert {:error, {:untrusted_proof_realm, "MPP Payment", ^origin}} =
                 Tempo.pay(challenge(amount: "0", realm: "MPP Payment"), config)
      end
    end

    test "compares a WebSocket request URL as its HTTP origin" do
      host_config = Map.put(provider_config(), :request_url, "wss://#{@realm}/rpc")
      assert {:ok, %{payload: %{"type" => "proof"}}} = Tempo.pay(challenge(amount: "0"), host_config)

      pinned_config =
        Map.merge(provider_config(), %{
          request_url: "wss://api.example.com/rpc",
          trusted_tempo_proof_realms: %{"https://api.example.com" => "MPP Payment"}
        })

      assert {:ok, %{payload: %{"type" => "proof"}}} =
               Tempo.pay(challenge(amount: "0", realm: "MPP Payment"), pinned_config)

      plain_config = Map.put(pinned_config, :request_url, "ws://api.example.com/rpc")

      assert {:error, {:untrusted_proof_realm, "MPP Payment", "http://api.example.com"}} =
               Tempo.pay(challenge(amount: "0", realm: "MPP Payment"), plain_config)
    end

    test "refuses a proof without a request URL unless the realm is listed as trusted" do
      config = Map.delete(provider_config(), :request_url)

      assert {:error, {:untrusted_proof_realm, @realm, nil}} = Tempo.pay(challenge(amount: "0"), config)

      assert {:error, {:untrusted_proof_realm, @realm, nil}} =
               Tempo.pay(challenge(amount: "0"), Map.put(config, :request_url, nil))

      origin_pinned = Map.put(config, :trusted_tempo_proof_realms, %{"https://#{@realm}" => @realm})
      assert {:error, {:untrusted_proof_realm, @realm, nil}} = Tempo.pay(challenge(amount: "0"), origin_pinned)

      trusted = Map.put(config, :trusted_tempo_proof_realms, [@realm])
      assert {:ok, %{payload: %{"type" => "proof"}}} = Tempo.pay(challenge(amount: "0"), trusted)
    end

    test "rejects malformed trusted realms and request URLs" do
      for pins <- [%{"api.example.com" => "MPP Payment"}, %{"ftp://api.example.com" => "x"}, [:realm], "realm"] do
        config = Map.put(provider_config(), :trusted_tempo_proof_realms, pins)

        assert {:error, {:invalid_config, :trusted_tempo_proof_realms}} = Tempo.pay(challenge(amount: "0"), config)
      end

      for request_url <- ["not a url", "ftp://#{@realm}/file", 42] do
        config = Map.put(provider_config(), :request_url, request_url)

        assert {:error, {:invalid_config, :request_url}} = Tempo.pay(challenge(amount: "0"), config)
      end
    end

    test "does not apply to non-zero charges without presenter binding" do
      for config <- [
            Map.delete(provider_config(), :request_url),
            Map.put(provider_config(), :request_url, "https://other.example/resource")
          ] do
        assert {:ok, %{payload: %{"type" => "transaction"}}} = Tempo.pay(challenge(), config)
      end
    end

    test "applies to the presenter signature of a presenter-bound transaction" do
      Req.Test.stub(__MODULE__, fn conn -> Req.Test.transport_error(conn, :econnrefused) end)
      bound = challenge(method_details: %{"chainId" => @chain_id, "presenterBinding" => true})

      assert {:error, {:untrusted_proof_realm, @realm, "https://other.example"}} =
               Tempo.pay(bound, Map.put(provider_config(), :request_url, "https://other.example/resource"))

      assert {:error, {:untrusted_proof_realm, @realm, nil}} =
               Tempo.pay(bound, Map.delete(provider_config(), :request_url))
    end

    test "signs a presenter-bound transaction for the request host or a trusted realm" do
      bound = challenge(method_details: %{"chainId" => @chain_id, "presenterBinding" => true})

      for config <- [
            provider_config(),
            Map.merge(provider_config(), %{
              request_url: "https://other.example/resource",
              trusted_tempo_proof_realms: %{"https://other.example" => @realm}
            }),
            provider_config() |> Map.delete(:request_url) |> Map.put(:trusted_tempo_proof_realms, [@realm])
          ] do
        assert {:ok, %{payload: %{"type" => "transaction", "presenterSignature" => _}}} = Tempo.pay(bound, config)
      end
    end
  end

  describe "expected_recipients" do
    test "refuses an unlisted primary recipient on the transaction path before signing" do
      Req.Test.stub(__MODULE__, fn conn -> Req.Test.transport_error(conn, :econnrefused) end)
      config = allowlist_config([@split_recipient])

      assert {:error, {:unexpected_primary_recipient, @recipient}} = Tempo.pay(challenge(), config)
    end

    test "refuses an unlisted primary recipient on the zero-amount proof path before signing" do
      Req.Test.stub(__MODULE__, fn conn -> Req.Test.transport_error(conn, :econnrefused) end)
      config = allowlist_config([@split_recipient])

      assert {:error, {:unexpected_primary_recipient, @recipient}} =
               Tempo.pay(challenge(amount: "0"), config)
    end

    test "refuses a split recipient outside the allowlist before signing" do
      Req.Test.stub(__MODULE__, fn conn -> Req.Test.transport_error(conn, :econnrefused) end)
      outsider = "0x4444444444444444444444444444444444444444"

      challenge =
        challenge(
          method_details: %{
            "chainId" => @chain_id,
            "splits" => [%{"recipient" => outsider, "amount" => "1"}]
          }
        )

      assert {:error, {:unexpected_split_recipient, ^outsider}} =
               Tempo.pay(challenge, allowlist_config([@recipient]))
    end

    test "rejects a config listing only split recipients as a missing primary" do
      Req.Test.stub(__MODULE__, fn conn -> Req.Test.transport_error(conn, :econnrefused) end)

      challenge =
        challenge(
          method_details: %{
            "chainId" => @chain_id,
            "splits" => [%{"recipient" => @split_recipient, "amount" => "1"}]
          }
        )

      assert {:error, {:unexpected_primary_recipient, @recipient}} =
               Tempo.pay(challenge, allowlist_config([@split_recipient]))
    end

    test "compares allowlist addresses case-insensitively" do
      challenge = challenge(recipient: @lower_recipient)

      assert {:ok, credential} = Tempo.pay(challenge, allowlist_config([@mixed_recipient]))
      assert %{"type" => "transaction"} = credential.payload
    end

    test "declines split payments even when every recipient is allowlisted" do
      challenge =
        challenge(
          method_details: %{
            "chainId" => @chain_id,
            "splits" => [%{"recipient" => @split_recipient, "amount" => "1"}]
          }
        )

      assert {:error, :unsupported_splits} = Tempo.pay(challenge, allowlist_config([@recipient, @split_recipient]))
    end

    test "rejects malformed expected_recipients at config parse" do
      assert {:error, {:invalid_config, :expected_recipients}} =
               Tempo.pay(challenge(), Map.put(provider_config(), :expected_recipients, @recipient))

      assert {:error, {:invalid_config, :expected_recipients}} =
               Tempo.pay(challenge(), Map.put(provider_config(), :expected_recipients, ["not-an-address"]))
    end

    test "refuses a missing or invalid primary recipient before signing" do
      Req.Test.stub(__MODULE__, fn conn -> Req.Test.transport_error(conn, :econnrefused) end)

      assert {:error, {:unexpected_primary_recipient, "not-an-address"}} =
               Tempo.pay(challenge(recipient: "not-an-address"), allowlist_config([@recipient]))
    end

    test "refuses a split entry that omits recipient before signing" do
      Req.Test.stub(__MODULE__, fn conn -> Req.Test.transport_error(conn, :econnrefused) end)

      challenge =
        challenge(method_details: %{"chainId" => @chain_id, "splits" => [%{"amount" => "1"}]})

      assert {:error, {:unexpected_split_recipient, nil}} =
               Tempo.pay(challenge, allowlist_config([@recipient]))
    end
  end

  defp challenge(opts \\ []) do
    amount = Keyword.get(opts, :amount, "1250")
    details = Keyword.get(opts, :method_details, %{"chainId" => @chain_id})
    recipient = Keyword.get(opts, :recipient, @recipient)
    expires = Keyword.get(opts, :expires, Expires.minutes(5))

    {:ok, charge} =
      Charge.new(
        amount: amount,
        currency: Keyword.get(opts, :currency, @token),
        recipient: recipient,
        method_details: details
      )

    request = charge |> Charge.to_request() |> Jason.encode!() |> Base.url_encode64(padding: false)

    %Challenge{
      id: @challenge_id,
      realm: Keyword.get(opts, :realm, @realm),
      method: "tempo",
      intent: "charge",
      request: request,
      expires: expires
    }
  end

  defp challenge_with_amount(amount) do
    request =
      %{
        "amount" => amount,
        "currency" => @token,
        "recipient" => @recipient,
        "methodDetails" => %{"chainId" => @chain_id}
      }
      |> Jason.encode!()
      |> Base.url_encode64(padding: false)

    %{challenge() | request: request}
  end

  defp provider_config do
    %{
      private_key: @private_key,
      rpc_url: "https://moderato.invalid",
      expected_chain_id: @chain_id,
      client_id: @client_id,
      nonce: 0,
      gas_limit: @gas_limit,
      req_options: [plug: {Req.Test, __MODULE__}],
      request_url: "https://#{@realm}/resource"
    }
  end

  defp allowlist_config(recipients) do
    Map.put(provider_config(), :expected_recipients, recipients)
  end

  defp subscription_challenge(opts \\ []) do
    method_details =
      Keyword.get(opts, :method_details, %{
        "accessKey" => %{
          "accessKeyAddress" => SubscriptionHelpers.access_address(),
          "keyType" => "secp256k1"
        },
        "chainId" => @chain_id
      })

    subscription =
      SubscriptionHelpers.subscription(
        subscription_expires:
          DateTime.utc_now()
          |> DateTime.truncate(:second)
          |> DateTime.shift(day: 30)
          |> DateTime.to_iso8601(),
        method_details: method_details
      )

    request = subscription |> Subscription.to_request() |> Jason.encode!() |> Base.url_encode64(padding: false)

    %Challenge{
      id: Keyword.get(opts, :id, SubscriptionHelpers.challenge_id()),
      realm: @realm,
      method: "tempo",
      intent: "subscription",
      request: request,
      expires: Expires.minutes(5)
    }
  end

  defp wallet_provider_config do
    %{
      wallet_rpc_url: "https://wallet.invalid",
      req_options: [plug: {Req.Test, __MODULE__}]
    }
  end

  defp decode_challenge_request(challenge) do
    {:ok, json} = Base.url_decode64(challenge.request, padding: false)
    Jason.decode!(json)
  end

  defp fingerprint(value, byte_count) do
    binary_part(Onchain.Hash.keccak(value), 0, byte_count)
  end

  defp payment_call(credential) do
    {:ok, tx} = Transaction.deserialize(credential.payload["signature"])

    Transaction.find_payment_call(tx, @token,
      amount: "1250",
      recipient: @recipient
    )
  end

  defp tx_valid_before(%Transaction{valid_before: valid_before}), do: valid_before

  # Mainnet RPC: eth_chainId answers 4217 and balanceOf answers `balance`.
  defp stub_mainnet_mach_balance(balance, on_balance_read \\ fn -> :ok end) do
    Req.Test.stub(__MODULE__, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      request = Jason.decode!(body)

      result =
        case request["method"] do
          "eth_chainId" ->
            "0x1079"

          "eth_call" ->
            # A balanceOf read names the token in `to`; the pre-signing
            # simulation sends `calls`.
            if match?([%{"to" => _token} | _block], request["params"]), do: on_balance_read.()
            "0x" <> (balance |> Integer.to_string(16) |> String.pad_leading(64, "0"))
        end

      Req.Test.json(conn, %{"jsonrpc" => "2.0", "id" => request["id"], "result" => result})
    end)
  end

  # Pays the challenge and returns the fee token of the signed transaction.
  defp fee_token_paid(challenge_opts, config \\ %{}) do
    assert {:ok, credential} = Tempo.pay(challenge(challenge_opts), Map.merge(provider_config(), config))

    assert {:ok, %Transaction{fee_token: <<fee_token::binary-size(20)>>}} =
             Transaction.deserialize(credential.payload["signature"])

    Enum.find(
      [@path_usd, @ousd, @usdc_e, @token],
      "0x" <> Base.encode16(fee_token, case: :lower),
      &Onchain.Address.equal?(&1, "0x" <> Base.encode16(fee_token, case: :lower))
    )
  end

  # RPC that serves `chain_id` and answers balanceOf per token: an integer
  # balance, or `:error` for a JSON-RPC error. A token missing from `balances`
  # fails the test. Each read is reported to the test process, in order.
  defp stub_balances(chain_id, balances) do
    test_pid = self()
    by_token = Map.new(balances, fn {token, balance} -> {String.downcase(token), {token, balance}} end)

    Req.Test.stub(__MODULE__, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      request = Jason.decode!(body)

      answer =
        case request do
          %{"method" => "eth_call", "params" => [%{"to" => to} | _block]} ->
            {token, balance} = Map.fetch!(by_token, String.downcase(to))
            send(test_pid, {:balance_read, token})
            balance_answer(balance)

          _other ->
            %{"result" => "0x" <> Integer.to_string(chain_id, 16)}
        end

      Req.Test.json(conn, Map.merge(%{"jsonrpc" => "2.0", "id" => request["id"]}, answer))
    end)
  end

  defp balance_answer(:error), do: %{"error" => %{"code" => -32_000, "message" => "balance read failed"}}

  defp balance_answer(balance),
    do: %{"result" => "0x" <> (balance |> Integer.to_string(16) |> String.pad_leading(64, "0"))}

  defp balance_reads do
    receive do
      {:balance_read, token} -> [token | balance_reads()]
    after
      0 -> []
    end
  end

  # RPC that serves the test chain and answers the pre-signing simulation
  # (`eth_call`) with `answer`, reporting its params to `on_simulation`.
  defp stub_simulation(answer, on_simulation \\ fn _params -> :ok end) do
    Req.Test.stub(__MODULE__, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      request = Jason.decode!(body)

      answer =
        case request do
          %{"method" => "eth_call", "params" => params} ->
            on_simulation.(params)
            answer

          _other ->
            %{"result" => "0x" <> Integer.to_string(@chain_id, 16)}
        end

      Req.Test.json(conn, Map.merge(%{"jsonrpc" => "2.0", "id" => request["id"]}, answer))
    end)
  end

  defp stub_chain_id(chain_id) do
    Req.Test.stub(__MODULE__, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      request = Jason.decode!(body)

      Req.Test.json(conn, %{
        "jsonrpc" => "2.0",
        "id" => request["id"],
        "result" => "0x" <> Integer.to_string(chain_id, 16)
      })
    end)
  end
end
