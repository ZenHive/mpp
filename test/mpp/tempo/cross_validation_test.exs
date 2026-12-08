defmodule MPP.Tempo.CrossValidationTest do
  @moduledoc """
  Cross-validates our Elixir Tempo implementation against the canonical ox/tempo
  TypeScript SDK via QuickBEAM.

  Two types of cross-validation:
  1. **Constants** — hardcoded addresses, selectors, ABIs match viem/tempo source
  2. **Transaction encoding** — our RLP bytes round-trip through ox/tempo's
     TxEnvelopeTempo.deserialize/serialize, proving byte-level compatibility

  These tests are deterministic but require a JS toolchain (QuickBEAM + node +
  npm packages `ox` and `viem` + npx/esbuild for bundling). They are excluded from
  the documented offline/cold check gate by default via ExUnit config (same
  pattern as :integration), so that gate stays green on a cold checkout with no
  node_modules. They are NOT unexecuted: `.github/workflows/cross-validation.yml`
  runs them nightly with the toolchain installed. Opt in locally with
  `--include cross_validation` when the toolchain is available (e.g. after
  `npm install ox viem` or `mix npm.install`).

  ## Required test dependencies (for --include cross_validation)

    * `quickbeam` — JS runtime for the BEAM
    * `ox` npm package — TypeScript SDK with TxEnvelopeTempo
    * `viem` npm package — TypeScript SDK with Tempo ABIs/addresses
    * `npx` + `esbuild` — bundles ox/tempo into QuickBEAM-loadable IIFE
  """

  use ExUnit.Case, async: true

  alias MPP.Methods.Tempo.KeyAuthorization
  alias MPP.Test.OxTempoBundle
  alias MPP.Test.SubscriptionHelpers

  # Excluded from the default offline gate (cold check, precommit) because it
  # requires the gitignored JS toolchain (node_modules/ox, node_modules/viem,
  # npx esbuild); the cross-validation workflow installs that toolchain and runs
  # this suite nightly. Opt in locally with `mix test.json --include
  # cross_validation` (or `mix test --include cross_validation`) when the
  # toolchain is set up. Mirrors :integration handling.
  alias Onchain.Hash
  alias Onchain.Signer.Secp256k1
  alias Onchain.Tempo.Transaction
  alias Onchain.Tempo.Transaction.Builder, as: TempoTxBuilder

  @moduletag :cross_validation

  # Our hardcoded values (must match canonical viem/tempo source).
  @stablecoin_dex_hex "0xdec0000000000000000000000000000000000000"

  # Function signature -> keccak256 first 4 bytes (hex)
  @expected_selectors %{
    "transfer" => "a9059cbb",
    "transferWithMemo" => "95777d59",
    "approve" => "095ea7b3",
    "swapExactAmountOut" => "f0122b75"
  }

  # Canonical function signatures (must match viem/tempo ABI definitions).
  @canonical_signatures %{
    "transfer" => "transfer(address,uint256)",
    "transferWithMemo" => "transferWithMemo(address,uint256,bytes32)",
    "approve" => "approve(address,uint256)",
    "swapExactAmountOut" => "swapExactAmountOut(address,address,uint128,uint128)"
  }

  describe "viem/tempo constant cross-validation" do
    setup :start_quickbeam

    test "stablecoinDex address matches viem/tempo", %{rt: rt} do
      # Evaluate only the `stablecoinDex` declaration: QuickBEAM doesn't support
      # ESM syntax, and the module's other constants import from `ox`.
      source = File.read!("node_modules/viem/_esm/tempo/Addresses.js")

      assert [declaration] = Regex.run(~r/^export const stablecoinDex = '0x[0-9a-fA-F]{40}';$/m, source),
             "viem/tempo Addresses.js no longer declares stablecoinDex as a literal address"

      addresses_js = strip_esm_exports(declaration)

      # `const` declarations aren't globals -- assign to globalThis after loading
      {:ok, _} = QuickBEAM.eval(rt, addresses_js <> "\nglobalThis._dex = stablecoinDex;")
      {:ok, dex_from_js} = QuickBEAM.get_global(rt, "_dex")

      assert is_binary(dex_from_js),
             "Expected string from viem/tempo stablecoinDex, got: #{inspect(dex_from_js)}"

      assert String.downcase(dex_from_js) == @stablecoin_dex_hex,
             "stablecoinDex mismatch: viem/tempo=#{dex_from_js}, ours=#{@stablecoin_dex_hex}"
    end

    test "selectors match keccak256 of canonical function signatures" do
      for {name, signature} <- @canonical_signatures do
        computed = keccak_selector(signature)
        expected = @expected_selectors[name]

        assert computed == expected,
               "#{name} selector mismatch: keccak(#{signature})=#{computed}, hardcoded=#{expected}"
      end
    end

    # Scope contract (Task 67): this module is tagged :cross_validation and is
    # therefore skipped by default in cold/offline checks (test_helper.exs +
    # precommit alias + CI), so a fresh checkout runs the gate command cleanly.
    # The suite is exercised by the nightly cross-validation workflow and by an
    # explicit --only cross_validation run when the JS toolchain (viem/ox) is
    # present. This is a comment, not a test: a bare `assert true` proves no
    # behavior and would keep the selected suite non-empty even if every
    # meaningful test in it disappeared.

    test "function signatures match viem/tempo ABI definitions", %{rt: rt} do
      abis_js =
        "node_modules/viem/_esm/tempo/Abis.js"
        |> File.read!()
        |> strip_esm_exports()

      {:ok, _} = QuickBEAM.eval(rt, abis_js)

      # Extract function signatures from viem's tip20 ABI
      {:ok, tip20_sigs} =
        QuickBEAM.eval(rt, """
          tip20
            .filter(x => x.type === 'function')
            .map(x => x.name + '(' + x.inputs.map(i => i.type).join(',') + ')')
        """)

      assert @canonical_signatures["transfer"] in tip20_sigs,
             "transfer signature not found in viem/tempo tip20 ABI"

      assert @canonical_signatures["transferWithMemo"] in tip20_sigs,
             "transferWithMemo signature not found in viem/tempo tip20 ABI"

      assert @canonical_signatures["approve"] in tip20_sigs,
             "approve signature not found in viem/tempo tip20 ABI"

      # swapExactAmountOut is on stablecoinDex ABI, not tip20
      {:ok, dex_sigs} =
        QuickBEAM.eval(rt, """
          stablecoinDex
            .filter(x => x.type === 'function')
            .map(x => x.name + '(' + x.inputs.map(i => i.type).join(',') + ')')
        """)

      assert @canonical_signatures["swapExactAmountOut"] in dex_sigs,
             "swapExactAmountOut signature not found in viem/tempo stablecoinDex ABI"
    end
  end

  describe "TxEnvelopeTempo transaction cross-validation" do
    setup :start_quickbeam_with_ox_tempo

    test "Elixir->JS: unsigned transfer deserializes correctly in ox/tempo", %{rt: rt} do
      hex = build_unsigned_transfer_hex(chain_id: 42_431, nonce: 1, gas: 200_000)

      # Our Elixir parser
      {:ok, elixir_tx} = Transaction.deserialize(hex)
      assert elixir_tx.chain_id == 42_431
      assert [_] = elixir_tx.calls

      # ox/tempo TypeScript parser
      js_tx = js_deserialize!(rt, hex)
      assert js_tx["chainId"] == 42_431
      assert js_tx["type"] == "tempo"
      assert js_tx["gas"] == "200000"
      assert js_tx["nonce"] == "1"
      assert [_] = js_tx["calls"]

      # Cross-validate: call targets match
      [elixir_call] = elixir_tx.calls
      [js_call] = js_tx["calls"]

      assert String.downcase("0x" <> Base.encode16(elixir_call.to)) ==
               String.downcase(js_call["to"]),
             "Call target mismatch between Elixir and ox/tempo"
    end

    test "Elixir->JS: fee payer placeholder (0x00) round-trips", %{rt: rt} do
      hex = build_fee_payer_placeholder_hex(chain_id: 42_431, nonce: 5)

      {:ok, elixir_tx} = Transaction.deserialize(hex)
      assert elixir_tx.chain_id == 42_431

      js_tx = js_deserialize!(rt, hex)
      assert js_tx["chainId"] == 42_431
      # ox/tempo sets feePayerSignature to null for 0x00 placeholder
      assert js_tx["feePayerSignature"] == nil
    end

    test "JS->Elixir: ox/tempo serialize produces bytes our parser accepts", %{rt: rt} do
      # Build a tx in ox/tempo's serialize, then parse with our Elixir deserializer
      {:ok, hex} =
        QuickBEAM.eval(rt, """
          const envelope = {
            chainId: 42431,
            type: 'tempo',
            maxFeePerGas: 25000000000n,
            maxPriorityFeePerGas: 1000000000n,
            gas: 200000n,
            nonce: 3n,
            nonceKey: 0n,
            calls: [{
              to: '0x70997970c51812dc3a010c7d01b50e0d17dc79c8',
              value: 1000000000000000000n,
              data: '0x'
            }]
          };
          const signature = OxSecp256k1.sign({
            payload: TxET.getSignPayload(envelope),
            privateKey: '0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80'
          });
          TxET.serialize({ ...envelope, signature });
        """)

      assert String.starts_with?(hex, "0x76"),
             "Expected 0x76 prefix, got: #{String.slice(hex, 0, 4)}"

      {:ok, elixir_tx} = Transaction.deserialize(hex)
      assert elixir_tx.chain_id == 42_431
      assert [_] = elixir_tx.calls
    end

    test "Elixir->JS->Elixir: full round-trip preserves bytes", %{rt: rt} do
      # Build in Elixir -> deserialize in JS -> re-serialize in JS -> compare hex
      hex = build_unsigned_transfer_hex(chain_id: 1, nonce: 0, gas: 21_000)

      {:ok, reserialized} =
        QuickBEAM.eval(rt, """
          const _rtTx = TxET.deserialize('#{hex}');
          TxET.serialize(_rtTx);
        """)

      assert String.downcase(reserialized) == String.downcase(hex),
             "Round-trip hex mismatch:\n  original:     #{hex}\n  reserialized: #{reserialized}"
    end

    test "Elixir->JS: multi-call transaction fields match", %{rt: rt} do
      hex = build_multicall_hex(chain_id: 42_431, nonce: 10)

      {:ok, elixir_tx} = Transaction.deserialize(hex)
      assert [_, _] = elixir_tx.calls

      js_tx = js_deserialize!(rt, hex)
      assert [_, _] = js_tx["calls"]

      # Both parsers see same number of calls with same targets
      for {ex_call, js_call} <- Enum.zip(elixir_tx.calls, js_tx["calls"]) do
        assert String.downcase("0x" <> Base.encode16(ex_call.to)) ==
                 String.downcase(js_call["to"])
      end
    end

    test "protocol constants match ox/tempo", %{rt: rt} do
      {:ok, [serial_type, fee_magic]} =
        QuickBEAM.eval(rt, "[TxET.serializedType, TxET.feePayerMagic]")

      assert serial_type == "0x76", "serializedType: expected 0x76, got #{serial_type}"
      assert fee_magic == "0x78", "feePayerMagic: expected 0x78, got #{fee_magic}"
    end
  end

  describe "encoding edge cases" do
    setup :start_quickbeam_with_ox_tempo

    test "zero-value fields round-trip (nonce=0, gas=0, maxFee=0, maxPriorityFee=0)", %{rt: rt} do
      hex = build_unsigned_transfer_hex(chain_id: 42_431, nonce: 0, gas: 0, max_fee: 0, max_priority_fee: 0)

      {:ok, elixir_tx} = Transaction.deserialize(hex)
      assert elixir_tx.chain_id == 42_431

      js_tx = js_deserialize!(rt, hex)
      assert js_tx["chainId"] == 42_431
      # ox/tempo: nonce=0 -> "0" (present, special-cased), gas=0 -> absent
      assert js_tx["nonce"] == "0"
      assert js_tx["gas"] == nil

      assert_js_round_trip!(rt, hex)
    end

    test "large BigInt values (near uint256 max) round-trip", %{rt: rt} do
      large_amount = Bitwise.bsl(1, 255) - 1
      hex = build_unsigned_transfer_hex(chain_id: 1, nonce: 1, gas: 21_000, amount: large_amount)

      {:ok, elixir_tx} = Transaction.deserialize(hex)
      assert [_] = elixir_tx.calls

      js_tx = js_deserialize!(rt, hex)
      assert [_] = js_tx["calls"]

      assert_js_round_trip!(rt, hex)
    end

    test "empty calls list: both parsers reject", %{rt: rt} do
      hex = build_empty_calls_hex(chain_id: 42_431)

      assert {:error, "calls list cannot be empty"} = Transaction.deserialize(hex)

      {:ok, error_name} =
        QuickBEAM.eval(rt, """
          try {
            TxET.deserialize('#{hex}');
            'no_error';
          } catch(e) {
            e.name || 'UnknownError';
          }
        """)

      assert error_name =~ "CallsEmpty" or error_name =~ "Error",
             "Expected CallsEmptyError from ox/tempo, got: #{inspect(error_name)}"
    end

    test "transferWithMemo calldata (100-byte input) matches between parsers", %{rt: rt} do
      memo = :binary.copy(<<0xAB>>, 32)
      hex = build_transfer_with_memo_hex(chain_id: 42_431, nonce: 1, memo: memo)

      {:ok, elixir_tx} = Transaction.deserialize(hex)
      [elixir_call] = elixir_tx.calls
      assert byte_size(elixir_call.input) == 100

      js_tx = js_deserialize!(rt, hex)
      [js_call] = js_tx["calls"]

      elixir_data_hex = "0x" <> Base.encode16(elixir_call.input, case: :lower)
      assert String.downcase(elixir_data_hex) == String.downcase(js_call["data"])

      assert_js_round_trip!(rt, hex)
    end

    test "fee token present (non-empty) visible to both parsers", %{rt: rt} do
      fee_token = Base.decode16!("20c0000000000000000000000000000000000001", case: :lower)
      hex = build_with_fee_token_hex(chain_id: 42_431, nonce: 1, fee_token: fee_token)

      {:ok, elixir_tx} = Transaction.deserialize(hex)
      assert elixir_tx.chain_id == 42_431

      js_tx = js_deserialize!(rt, hex)
      expected_token_hex = "0x" <> Base.encode16(fee_token, case: :lower)

      assert String.downcase(js_tx["feeToken"]) == expected_token_hex,
             "Fee token mismatch: JS=#{js_tx["feeToken"]}, expected=#{expected_token_hex}"

      assert_js_round_trip!(rt, hex)
    end
  end

  describe "signed transaction cross-validation" do
    setup :start_quickbeam_with_ox_tempo

    test "signed tx: JS recovers correct sender address", %{rt: rt} do
      private_key_hex = "ac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80"

      {:ok, tx_hex} =
        TempoTxBuilder.build_signed_transfer(
          private_key: private_key_hex,
          token: "0xdec0000000000000000000000000000000000000",
          recipient: "0x70997970c51812dc3a010c7d01b50e0d17dc79c8",
          amount: 1_000_000,
          chain_id: 42_431,
          rpc_url: "unused",
          # Pin gas so the builder skips eth_estimateGas — rpc_url is a dummy
          # ("unused"); these are offline serialization-parity checks.
          gas_limit: 1_000_000,
          nonce: 1
        )

      js_tx = js_deserialize!(rt, tx_hex)

      {:ok, sender_bytes} = Secp256k1.get_address(Base.decode16!(private_key_hex, case: :lower))
      expected_sender = "0x" <> Base.encode16(sender_bytes, case: :lower)

      assert String.downcase(js_tx["from"]) == expected_sender,
             "Sender mismatch: JS recovered=#{js_tx["from"]}, expected=#{expected_sender}"
    end

    test "fee-payer co-signed tx: both signatures visible to JS", %{rt: rt} do
      sender_key_hex = "ac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80"
      fee_payer_key = Base.decode16!("59c6995e998f97a5a0044966f0945389dc9e86dae88c7a8412f4603b6b78690d", case: :lower)
      fee_token = Base.decode16!("20c0000000000000000000000000000000000001", case: :lower)

      {:ok, client_hex} =
        TempoTxBuilder.build_fee_payer_transfer(
          private_key: sender_key_hex,
          token: "0xdec0000000000000000000000000000000000000",
          recipient: "0x70997970c51812dc3a010c7d01b50e0d17dc79c8",
          amount: 1_000_000,
          chain_id: 42_431,
          rpc_url: "unused",
          # Pin gas so the builder skips eth_estimateGas — rpc_url is a dummy
          # ("unused"); these are offline serialization-parity checks.
          gas_limit: 1_000_000,
          nonce: 1
        )

      {:ok, tx} = Transaction.deserialize(client_hex)
      {:ok, cosigned_tx} = Transaction.cosign_fee_payer(tx, fee_payer_key, fee_token)
      cosigned_hex = cosigned_tx.raw

      js_tx = js_deserialize!(rt, cosigned_hex)

      {:ok, sender_bytes} = Secp256k1.get_address(Base.decode16!(sender_key_hex, case: :lower))
      expected_sender = "0x" <> Base.encode16(sender_bytes, case: :lower)

      assert String.downcase(js_tx["from"]) == expected_sender
      assert js_tx["feePayerSignature"] != nil, "Expected feePayerSignature to be present"
      assert is_map(js_tx["feePayerSignature"]), "Expected feePayerSignature to be an object"

      expected_token_hex = "0x" <> Base.encode16(fee_token, case: :lower)
      assert String.downcase(js_tx["feeToken"]) == expected_token_hex
    end
  end

  describe "JS->Elixir serialization" do
    setup :start_quickbeam_with_ox_tempo

    test "JS serialize with format 'feePayer' produces 0x78 prefix (rejected by our parser)", %{rt: rt} do
      {:ok, hex} =
        QuickBEAM.eval(rt, """
          const _fpKey = '0x59c6995e998f97a5a0044966f0945389dc9e86dae88c7a8412f4603b6b78690d';
          const _fpEnvelope = TxET.from({
            chainId: 42431,
            type: 'tempo',
            maxFeePerGas: 25000000000n,
            maxPriorityFeePerGas: 1000000000n,
            gas: 200000n,
            nonce: 1n,
            nonceKey: 0n,
            calls: [{
              to: '0x70997970c51812dc3a010c7d01b50e0d17dc79c8',
              value: 0n,
              data: '0xa9059cbb00000000000000000000000070997970c51812dc3a010c7d01b50e0d17dc79c80000000000000000000000000000000000000000000000000000000000000001'
            }]
          });
          const _fpPayload = TxET.getSignPayload(_fpEnvelope);
          const _fpSig = OxSecp256k1.sign({ payload: _fpPayload, privateKey: _fpKey });
          const _fpSigned = {
            ..._fpEnvelope,
            senderSignature: _fpSig,
            feePayerSignature: _fpSig,
            feeToken: '0x20c0000000000000000000000000000000000001'
          };
          TxET.serialize(_fpSigned, { format: 'feePayer' });
        """)

      assert String.starts_with?(hex, "0x78"),
             "Expected 0x78 prefix from feePayer format, got: #{String.slice(hex, 0, 4)}"

      assert {:error, message} = Transaction.deserialize(hex)
      assert message =~ "0x76", "Expected error mentioning 0x76, got: #{message}"
    end

    test "malformed keyAuthorization field: both parsers reject", %{rt: rt} do
      token = decode_hex!("0xdec0000000000000000000000000000000000000")
      recipient = decode_hex!("0x70997970c51812dc3a010c7d01b50e0d17dc79c8")
      selector = <<0xA9, 0x05, 0x9C, 0xBB>>
      calldata = selector <> <<0::96, recipient::binary, 1_000_000::unsigned-big-256>>
      call = [token, <<>>, calldata]

      fields = [
        encode_uint(42_431),
        encode_uint(1_000_000_000),
        encode_uint(25_000_000_000),
        encode_uint(200_000),
        [call],
        [],
        encode_uint(0),
        encode_uint(1),
        encode_uint(0),
        encode_uint(0),
        <<>>,
        <<>>,
        [],
        [<<1>>, <<2>>, <<3>>]
      ]

      hex = signed_hex(fields)

      # Both parsers validate the keyAuthorization tuple at index 13: the typed
      # onchain_tempo decoder rejects the dummy entry just as ox/tempo does.
      assert {:error, _reason} = Transaction.deserialize(hex)

      {:ok, error_name} =
        QuickBEAM.eval(rt, """
          try {
            TxET.deserialize('#{hex}');
            'no_error';
          } catch(e) {
            e.name || e.message || 'UnknownError';
          }
        """)

      assert error_name != "no_error",
             "Expected JS to reject dummy keyAuthorization, but it deserialized without error"
    end
  end

  describe "KeyAuthorization witness tuple cross-validation" do
    setup :start_quickbeam_with_ox_tempo

    test "Elixir verifies an ox-signed witness-bound authorization and matches the ox digest", %{rt: rt} do
      subscription = SubscriptionHelpers.subscription()
      challenge_id = SubscriptionHelpers.challenge_id()
      witness = SubscriptionHelpers.challenge_witness(challenge_id)
      expiry = expiry_unix(subscription.subscription_expires)
      root_key = "0x" <> SubscriptionHelpers.root_private_key()
      witness_hex = hex(witness)

      {:ok, serialized} =
        QuickBEAM.eval(rt, """
          const authorization = OxKeyAuthorization.from({
            address: '#{SubscriptionHelpers.access_address()}',
            chainId: #{SubscriptionHelpers.chain_id()}n,
            expiry: #{expiry},
            type: 'secp256k1',
            limits: [{
              token: '#{String.downcase(SubscriptionHelpers.token())}',
              limit: #{subscription.amount}n,
              period: 86400
            }],
            scopes: [
              {
                address: '#{String.downcase(SubscriptionHelpers.token())}',
                selector: '0xa9059cbb',
                recipients: ['#{String.downcase(SubscriptionHelpers.recipient())}']
              },
              {
                address: '#{String.downcase(SubscriptionHelpers.token())}',
                selector: '0x95777d59',
                recipients: ['#{String.downcase(SubscriptionHelpers.recipient())}']
              }
            ],
            witness: '#{witness_hex}'
          });
          const payload = OxKeyAuthorization.getSignPayload(authorization);
          const signature = OxSecp256k1.sign({ payload, privateKey: '#{root_key}' });
          OxKeyAuthorization.serialize(OxKeyAuthorization.from(authorization, { signature }));
        """)

      assert {:ok, authorization} = KeyAuthorization.deserialize(serialized)
      assert authorization.witness == witness

      [authorization_tuple, _signature] = authorization.field
      elixir_digest = authorization_tuple |> ExRLP.encode() |> Hash.keccak() |> hex()

      {:ok, ox_digest} = QuickBEAM.eval(rt, "OxKeyAuthorization.hash(OxKeyAuthorization.deserialize('#{serialized}'))")
      assert String.downcase(elixir_digest) == String.downcase(ox_digest)

      assert :ok =
               KeyAuthorization.verify(authorization, subscription,
                 chain_id: SubscriptionHelpers.chain_id(),
                 access_key: SubscriptionHelpers.access_address(),
                 key_type: :secp256k1,
                 challenge_id: challenge_id
               )

      elixir_serialized = KeyAuthorization.serialize(authorization)

      {:ok, js_from_elixir} =
        QuickBEAM.eval(rt, "OxKeyAuthorization.serialize(OxKeyAuthorization.deserialize('#{elixir_serialized}'))")

      assert String.downcase(js_from_elixir) == String.downcase(elixir_serialized)
    end
  end

  describe "KeyAuthorization P-256 root signature cross-validation" do
    setup :start_quickbeam_with_ox_tempo

    # ox signs SHA256(payload) when prehash is true and the payload itself otherwise,
    # matching tempo tt_signature.rs; Elixir must accept exactly the flag ox wrote.
    for prehash <- [false, true] do
      @prehash prehash
      test "Elixir verifies an ox P-256 root signature with prehash=#{prehash}", %{rt: rt} do
        subscription = SubscriptionHelpers.subscription()
        challenge_id = SubscriptionHelpers.challenge_id()
        {serialized, ox_source} = ox_p256_key_authorization(rt, subscription, challenge_id, @prehash, @prehash)

        assert {:ok, authorization} = KeyAuthorization.deserialize(serialized)
        assert String.downcase(authorization.source) == String.downcase(ox_source)

        assert :ok =
                 KeyAuthorization.verify(authorization, subscription,
                   chain_id: SubscriptionHelpers.chain_id(),
                   access_key: SubscriptionHelpers.access_address(),
                   key_type: :secp256k1,
                   challenge_id: challenge_id
                 )
      end

      test "Elixir rejects an ox P-256 root signature whose flag claims prehash=#{!prehash}", %{rt: rt} do
        subscription = SubscriptionHelpers.subscription()
        challenge_id = SubscriptionHelpers.challenge_id()
        {serialized, _source} = ox_p256_key_authorization(rt, subscription, challenge_id, @prehash, !@prehash)

        assert {:error, "keyAuthorization signature is invalid"} = KeyAuthorization.deserialize(serialized)
      end
    end
  end

  describe "regression guards" do
    setup :start_quickbeam_with_ox_tempo

    test "golden hex: fee_payer_signature encoding deterministic and cross-validated", %{rt: rt} do
      sender_key_hex = "ac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80"
      fee_payer_key = Base.decode16!("59c6995e998f97a5a0044966f0945389dc9e86dae88c7a8412f4603b6b78690d", case: :lower)
      fee_token = Base.decode16!("20c0000000000000000000000000000000000001", case: :lower)

      {:ok, client_hex} =
        TempoTxBuilder.build_fee_payer_transfer(
          private_key: sender_key_hex,
          token: "0xdec0000000000000000000000000000000000000",
          recipient: "0x70997970c51812dc3a010c7d01b50e0d17dc79c8",
          amount: 1_000_000,
          chain_id: 42_431,
          rpc_url: "unused",
          # Pin gas so the builder skips eth_estimateGas — rpc_url is a dummy
          # ("unused"); these are offline serialization-parity checks.
          gas_limit: 1_000_000,
          nonce: 42
        )

      {:ok, tx} = Transaction.deserialize(client_hex)
      {:ok, cosigned_tx} = Transaction.cosign_fee_payer(tx, fee_payer_key, fee_token)
      cosigned_hex = cosigned_tx.raw

      {:ok, elixir_tx} = Transaction.deserialize(cosigned_hex)
      js_tx = js_deserialize!(rt, cosigned_hex)

      assert elixir_tx.chain_id == 42_431
      assert js_tx["chainId"] == 42_431
      assert length(elixir_tx.calls) == length(js_tx["calls"])

      assert js_tx["feePayerSignature"]
      assert is_map(js_tx["feePayerSignature"])

      expected_token_hex = "0x" <> Base.encode16(fee_token, case: :lower)
      assert String.downcase(js_tx["feeToken"]) == expected_token_hex

      # Exact byte round-trip: builder now encodes yParity as legacy v=27/28,
      # matching ox/tempo convention. No normalization needed — bytes should match.
      assert_js_round_trip!(rt, cosigned_hex)
    end
  end

  # --- Helpers: shared setup ---

  # Named setup: bare QuickBEAM runtime (no ox/tempo bundle).
  # Used by viem/tempo constant tests that load viem files directly.
  defp start_quickbeam(_context) do
    if !Code.ensure_loaded?(QuickBEAM) do
      flunk("Missing `quickbeam` dependency -- see cross_validation tag docs")
    end

    rt = start_supervised!({QuickBEAM, apis: :browser})

    {:ok, rt: rt}
  end

  # Named setup: QuickBEAM runtime with ox/tempo bundle loaded.
  # Used by all describe blocks that call TxET.deserialize/serialize.
  defp start_quickbeam_with_ox_tempo(_context) do
    if !Code.ensure_loaded?(QuickBEAM) do
      flunk("Missing `quickbeam` dependency -- see cross_validation tag docs")
    end

    rt = start_supervised!({QuickBEAM, apis: :browser})
    OxTempoBundle.load!(rt)

    {:ok, rt: rt}
  end

  # --- Helpers: JS interop ---

  # Deserializes a hex string via ox/tempo and returns parsed map.
  defp js_deserialize!(rt, hex) do
    {:ok, json} =
      QuickBEAM.eval(rt, """
        const _dtx = TxET.deserialize('#{hex}');
        JSON.stringify(_dtx, (k, v) => typeof v === 'bigint' ? v.toString() : v);
      """)

    Jason.decode!(json)
  end

  # Asserts that ox/tempo round-trips the hex without changing bytes.
  defp assert_js_round_trip!(rt, hex) do
    {:ok, reserialized} =
      QuickBEAM.eval(rt, """
        const _rttx = TxET.deserialize('#{hex}');
        TxET.serialize(_rttx);
      """)

    assert String.downcase(reserialized) == String.downcase(hex),
           "Round-trip hex mismatch:\n  original:     #{hex}\n  reserialized: #{reserialized}"
  end

  @default_max_priority_fee 1_000_000_000
  @default_max_fee 25_000_000_000
  @default_amount 1_000_000_000_000_000_000

  # Builds an unsigned 0x76 transfer transaction hex string.
  defp build_unsigned_transfer_hex(opts) do
    chain_id = Keyword.fetch!(opts, :chain_id)
    nonce = Keyword.fetch!(opts, :nonce)
    gas = Keyword.fetch!(opts, :gas)
    max_fee = Keyword.get(opts, :max_fee, @default_max_fee)
    max_priority_fee = Keyword.get(opts, :max_priority_fee, @default_max_priority_fee)
    amount = Keyword.get(opts, :amount, @default_amount)

    token = decode_hex!("0xdec0000000000000000000000000000000000000")
    recipient = decode_hex!("0x70997970c51812dc3a010c7d01b50e0d17dc79c8")

    selector = <<0xA9, 0x05, 0x9C, 0xBB>>
    calldata = selector <> <<0::size(96), recipient::binary, amount::unsigned-big-size(256)>>
    call = [token, <<>>, calldata]

    fields = [
      encode_uint(chain_id),
      encode_uint(max_priority_fee),
      encode_uint(max_fee),
      encode_uint(gas),
      [call],
      [],
      encode_uint(0),
      encode_uint(nonce),
      encode_uint(0),
      encode_uint(0),
      <<>>,
      <<>>,
      []
    ]

    signed_hex(fields)
  end

  # Builds a 0x76 tx with fee_payer_signature = 0x00 placeholder.
  defp build_fee_payer_placeholder_hex(opts) do
    chain_id = Keyword.fetch!(opts, :chain_id)
    nonce = Keyword.fetch!(opts, :nonce)

    token = decode_hex!("0xdec0000000000000000000000000000000000000")
    recipient = decode_hex!("0x70997970c51812dc3a010c7d01b50e0d17dc79c8")
    amount = 500_000_000_000_000_000

    selector = <<0xA9, 0x05, 0x9C, 0xBB>>
    calldata = selector <> <<0::size(96), recipient::binary, amount::unsigned-big-size(256)>>
    call = [token, <<>>, calldata]

    fields = [
      encode_uint(chain_id),
      encode_uint(1_000_000_000),
      encode_uint(25_000_000_000),
      encode_uint(200_000),
      [call],
      [],
      encode_uint(0),
      encode_uint(nonce),
      encode_uint(0),
      encode_uint(0),
      <<>>,
      <<0x00>>,
      []
    ]

    signed_hex(fields)
  end

  # Builds a 0x76 tx with two calls (multi-call).
  defp build_multicall_hex(opts) do
    chain_id = Keyword.fetch!(opts, :chain_id)
    nonce = Keyword.fetch!(opts, :nonce)

    token = decode_hex!("0xdec0000000000000000000000000000000000000")
    recipient1 = decode_hex!("0x70997970c51812dc3a010c7d01b50e0d17dc79c8")
    recipient2 = decode_hex!("0x3c44cdddb6a900fa2b585dd299e03d12fa4293bc")
    selector = <<0xA9, 0x05, 0x9C, 0xBB>>

    call1_data = selector <> <<0::96, recipient1::binary, 1_000_000::unsigned-big-256>>
    call2_data = selector <> <<0::96, recipient2::binary, 2_000_000::unsigned-big-256>>

    fields = [
      encode_uint(chain_id),
      encode_uint(1_000_000_000),
      encode_uint(25_000_000_000),
      encode_uint(200_000),
      [[token, <<>>, call1_data], [token, <<>>, call2_data]],
      [],
      encode_uint(0),
      encode_uint(nonce),
      encode_uint(0),
      encode_uint(0),
      <<>>,
      <<>>,
      []
    ]

    # --- Helpers: Elixir RLP transaction builders ---

    signed_hex(fields)
  end

  # transferWithMemo selector
  @transfer_with_memo_selector <<0x95, 0x77, 0x7D, 0x59>>

  # Builds a 0x76 tx with transferWithMemo calldata (100-byte input).
  defp build_transfer_with_memo_hex(opts) do
    chain_id = Keyword.fetch!(opts, :chain_id)
    nonce = Keyword.fetch!(opts, :nonce)
    memo = Keyword.fetch!(opts, :memo)

    token = decode_hex!("0xdec0000000000000000000000000000000000000")
    recipient = decode_hex!("0x70997970c51812dc3a010c7d01b50e0d17dc79c8")

    calldata =
      @transfer_with_memo_selector <>
        <<0::96, recipient::binary, @default_amount::unsigned-big-256, memo::binary-size(32)>>

    call = [token, <<>>, calldata]

    fields = [
      encode_uint(chain_id),
      encode_uint(@default_max_priority_fee),
      encode_uint(@default_max_fee),
      encode_uint(200_000),
      [call],
      [],
      encode_uint(0),
      encode_uint(nonce),
      encode_uint(0),
      encode_uint(0),
      <<>>,
      <<>>,
      []
    ]

    signed_hex(fields)
  end

  # Builds a 0x76 tx with empty calls list.
  defp build_empty_calls_hex(opts) do
    chain_id = Keyword.fetch!(opts, :chain_id)

    fields = [
      encode_uint(chain_id),
      encode_uint(@default_max_priority_fee),
      encode_uint(@default_max_fee),
      encode_uint(200_000),
      [],
      [],
      encode_uint(0),
      encode_uint(0),
      encode_uint(0),
      encode_uint(0),
      <<>>,
      <<>>,
      []
    ]

    signed_hex(fields)
  end

  # Builds a 0x76 tx with a non-empty fee_token field.
  defp build_with_fee_token_hex(opts) do
    chain_id = Keyword.fetch!(opts, :chain_id)
    nonce = Keyword.fetch!(opts, :nonce)
    fee_token = Keyword.fetch!(opts, :fee_token)

    token = decode_hex!("0xdec0000000000000000000000000000000000000")
    recipient = decode_hex!("0x70997970c51812dc3a010c7d01b50e0d17dc79c8")

    selector = <<0xA9, 0x05, 0x9C, 0xBB>>
    calldata = selector <> <<0::96, recipient::binary, @default_amount::unsigned-big-256>>
    call = [token, <<>>, calldata]

    fields = [
      encode_uint(chain_id),
      encode_uint(@default_max_priority_fee),
      encode_uint(@default_max_fee),
      encode_uint(200_000),
      [call],
      [],
      encode_uint(0),
      encode_uint(nonce),
      encode_uint(0),
      encode_uint(0),
      fee_token,
      <<>>,
      []
    ]

    signed_hex(fields)
  end

  # onchain_tempo decodes only signed envelopes, so every fixture carries a
  # 65-byte secp256k1 sender signature (r || s || v). Neither parser verifies it.
  @sender_signature <<0x615DBF067064B0803A9B5BF59518DFCD030B47C2EB57C1758336D77EC115E445::256,
                      0x472BB4CB93434E95429DEDC3FE5B8EBC57B66AC43FE9C8367C4EC6FE15832091::256, 27>>

  defp signed_hex(fields), do: "0x76" <> Base.encode16(ExRLP.encode(fields ++ [@sender_signature]), case: :lower)

  # Encodes an unsigned integer to minimal big-endian bytes (RLP convention).
  defp encode_uint(0), do: <<>>
  defp encode_uint(n) when is_integer(n) and n > 0, do: :binary.encode_unsigned(n)

  # Decodes a 0x-prefixed hex string to raw bytes.
  defp decode_hex!("0x" <> hex), do: Base.decode16!(hex, case: :mixed)
  defp hex(value), do: "0x" <> Base.encode16(value, case: :lower)

  # ox builds and signs the witness-bound authorization with a P-256 root key: `sign_prehash`
  # picks the message ox signs, `flag_prehash` the envelope flag it serializes.
  defp ox_p256_key_authorization(rt, subscription, challenge_id, sign_prehash, flag_prehash) do
    token = String.downcase(SubscriptionHelpers.token())
    recipient = String.downcase(SubscriptionHelpers.recipient())
    witness = challenge_id |> SubscriptionHelpers.challenge_witness() |> hex()

    {:ok, json} =
      QuickBEAM.eval(rt, """
        const privateKey = '0x#{SubscriptionHelpers.root_private_key()}';
        const authorization = OxKeyAuthorization.from({
          address: '#{SubscriptionHelpers.access_address()}',
          chainId: #{SubscriptionHelpers.chain_id()}n,
          expiry: #{expiry_unix(subscription.subscription_expires)},
          type: 'secp256k1',
          limits: [{ token: '#{token}', limit: #{subscription.amount}n, period: 86400 }],
          scopes: [
            { address: '#{token}', selector: '0xa9059cbb', recipients: ['#{recipient}'] },
            { address: '#{token}', selector: '0x95777d59', recipients: ['#{recipient}'] }
          ],
          witness: '#{witness}'
        });
        const payload = OxKeyAuthorization.getSignPayload(authorization);
        const publicKey = OxP256.getPublicKey({ privateKey });
        const signature = OxP256.sign({ payload, privateKey, hash: #{sign_prehash}, extraEntropy: false });
        const envelope = OxSignatureEnvelope.from({ type: 'p256', signature, publicKey, prehash: #{flag_prehash} });
        JSON.stringify({
          serialized: OxKeyAuthorization.serialize(OxKeyAuthorization.from(authorization, { signature: envelope })),
          address: OxAddress.fromPublicKey(publicKey),
          oxVerifies: OxSignatureEnvelope.verify(envelope, { payload, publicKey })
        });
      """)

    %{"serialized" => serialized, "address" => address, "oxVerifies" => ox_verifies} = Jason.decode!(json)
    assert ox_verifies == (sign_prehash == flag_prehash), "ox disagrees with the fixture: #{json}"
    {serialized, address}
  end

  defp expiry_unix(value) do
    {:ok, datetime, _offset} = DateTime.from_iso8601(value)
    DateTime.to_unix(datetime)
  end

  # Computes the 4-byte function selector (hex) from a Solidity function signature.
  defp keccak_selector(signature) do
    <<selector::binary-size(4), _::binary>> = Hash.keccak(signature)
    Base.encode16(selector, case: :lower)
  end

  # Strips `export const` -> `const` so ESM files can be loaded by QuickBEAM.
  defp strip_esm_exports(js) do
    js
    |> String.replace("export const ", "const ")
    |> String.replace("export function ", "function ")
    |> String.replace(~r|//# sourceMappingURL=.*|, "")
  end
end
