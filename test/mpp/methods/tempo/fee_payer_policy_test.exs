defmodule MPP.Methods.Tempo.FeePayerPolicyTest do
  use ExUnit.Case, async: true

  import MPP.Test.TempoTestHelpers

  alias MPP.Methods.Tempo.FeePayerPolicy
  alias MPP.Test.SubscriptionHelpers
  alias Onchain.Tempo.Transaction

  doctest FeePayerPolicy

  @moderato_chain_id 42_431
  @mainnet_chain_id 4217
  @token "0x20c0000000000000000000000000000000000000"
  @path_usd "0x20c0000000000000000000000000000000000000"
  @usdc_e "0x20C000000000000000000000b9537d11c60E8b50"
  # refs/mppx/src/cli/utils.ts:214; refs/mpp-rs/src/protocol/methods/tempo/mod.rs:186.
  @ousd "0x20c0000000000000000000006a37DA5C996874BE"
  @recipient "0x1111111111111111111111111111111111111111"
  # Fixed reference time so validity-window comparisons are deterministic.
  @now 1_700_000_000

  # A fee-payer tx that satisfies the default policy: gas 51_299, max_fee 1 Gwei.
  defp valid_tx(opts \\ []) do
    call = build_call(@token, transfer_calldata(@recipient, 1_000_000))

    {:ok, tx} =
      [fee_payer: true, calls: [call]]
      |> Keyword.merge(opts)
      |> build_tempo_tx()
      |> Transaction.deserialize()

    tx
  end

  # Re-encodes `tx` with one RLP envelope field replaced, then deserializes it.
  defp corrupt_field(%Transaction{raw: "0x76" <> hex}, fun) do
    fields = hex |> Base.decode16!(case: :mixed) |> ExRLP.decode()
    raw = "0x76" <> (fields |> fun.() |> ExRLP.encode() |> Base.encode16(case: :lower))
    Transaction.deserialize(raw)
  end

  describe "resolve/2" do
    test "returns the documented defaults for an unknown chain" do
      p = FeePayerPolicy.resolve(@mainnet_chain_id, nil)

      assert p.max_gas == 2_000_000
      assert p.max_fee_per_gas == 100_000_000_000
      assert p.max_priority_fee_per_gas == 10_000_000_000
      assert p.max_total_fee == 50_000_000_000_000_000
      assert p.max_validity_window_seconds == 900
      assert p.max_in_flight_total_fee == 500_000_000_000_000_000
      assert p.max_in_flight_reservations == 100
    end

    test "raises the priority-fee ceiling on Moderato testnet" do
      assert FeePayerPolicy.resolve(@moderato_chain_id, nil).max_priority_fee_per_gas ==
               50_000_000_000
    end

    test "applies integer overrides, ignoring the rest" do
      p =
        FeePayerPolicy.resolve(@mainnet_chain_id, %{
          "max_gas" => 500_000,
          "max_total_fee" => 1_000,
          "max_in_flight_total_fee" => 10_000,
          "max_in_flight_reservations" => 4
        })

      assert p.max_gas == 500_000
      assert p.max_total_fee == 1_000
      assert p.max_in_flight_total_fee == 10_000
      assert p.max_in_flight_reservations == 4
      # untouched keys keep chain defaults
      assert p.max_fee_per_gas == 100_000_000_000
    end

    test "ignores non-integer and negative overrides" do
      p =
        FeePayerPolicy.resolve(@mainnet_chain_id, %{
          "max_gas" => "lots",
          "max_fee_per_gas" => -1
        })

      assert p.max_gas == 2_000_000
      assert p.max_fee_per_gas == 100_000_000_000
    end

    test "treats nil overrides as no overrides" do
      assert FeePayerPolicy.resolve(@mainnet_chain_id, nil) ==
               FeePayerPolicy.resolve(@mainnet_chain_id, %{})
    end
  end

  describe "measure/3" do
    test "returns the validated worst-case fee and valid_before" do
      policy = FeePayerPolicy.resolve(@moderato_chain_id, nil)
      valid_before = @now + 30
      tx = valid_tx(gas_limit: 51_299, max_fee_per_gas: 1_000_000_000, valid_before: valid_before)

      assert {:ok, %{total_fee: 51_299_000_000_000, valid_before: ^valid_before}} =
               FeePayerPolicy.measure(tx, policy, @now)
    end

    test "returns the same policy error as validate/3" do
      policy = FeePayerPolicy.resolve(@moderato_chain_id, nil)
      tx = valid_tx(valid_before: @now)

      assert {:error, reason} = FeePayerPolicy.measure(tx, policy, @now)
      assert reason =~ "already expired"
      assert FeePayerPolicy.validate(tx, policy, @now) == {:error, reason}
    end
  end

  describe "default_allowed_fee_tokens/1 and fee_token_allowed?/3" do
    # refs/mppx/src/tempo/internal/fee-token.ts:81-87 (defaultFeeTokens) and
    # refs/mppx/src/tempo/internal/fee-payer.ts:108-110 (defaultAllowedFeeTokens).
    # mpp-rs still allows pathUSD plus the chain default only
    # (refs/mpp-rs/src/protocol/methods/tempo/method/fee_payer.rs:123-137).
    test "is OUSD then pathUSD on Moderato, without duplicates" do
      assert FeePayerPolicy.default_allowed_fee_tokens(@moderato_chain_id) == [@ousd, @path_usd]
    end

    test "is OUSD, USDC.e, then pathUSD on mainnet" do
      assert FeePayerPolicy.default_allowed_fee_tokens(@mainnet_chain_id) == [@ousd, @usdc_e, @path_usd]
    end

    test "is OUSD then pathUSD on an unknown chain" do
      assert FeePayerPolicy.default_allowed_fee_tokens(1) == [@ousd, @path_usd]
    end

    test "allows OUSD by default on both chains, in any address case" do
      assert FeePayerPolicy.fee_token_allowed?(@moderato_chain_id, String.downcase(@ousd))
      assert FeePayerPolicy.fee_token_allowed?(@mainnet_chain_id, @ousd)
    end

    test "an explicit list replaces the default, so OUSD is refused when it is not named" do
      refute FeePayerPolicy.fee_token_allowed?(@moderato_chain_id, @ousd, [@path_usd])
    end

    test "rejects token outside default allowlist" do
      refute FeePayerPolicy.fee_token_allowed?(
               @moderato_chain_id,
               "0x1111111111111111111111111111111111111111"
             )
    end

    test "honors custom override list" do
      custom = ["0x1111111111111111111111111111111111111111"]

      assert FeePayerPolicy.fee_token_allowed?(
               @moderato_chain_id,
               "0x1111111111111111111111111111111111111111",
               custom
             )
    end
  end

  describe "validate/2 — accepts well-formed sponsored transactions" do
    test "passes a default-valid fee-payer tx" do
      policy = FeePayerPolicy.resolve(@moderato_chain_id, nil)
      assert FeePayerPolicy.validate(valid_tx(), policy) == :ok
    end

    test "passes at the exact ceilings" do
      policy = FeePayerPolicy.resolve(@mainnet_chain_id, nil)
      # gas * max_fee = 500_000 * 100_000_000_000 = 5e16 == max_total_fee
      tx = valid_tx(gas_limit: 500_000, max_fee_per_gas: 100_000_000_000, max_priority_fee_per_gas: 10_000_000_000)
      assert FeePayerPolicy.validate(tx, policy) == :ok
    end

    test "passes at the exact gas-limit ceiling" do
      policy = FeePayerPolicy.resolve(@moderato_chain_id, nil)
      # gas_limit == max_gas (2_000_000); 1 Gwei keeps the total-fee budget well under cap.
      tx = valid_tx(gas_limit: 2_000_000, max_fee_per_gas: 1_000_000_000, max_priority_fee_per_gas: 1_000_000_000)
      assert FeePayerPolicy.validate(tx, policy) == :ok
    end
  end

  describe "malformed envelopes never reach the policy" do
    test "a list in a scalar field (max_fee_per_gas, RLP index 2) fails to deserialize" do
      assert {:error, _reason} = corrupt_field(valid_tx(), &List.replace_at(&1, 2, [<<1>>]))
    end

    test "a scalar in the access-list field (RLP index 5) fails to deserialize" do
      assert {:error, _reason} = corrupt_field(valid_tx(), &List.replace_at(&1, 5, <<1>>))
    end

    test "a scalar in the authorization-list field (RLP index 12) fails to deserialize" do
      assert {:error, _reason} = corrupt_field(valid_tx(), &List.replace_at(&1, 12, <<1>>))
    end

    test "a 16-field envelope fails to deserialize" do
      tx = valid_tx(valid_before: @now + 60)

      assert {:error, _reason} =
               corrupt_field(tx, fn fields -> Enum.take(fields, 13) ++ [[], []] ++ Enum.drop(fields, 13) end)
    end
  end

  describe "validate/2 — gas price draining (GHSA-vv77-66rf-pm86)" do
    test "rejects max_fee_per_gas above the ceiling" do
      policy = FeePayerPolicy.resolve(@moderato_chain_id, nil)
      tx = valid_tx(max_fee_per_gas: 100_000_000_001, gas_limit: 21_000)

      assert {:error, reason} = FeePayerPolicy.validate(tx, policy)
      assert reason =~ "max_fee_per_gas"
    end

    test "rejects zero max_fee_per_gas" do
      policy = FeePayerPolicy.resolve(@moderato_chain_id, nil)
      tx = valid_tx(max_fee_per_gas: 0, max_priority_fee_per_gas: 0)

      assert {:error, reason} = FeePayerPolicy.validate(tx, policy)
      assert reason =~ "max_fee_per_gas"
    end

    test "rejects a total fee budget over the cap even when each field is in range" do
      # max_fee 100 Gwei (== ceiling) * gas 2_000_000 (== ceiling) = 2e17 > 5e16 cap
      policy = FeePayerPolicy.resolve(@mainnet_chain_id, nil)
      tx = valid_tx(gas_limit: 2_000_000, max_fee_per_gas: 100_000_000_000, max_priority_fee_per_gas: 10_000_000_000)

      assert {:error, reason} = FeePayerPolicy.validate(tx, policy)
      assert reason =~ "total fee budget"
    end

    test "rejects max_priority_fee_per_gas above max_fee_per_gas" do
      policy = FeePayerPolicy.resolve(@moderato_chain_id, nil)
      tx = valid_tx(max_fee_per_gas: 1_000_000_000, max_priority_fee_per_gas: 2_000_000_000)

      assert {:error, reason} = FeePayerPolicy.validate(tx, policy)
      assert reason =~ "exceeds max_fee_per_gas"
    end

    test "rejects max_priority_fee_per_gas above the policy ceiling" do
      # On mainnet the priority ceiling is 10 Gwei; set max_fee high so the
      # ordering check passes and the ceiling check is what fires.
      policy = FeePayerPolicy.resolve(@mainnet_chain_id, nil)
      tx = valid_tx(max_fee_per_gas: 90_000_000_000, max_priority_fee_per_gas: 11_000_000_000, gas_limit: 21_000)

      assert {:error, reason} = FeePayerPolicy.validate(tx, policy)
      assert reason =~ "exceeds maximum"
    end
  end

  describe "validate/2 — gas limit ceiling" do
    test "rejects gas_limit above the ceiling" do
      policy = FeePayerPolicy.resolve(@moderato_chain_id, nil)
      tx = valid_tx(gas_limit: 2_000_001)

      assert {:error, reason} = FeePayerPolicy.validate(tx, policy)
      assert reason =~ "gas_limit"
    end

    test "rejects zero gas_limit" do
      policy = FeePayerPolicy.resolve(@moderato_chain_id, nil)
      tx = valid_tx(gas_limit: 0)

      assert {:error, reason} = FeePayerPolicy.validate(tx, policy)
      assert reason =~ "gas_limit"
    end
  end

  describe "validate/2 — access-list padding (GHSA-qpxh-ff8m-c62v)" do
    test "rejects a non-empty access list" do
      policy = FeePayerPolicy.resolve(@moderato_chain_id, nil)
      # One EIP-2930 entry: [address, [storage_keys]].
      entry = [<<0::160>>, []]
      tx = valid_tx(access_list: [entry])

      assert {:error, reason} = FeePayerPolicy.validate(tx, policy)
      assert reason =~ "access list"
    end

    test "accepts an empty access list" do
      policy = FeePayerPolicy.resolve(@moderato_chain_id, nil)
      assert FeePayerPolicy.validate(valid_tx(access_list: []), policy) == :ok
    end
  end

  describe "validate/3 — validity window + expiring nonce (held-sponsorship defense)" do
    test "rejects a non-expiring nonce key" do
      policy = FeePayerPolicy.resolve(@moderato_chain_id, nil)
      tx = valid_tx(nonce_key: <<1>>, valid_before: @now + 300)

      assert {:error, reason} = FeePayerPolicy.validate(tx, policy, @now)
      assert reason =~ "expiring nonce key"
    end

    test "rejects a missing valid_before" do
      policy = FeePayerPolicy.resolve(@moderato_chain_id, nil)
      tx = valid_tx(valid_before: 0)

      assert {:error, reason} = FeePayerPolicy.validate(tx, policy, @now)
      assert reason =~ "must declare valid_before"
    end

    test "rejects an already-expired valid_before" do
      policy = FeePayerPolicy.resolve(@moderato_chain_id, nil)
      tx = valid_tx(valid_before: @now - 1)

      assert {:error, reason} = FeePayerPolicy.validate(tx, policy, @now)
      assert reason =~ "already expired"
    end

    test "rejects a validity window beyond the policy maximum" do
      # Default window is 900s; 1_000s out exceeds it even though it is in the future.
      policy = FeePayerPolicy.resolve(@moderato_chain_id, nil)
      tx = valid_tx(valid_before: @now + 1_000)

      assert {:error, reason} = FeePayerPolicy.validate(tx, policy, @now)
      assert reason =~ "validity window"
    end

    test "accepts a valid_before inside the window" do
      policy = FeePayerPolicy.resolve(@moderato_chain_id, nil)
      assert FeePayerPolicy.validate(valid_tx(valid_before: @now + 600), policy, @now) == :ok
    end

    test "accepts valid_before exactly at the window edge" do
      # Default window is 900s; exactly 900s out is allowed (not > max).
      policy = FeePayerPolicy.resolve(@moderato_chain_id, nil)
      assert FeePayerPolicy.validate(valid_tx(valid_before: @now + 900), policy, @now) == :ok
    end

    test "requires at least 15 seconds of remaining validity" do
      policy = FeePayerPolicy.resolve(@moderato_chain_id, nil)

      assert {:error, "fee-payer transaction needs at least 15s of remaining validity" <> _} =
               FeePayerPolicy.validate(valid_tx(valid_before: @now + 14), policy, @now)

      assert {:error, "fee-payer transaction needs at least 15s of remaining validity" <> _} =
               FeePayerPolicy.validate(valid_tx(valid_before: @now + 1), policy, @now)

      assert FeePayerPolicy.validate(valid_tx(valid_before: @now + 15), policy, @now) == :ok
    end

    test "check_remaining_validity/2 compares against the rounded-up now" do
      assert FeePayerPolicy.check_remaining_validity(@now + 15, @now) == :ok
      assert {:error, _reason} = FeePayerPolicy.check_remaining_validity(@now + 15, @now + 1)

      assert {:error, "fee-payer transaction must declare valid_before"} =
               FeePayerPolicy.check_remaining_validity(nil, @now)
    end

    test "ceil_now/0 never lags the system clock" do
      before = System.os_time(:millisecond)
      ceiled = FeePayerPolicy.ceil_now()
      assert ceiled * 1000 >= before
      assert ceiled * 1000 - System.os_time(:millisecond) < 1000
    end

    test "ceil_now/1 rounds an injected millisecond clock up to the next second" do
      assert FeePayerPolicy.ceil_now(fn -> 1_000_000 end) == 1000
      assert FeePayerPolicy.ceil_now(fn -> 1_000_001 end) == 1001
      assert FeePayerPolicy.ceil_now(fn -> 1_000_999 end) == 1001
    end

    test "rejects a policy window below the 15-second floor" do
      policy = FeePayerPolicy.resolve(@moderato_chain_id, %{"max_validity_window_seconds" => 14})

      assert {:error, "sponsor max_validity_window_seconds 14 is below the 15s minimum"} =
               FeePayerPolicy.validate(valid_tx(valid_before: @now + 14), policy, @now)

      policy = FeePayerPolicy.resolve(@moderato_chain_id, %{"max_validity_window_seconds" => 15})
      assert FeePayerPolicy.validate(valid_tx(valid_before: @now + 15), policy, @now) == :ok
    end

    test "honors a widened max_validity_window_seconds override" do
      policy = FeePayerPolicy.resolve(@moderato_chain_id, %{"max_validity_window_seconds" => 7_200})
      assert FeePayerPolicy.validate(valid_tx(valid_before: @now + 3_600), policy, @now) == :ok
    end

    test "the expiring-nonce sentinel is exactly U256::MAX (2^256 - 1)" do
      assert expiring_nonce_key_int() == Bitwise.bsl(1, 256) - 1
    end
  end

  describe "validate/2 — call value (mppx #602 intrinsic-gas family)" do
    test "rejects a call carrying nonzero native value" do
      policy = FeePayerPolicy.resolve(@moderato_chain_id, nil)
      call = build_call(@token, 1, transfer_calldata(@recipient, 1_000_000))
      tx = valid_tx(calls: [call])

      assert {:error, reason} = FeePayerPolicy.validate(tx, policy)
      assert reason =~ "value is not allowed"
    end

    test "accepts calls with zero value" do
      policy = FeePayerPolicy.resolve(@moderato_chain_id, nil)
      assert FeePayerPolicy.validate(valid_tx(), policy) == :ok
    end
  end

  describe "validate/2 — calldata canonicality (mppx #602)" do
    @memo "0x" <> String.duplicate("ab", 32)

    test "rejects trailing-padded transfer calldata" do
      policy = FeePayerPolicy.resolve(@moderato_chain_id, nil)
      padded = transfer_calldata(@recipient, 1_000_000) <> <<0::256>>
      tx = valid_tx(calls: [build_call(@token, padded)])

      assert {:error, reason} = FeePayerPolicy.validate(tx, policy)
      assert reason =~ "not canonical"
    end

    test "rejects non-canonical high-order padding in an address word" do
      policy = FeePayerPolicy.resolve(@moderato_chain_id, nil)
      # Dirty the first high-pad byte of the address word (canonical requires zero).
      <<sel::binary-size(4), _first::8, rest::binary>> = transfer_calldata(@recipient, 1_000_000)
      dirty = <<sel::binary, 0xFF, rest::binary>>
      tx = valid_tx(calls: [build_call(@token, dirty)])

      assert {:error, reason} = FeePayerPolicy.validate(tx, policy)
      assert reason =~ "not canonical"
    end

    test "rejects trailing-padded transferWithMemo calldata" do
      policy = FeePayerPolicy.resolve(@moderato_chain_id, nil)
      padded = transfer_with_memo_calldata(@recipient, 1_000_000, @memo) <> <<0::256>>
      tx = valid_tx(calls: [build_call(@token, padded)])

      assert {:error, reason} = FeePayerPolicy.validate(tx, policy)
      assert reason =~ "not canonical"
    end

    test "rejects trailing-padded approve calldata" do
      policy = FeePayerPolicy.resolve(@moderato_chain_id, nil)
      padded = approve_calldata(dex_address(), 1_000_000) <> <<0::256>>
      tx = valid_tx(calls: [build_call(@token, padded)])

      assert {:error, reason} = FeePayerPolicy.validate(tx, policy)
      assert reason =~ "not canonical"
    end

    test "rejects truncated, extended, or incorrectly padded swapExactAmountOut calldata" do
      policy = FeePayerPolicy.resolve(@moderato_chain_id, nil)
      canonical = swap_calldata(@token, @recipient, 10, 20)
      <<selector::binary-size(4), words::binary>> = canonical
      truncated = binary_part(canonical, 0, byte_size(canonical) - 1)

      for input <- [truncated, canonical <> <<0>>, canonical <> <<0::256>>, canonical <> :binary.copy(<<255>>, 16_384)] do
        tx = valid_tx(calls: [build_call(dex_address(), input)])
        assert {:error, "fee-payer transaction call 0 calldata is not canonical"} = FeePayerPolicy.validate(tx, policy)
      end

      for offset <- [0, 32, 64, 96] do
        <<before::binary-size(^offset), 0, rest::binary>> = words
        tx = valid_tx(calls: [build_call(dex_address(), <<selector::binary, before::binary, 1, rest::binary>>)])
        assert {:error, "fee-payer transaction call 0 calldata is not canonical"} = FeePayerPolicy.validate(tx, policy)
      end
    end

    test "accepts canonical transfer calldata" do
      policy = FeePayerPolicy.resolve(@moderato_chain_id, nil)
      assert FeePayerPolicy.validate(valid_tx(), policy) == :ok
    end

    test "accepts canonical transferWithMemo calldata" do
      policy = FeePayerPolicy.resolve(@moderato_chain_id, nil)
      call = build_call(@token, transfer_with_memo_calldata(@recipient, 1_000_000, @memo))
      assert FeePayerPolicy.validate(valid_tx(calls: [call]), policy) == :ok
    end

    test "accepts canonical approve calldata" do
      policy = FeePayerPolicy.resolve(@moderato_chain_id, nil)
      call = build_call(@token, approve_calldata(dex_address(), 1_000_000))
      assert FeePayerPolicy.validate(valid_tx(calls: [call]), policy) == :ok
    end

    test "accepts canonical swapExactAmountOut calldata" do
      policy = FeePayerPolicy.resolve(@moderato_chain_id, nil)
      call = build_call(dex_address(), swap_calldata())
      assert FeePayerPolicy.validate(valid_tx(calls: [call]), policy) == :ok
    end

    test "accepts an unrecognized selector (call scope gated separately)" do
      policy = FeePayerPolicy.resolve(@moderato_chain_id, nil)
      unknown = <<0xDE, 0xAD, 0xBE, 0xEF>> <> <<0::256>>
      assert FeePayerPolicy.validate(valid_tx(calls: [build_call(@token, unknown)]), policy) == :ok
    end
  end

  describe "validate/2 — authorization list" do
    # One Tempo authorization-list entry. The policy rejects on presence alone,
    # so the entry contents are irrelevant.
    defp authorization_entry do
      %{
        chain_id: @moderato_chain_id,
        address: <<0::160>>,
        nonce: 0,
        signature: {:secp256k1, %{r: 1, s: 1, y_parity: 0}}
      }
    end

    # Rebuilds a valid tx with `entries` in its authorization list, round-tripped
    # through tempo-primitives so the list is what a decoded envelope carries.
    defp with_authorization_list(entries) do
      {:ok, raw} = Transaction.serialize(%{valid_tx() | tempo_authorization_list: entries})
      {:ok, tx} = Transaction.deserialize(raw)
      tx
    end

    test "rejects a transaction with a single-entry authorization list" do
      policy = FeePayerPolicy.resolve(@moderato_chain_id, nil)
      tx = with_authorization_list([authorization_entry()])

      assert {:error, reason} = FeePayerPolicy.validate(tx, policy)
      assert reason =~ "authorization list (1 entries)"
    end

    test "rejects a transaction with a multi-entry authorization list" do
      policy = FeePayerPolicy.resolve(@moderato_chain_id, nil)
      tx = with_authorization_list(for(_ <- 1..7, do: authorization_entry()))

      assert {:error, reason} = FeePayerPolicy.validate(tx, policy)
      assert reason =~ "authorization list (7 entries)"
    end

    test "accepts an empty authorization list" do
      policy = FeePayerPolicy.resolve(@moderato_chain_id, nil)
      assert FeePayerPolicy.validate(valid_tx(authorization_list: []), policy) == :ok
    end
  end

  describe "validate/3 — key authorization pinning" do
    defp verified_authorization do
      {_serialized, authorization, _rpc} =
        SubscriptionHelpers.signed_authorization(SubscriptionHelpers.subscription())

      authorization
    end

    defp key_auth_tx(authorization, opts \\ []) do
      valid_tx([key_authorization: authorization.field, valid_before: @now + 60] ++ opts)
    end

    test "rejects a transaction carrying a key authorization by default" do
      policy = FeePayerPolicy.resolve(@moderato_chain_id, nil)
      tx = key_auth_tx(verified_authorization())
      assert tx.key_authorization

      assert {:error, reason} = FeePayerPolicy.validate(tx, policy, @now)
      assert reason =~ "must not carry a key authorization"
    end

    test "accepts the exact key authorization the policy expects" do
      authorization = verified_authorization()

      policy =
        @moderato_chain_id
        |> FeePayerPolicy.resolve(nil)
        |> FeePayerPolicy.expect_key_authorization(authorization)

      assert policy.expected_key_authorization == authorization.field
      assert FeePayerPolicy.validate(key_auth_tx(authorization), policy, @now) == :ok
    end

    test "rejects a key authorization that differs from the expected one" do
      authorization = verified_authorization()

      policy =
        @moderato_chain_id
        |> FeePayerPolicy.resolve(nil)
        |> FeePayerPolicy.expect_key_authorization(authorization)

      # Flip one byte of the root signature inside the envelope field.
      [inner, <<first::8, rest::binary>>] = authorization.field
      mutated = %{authorization | field: [inner, <<Bitwise.bxor(first, 1)::8, rest::binary>>]}

      assert {:error, reason} = FeePayerPolicy.validate(key_auth_tx(mutated), policy, @now)
      assert reason =~ "does not match the verified authorization"
    end

    test "rejects a 14-field transaction when a key authorization is expected" do
      policy =
        @moderato_chain_id
        |> FeePayerPolicy.resolve(nil)
        |> FeePayerPolicy.expect_key_authorization(verified_authorization())

      tx = valid_tx(valid_before: @now + 60)
      assert tx.key_authorization == nil

      assert {:error, reason} = FeePayerPolicy.validate(tx, policy, @now)
      assert reason =~ "missing the expected key authorization"
    end

    test "expect_key_authorization/2 with nil clears a pinned authorization" do
      authorization = verified_authorization()

      policy =
        @moderato_chain_id
        |> FeePayerPolicy.resolve(nil)
        |> FeePayerPolicy.expect_key_authorization(authorization)
        |> FeePayerPolicy.expect_key_authorization(nil)

      assert policy.expected_key_authorization == nil
      assert {:error, reason} = FeePayerPolicy.validate(key_auth_tx(authorization), policy, @now)
      assert reason =~ "must not carry a key authorization"
    end

    test "resolve/2 never pins a key authorization from overrides" do
      policy = FeePayerPolicy.resolve(@moderato_chain_id, %{"expected_key_authorization" => [<<1>>]})
      assert policy.expected_key_authorization == nil
    end

    test "measure/3 reports the same envelope-field errors as validate/3" do
      authorization = verified_authorization()
      policy = FeePayerPolicy.resolve(@moderato_chain_id, nil)
      pinned = FeePayerPolicy.expect_key_authorization(policy, authorization)

      cases = [
        {with_authorization_list([authorization_entry()]), policy},
        {key_auth_tx(authorization), policy},
        {valid_tx(valid_before: @now + 60), pinned}
      ]

      for {tx, p} <- cases do
        assert {:error, reason} = FeePayerPolicy.measure(tx, p, @now)
        assert {:error, ^reason} = FeePayerPolicy.validate(tx, p, @now)
      end

      assert {:ok, %{total_fee: _, valid_before: _}} = FeePayerPolicy.measure(key_auth_tx(authorization), pinned, @now)
    end
  end
end
