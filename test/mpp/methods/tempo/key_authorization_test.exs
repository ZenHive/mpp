defmodule MPP.Methods.Tempo.KeyAuthorizationTest do
  use ExUnit.Case, async: true

  alias MPP.Methods.Tempo.KeyAuthorization
  alias MPP.Test.SubscriptionHelpers
  alias Onchain.Hash

  @transfer_selector "0xa9059cbb"
  @transfer_with_memo_selector "0x95777d59"
  @p256_order 0xFFFFFFFF00000000FFFFFFFFFFFFFFFFBCE6FAADA7179E84F3B9CAC2FC632551
  @secp256k1_order 0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEBAAEDCE6AF48A03BBFD25E8CD0364141

  test "deserializes, verifies, and reserializes a normative subscription authorization" do
    subscription = SubscriptionHelpers.subscription()
    {serialized, authorization, _rpc} = SubscriptionHelpers.signed_authorization(subscription)

    assert authorization.chain_id == SubscriptionHelpers.chain_id()
    assert authorization.key_type == :secp256k1
    assert authorization.key_id == SubscriptionHelpers.access_address()
    assert authorization.source == SubscriptionHelpers.root_address()
    assert authorization.witness == SubscriptionHelpers.challenge_witness(SubscriptionHelpers.challenge_id())
    assert authorization.is_admin == false
    assert authorization.account == nil
    assert KeyAuthorization.serialize(authorization) == serialized
    assert KeyAuthorization.transaction_field(authorization) == authorization.field

    assert :ok =
             KeyAuthorization.verify(authorization, subscription,
               chain_id: SubscriptionHelpers.chain_id(),
               access_key: SubscriptionHelpers.access_address(),
               key_type: :secp256k1,
               challenge_id: SubscriptionHelpers.challenge_id(),
               challenge_expires: DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601(),
               source: "did:pkh:eip155:#{SubscriptionHelpers.chain_id()}:#{SubscriptionHelpers.root_address()}"
             )
  end

  test "proof authorization preserves lifetime limits, recurring limits and constrained scopes" do
    access = decode_address(SubscriptionHelpers.access_address())
    token = decode_address(SubscriptionHelpers.token())
    recipient = decode_address(SubscriptionHelpers.recipient())
    selector = decode_hex!(@transfer_selector)
    limits = [[token, <<>>], [recipient, <<50>>, <<60>>]]
    scopes = [[token, [[selector, [recipient]]]]]
    fields = [encode_uint(42_431), <<>>, access, <<>>, limits, scopes]

    private = Base.decode16!(SubscriptionHelpers.root_private_key(), case: :mixed)
    digest = fields |> ExRLP.encode() |> Hash.keccak()

    signature =
      digest
      |> MPP.Test.TempoAccessKey.sign_proof!(private, decode_address(SubscriptionHelpers.root_address()))
      |> decode_hex!()

    assert {:ok, authorization} = KeyAuthorization.from_proof([fields, signature])
    assert authorization.source == SubscriptionHelpers.root_address()
    assert authorization.expiry == nil

    assert authorization.limits == [
             %{token: hex(token), amount: 0, period: nil},
             %{token: hex(recipient), amount: 50, period: 60}
           ]

    assert authorization.scopes == [%{target: hex(token), rules: [%{selector: selector, recipients: [hex(recipient)]}]}]
    assert authorization.field == [fields, signature]

    # A structurally valid signature cannot make an unregistrable grant valid.
    grant = Enum.take(fields, 3)

    for invalid <- [
          List.replace_at(grant, 0, <<0, 1>>),
          List.replace_at(grant, 1, <<0>>),
          List.replace_at(grant, 2, <<0::160>>),
          grant ++ [<<>>],
          grant ++ [<<0, 1>>],
          grant ++ [<<>>, [[token, <<0>>]]],
          grant ++ [<<>>, [[token, <<1::8, 0::128>>]]],
          grant ++ [<<>>, [[token, <<>>, <<>>]]],
          grant ++ [<<>>, [[token, <<1>>], [token, <<2>>]]],
          grant ++ [<<>>, <<>>, [[recipient, [[selector, [recipient]]]]]],
          grant ++ [<<>>, <<>>, [[token, [[<<99::32>>, [recipient]]]]]],
          grant ++ [<<>>, <<>>, [[token, [[selector, [recipient, recipient]]]]]],
          grant ++ [<<>>, <<>>, [[token, [[selector, [<<0::160>>]]]]]],
          grant ++ [<<>>, <<>>, [[token, [[selector, []], [selector, []]]]]],
          grant ++ [<<>>, <<>>, scopes ++ scopes],
          grant ++ [<<>>, <<>>, <<>>, <<>>, <<1>>]
        ] do
      assert {:error, "invalid proof key authorization"} = KeyAuthorization.from_proof([invalid, signature])
    end
  end

  test "builds the normative wallet_authorizeAccessKey parameter shape" do
    subscription = SubscriptionHelpers.subscription(amount: "16", period_unit: :week, period_count: "2")

    assert {:ok, params} =
             KeyAuthorization.wallet_params(subscription,
               access_key: SubscriptionHelpers.access_address(),
               key_type: :secp256k1,
               challenge_id: SubscriptionHelpers.challenge_id()
             )

    assert params["address"] == SubscriptionHelpers.access_address()
    assert params["keyType"] == "secp256k1"
    assert params["witness"] == hex(SubscriptionHelpers.challenge_witness(SubscriptionHelpers.challenge_id()))
    assert [%{"limit" => "0x10", "period" => 1_209_600, "token" => token}] = params["limits"]
    assert token == String.downcase(SubscriptionHelpers.token())

    assert [transfer, transfer_with_memo] = params["scopes"]

    assert transfer == %{
             "address" => String.downcase(SubscriptionHelpers.token()),
             "selector" => @transfer_selector,
             "recipients" => [String.downcase(SubscriptionHelpers.recipient())]
           }

    assert transfer_with_memo["selector"] == @transfer_with_memo_selector

    for {input, wire} <- [{"secp256k1", "secp256k1"}, {"p256", "p256"}, {"webAuthn", "webAuthn"}] do
      assert {:ok, %{"keyType" => ^wire}} =
               KeyAuthorization.wallet_params(subscription,
                 access_key: SubscriptionHelpers.access_address(),
                 key_type: input
               )
    end

    {_serialized, zero_tagged, _rpc} = SubscriptionHelpers.signed_authorization(subscription, key_type: <<0>>)
    assert zero_tagged.key_type == :secp256k1
  end

  test "decodes the exact RPC object returned by wallet_authorizeAccessKey" do
    subscription = SubscriptionHelpers.subscription()
    {serialized, authorization, rpc} = SubscriptionHelpers.signed_authorization(subscription)

    assert {:ok, decoded} = KeyAuthorization.from_rpc(rpc)
    assert KeyAuthorization.serialize(decoded) == serialized
    assert decoded.witness == authorization.witness

    assert {:error, "wallet_authorizeAccessKey returned an invalid keyAuthorization"} =
             KeyAuthorization.from_rpc(%{})

    assert {:error, "wallet returned an invalid primitive signature"} =
             KeyAuthorization.from_rpc(%{rpc | "signature" => %{"type" => "keychain"}})
  end

  test "binds the authorization witness to the issuing challenge id" do
    subscription = SubscriptionHelpers.subscription()
    other_challenge = SubscriptionHelpers.unique_challenge_id()
    {_serialized, matching, _rpc} = SubscriptionHelpers.signed_authorization(subscription)

    {_serialized, mismatched, _rpc} =
      SubscriptionHelpers.signed_authorization(subscription, challenge_id: other_challenge)

    {_serialized, unbound, _rpc} = SubscriptionHelpers.signed_authorization(subscription, omit_witness: true)

    assert :ok = verify(matching, subscription)

    assert {:error, "keyAuthorization challenge mismatch"} = verify(mismatched, subscription)
    assert {:error, "keyAuthorization challenge mismatch"} = verify(unbound, subscription)

    assert {:error, "challenge id must encode 32 bytes"} =
             KeyAuthorization.verify(matching, subscription,
               chain_id: SubscriptionHelpers.chain_id(),
               access_key: SubscriptionHelpers.access_address(),
               key_type: :secp256k1,
               challenge_id: "not-32-bytes"
             )

    assert {:ok, params} =
             KeyAuthorization.wallet_params(subscription,
               access_key: SubscriptionHelpers.access_address(),
               key_type: :secp256k1
             )

    refute Map.has_key?(params, "witness")

    assert {:error, "challenge id must encode 32 bytes"} =
             KeyAuthorization.wallet_params(subscription,
               access_key: SubscriptionHelpers.access_address(),
               key_type: :secp256k1,
               challenge_id: "not-32-bytes"
             )
  end

  test "decodes ox trailing admin and account fields and rejects them on the subscription path" do
    subscription = SubscriptionHelpers.subscription()
    account = decode_address(SubscriptionHelpers.root_address())

    {_serialized, admin, rpc} =
      SubscriptionHelpers.signed_authorization(subscription, extra_trailing: [<<1>>], is_admin: true)

    assert admin.is_admin
    assert {:ok, from_admin} = KeyAuthorization.from_rpc(rpc)
    assert from_admin.is_admin
    assert {:error, "keyAuthorization admin keys are not supported"} = verify(admin, subscription)

    {_serialized, bound, _rpc} =
      SubscriptionHelpers.signed_authorization(subscription,
        extra_trailing: [<<1>>, account],
        is_admin: true,
        account: SubscriptionHelpers.root_address()
      )

    assert bound.account == SubscriptionHelpers.root_address()
    assert {:error, "keyAuthorization admin keys are not supported"} = verify(bound, subscription)

    {_serialized, account_only, account_rpc} =
      SubscriptionHelpers.signed_authorization(subscription,
        extra_trailing: [<<>>, account],
        account: SubscriptionHelpers.root_address()
      )

    assert account_only.account == SubscriptionHelpers.root_address()
    refute account_only.is_admin
    assert {:ok, from_account} = KeyAuthorization.from_rpc(account_rpc)
    assert from_account.account == SubscriptionHelpers.root_address()
    assert {:error, "keyAuthorization account-bound keys are not supported"} = verify(account_only, subscription)
  end

  test "verifies p256 and WebAuthn primitive signatures returned by the wallet" do
    subscription = SubscriptionHelpers.subscription()

    for key_type <- [:p256, :p256_prehash, :web_authn] do
      rpc = signed_p256_rpc(subscription, key_type)
      key_type = if key_type == :p256_prehash, do: :p256, else: key_type
      assert {:ok, authorization} = KeyAuthorization.from_rpc(rpc)
      assert authorization.key_type == key_type

      assert :ok =
               KeyAuthorization.verify(authorization, subscription,
                 chain_id: SubscriptionHelpers.chain_id(),
                 access_key: SubscriptionHelpers.access_address(),
                 key_type: key_type,
                 challenge_id: SubscriptionHelpers.challenge_id()
               )
    end
  end

  test "rejects a p256 signature whose preHash flag does not match the signed message" do
    subscription = SubscriptionHelpers.subscription()

    for key_type <- [:p256_wrong_flag, :p256_prehash_wrong_flag] do
      rpc = signed_p256_rpc(subscription, key_type)
      assert {:error, "keyAuthorization signature is invalid"} = KeyAuthorization.from_rpc(rpc)
    end
  end

  test "rejects high-s p256 and WebAuthn signatures as Tempo does" do
    subscription = SubscriptionHelpers.subscription()

    for key_type <- [:p256, :web_authn] do
      rpc = signed_p256_rpc(subscription, key_type)
      low_s = rpc["signature"]["s"] |> String.trim_leading("0x") |> Base.decode16!(case: :lower)
      high_s = @p256_order - :binary.decode_unsigned(low_s)
      rpc = put_in(rpc, ["signature", "s"], fixed_hex(high_s))

      assert {:error, "keyAuthorization signature is invalid"} = KeyAuthorization.from_rpc(rpc)
    end
  end

  test "rejects a high-s secp256k1 signature as Tempo does" do
    subscription = SubscriptionHelpers.subscription()
    {_serialized, _authorization, rpc} = SubscriptionHelpers.signed_authorization(subscription)
    assert {:ok, _authorization} = KeyAuthorization.from_rpc(rpc)

    low_s = hex_to_integer(rpc["signature"]["s"])
    parity = hex_to_integer(rpc["signature"]["yParity"])

    # The malleated twin (n - s, flipped parity) recovers the same signer.
    high_s_rpc =
      rpc
      |> put_in(["signature", "s"], fixed_hex(@secp256k1_order - low_s))
      |> put_in(["signature", "yParity"], "0x" <> Integer.to_string(1 - parity, 16))

    assert {:error, "keyAuthorization signature is invalid"} = KeyAuthorization.from_rpc(high_s_rpc)
  end

  test "rejects broader, incomplete, or mismatched authorization fields" do
    subscription = SubscriptionHelpers.subscription()
    recipient_bytes = decode_address(SubscriptionHelpers.recipient())

    cases = [
      {[chain_id: 1], "keyAuthorization chainId mismatch"},
      {[access_key: "0x9999999999999999999999999999999999999999"], "keyAuthorization access key mismatch"},
      {[limits: []], "keyAuthorization must contain exactly one token limit"},
      {[limits: [valid_limit(subscription), valid_limit(subscription)]],
       "keyAuthorization must contain exactly one token limit"},
      {[
         limits: [
           [decode_address("0x9999999999999999999999999999999999999999"), encode_uint(1_000_000), encode_uint(86_400)]
         ]
       ], "keyAuthorization currency mismatch"},
      {[limits: [[decode_address(subscription.currency), encode_uint(1), encode_uint(86_400)]]],
       "keyAuthorization amount mismatch"},
      {[limits: [[decode_address(subscription.currency), encode_uint(1_000_000), encode_uint(1)]]],
       "keyAuthorization period mismatch"},
      {[scopes: []], "keyAuthorization must contain exactly one restricted call target"},
      {[scopes: [valid_scope(subscription), valid_scope(subscription)]],
       "keyAuthorization must contain exactly one restricted call target"},
      {[scopes: [[decode_address("0x9999999999999999999999999999999999999999"), valid_rules(subscription)]]],
       "keyAuthorization call target mismatch"},
      {[rules: []], "keyAuthorization must use explicit selector rules"},
      {[rules: [valid_transfer_rule(subscription), valid_transfer_rule(subscription)]],
       "keyAuthorization contains a duplicate selector"},
      {[rules: [valid_transfer_rule(subscription)]], "keyAuthorization must allow transferWithMemo"},
      {[rules: [[<<0x09, 0x5E, 0xA7, 0xB3>>, [recipient_bytes]]]], "keyAuthorization selector not allowed"},
      {[rules: [valid_transfer_rule(subscription), [<<0x09, 0x5E, 0xA7, 0xB3>>, [recipient_bytes]]]],
       "keyAuthorization selector not allowed"},
      {[rules: [[<<0xA9, 0x05, 0x9C, 0xBB>>, []]]], "keyAuthorization recipient mismatch"}
    ]

    for {authorization_opts, expected_error} <- cases do
      {_serialized, authorization, _rpc} =
        SubscriptionHelpers.signed_authorization(subscription, authorization_opts)

      assert {:error, ^expected_error} = verify(authorization, subscription)
    end
  end

  test "accepts a transferWithMemo-only authorization matching the mppx grant" do
    subscription = SubscriptionHelpers.subscription()
    recipient_bytes = decode_address(SubscriptionHelpers.recipient())

    {_serialized, authorization, _rpc} =
      SubscriptionHelpers.signed_authorization(subscription,
        rules: [[<<0x95, 0x77, 0x7D, 0x59>>, [recipient_bytes]]]
      )

    assert :ok = verify(authorization, subscription)
  end

  test "rejects a declared source that does not match the root signature" do
    subscription = SubscriptionHelpers.subscription()
    {_serialized, authorization, _rpc} = SubscriptionHelpers.signed_authorization(subscription)

    assert {:error, "credential source does not match signature"} =
             KeyAuthorization.verify(authorization, subscription,
               chain_id: SubscriptionHelpers.chain_id(),
               access_key: SubscriptionHelpers.access_address(),
               key_type: :secp256k1,
               challenge_id: SubscriptionHelpers.challenge_id(),
               source: "did:pkh:eip155:#{SubscriptionHelpers.chain_id()}:0x9999999999999999999999999999999999999999"
             )

    assert {:error, "credential source is invalid"} =
             KeyAuthorization.verify(authorization, subscription,
               chain_id: SubscriptionHelpers.chain_id(),
               access_key: SubscriptionHelpers.access_address(),
               key_type: :secp256k1,
               challenge_id: SubscriptionHelpers.challenge_id(),
               source: "not-a-did"
             )

    assert {:error, "credential source chain mismatch"} =
             KeyAuthorization.verify(authorization, subscription,
               chain_id: SubscriptionHelpers.chain_id(),
               access_key: SubscriptionHelpers.access_address(),
               key_type: :secp256k1,
               challenge_id: SubscriptionHelpers.challenge_id(),
               source: "did:pkh:eip155:1:#{SubscriptionHelpers.root_address()}"
             )
  end

  test "rejects unrepresentable Tempo timing" do
    month = SubscriptionHelpers.subscription(period_unit: :month)
    assert {:error, "Tempo subscriptions support periodUnit day or week"} = KeyAuthorization.period_seconds(month)

    overflow = SubscriptionHelpers.subscription(period_count: "213503982334602")

    assert {:error, "subscription period cannot be represented as an unsigned 64-bit integer"} =
             KeyAuthorization.period_seconds(overflow)

    fractional = SubscriptionHelpers.subscription(subscription_expires: "2027-01-01T00:00:00.001Z")

    assert {:error, "subscriptionExpires must be representable as whole seconds"} =
             KeyAuthorization.wallet_params(fractional,
               access_key: SubscriptionHelpers.access_address(),
               key_type: :secp256k1
             )

    missing = Map.put(SubscriptionHelpers.subscription(), :subscription_expires, nil)

    assert {:error, "Tempo subscriptions require subscriptionExpires"} =
             KeyAuthorization.wallet_params(missing,
               access_key: SubscriptionHelpers.access_address(),
               key_type: :secp256k1
             )

    invalid = Map.put(SubscriptionHelpers.subscription(), :subscription_expires, "invalid")

    assert {:error, "subscriptionExpires is invalid"} =
             KeyAuthorization.wallet_params(invalid,
               access_key: SubscriptionHelpers.access_address(),
               key_type: :secp256k1
             )

    subscription = SubscriptionHelpers.subscription()
    {_serialized, authorization, _rpc} = SubscriptionHelpers.signed_authorization(subscription)

    assert {:error, "subscriptionExpires must be strictly later than challenge expires"} =
             KeyAuthorization.verify(authorization, subscription,
               chain_id: SubscriptionHelpers.chain_id(),
               access_key: SubscriptionHelpers.access_address(),
               key_type: :secp256k1,
               challenge_id: SubscriptionHelpers.challenge_id(),
               challenge_expires: subscription.subscription_expires
             )
  end

  test "rejects malformed wire payloads and signatures" do
    for value <- [nil, "0x", "0xzz", "0xc0", "0xdeadbeef"] do
      assert {:error, _reason} = KeyAuthorization.deserialize(value)
    end

    subscription = SubscriptionHelpers.subscription()
    {serialized, _authorization, _rpc} = SubscriptionHelpers.signed_authorization(subscription)
    decoded = Base.decode16!(String.replace_prefix(serialized, "0x", ""), case: :mixed)
    [authorization, _signature] = ExRLP.decode(decoded)
    malformed = "0x" <> Base.encode16(ExRLP.encode([authorization, <<0>>]), case: :lower)

    assert {:error, "keyAuthorization must use a primitive signature"} =
             KeyAuthorization.deserialize(malformed)
  end

  test "rejects malformed decoded authorization fields before signature verification" do
    subscription = SubscriptionHelpers.subscription()
    {serialized, _authorization, _rpc} = SubscriptionHelpers.signed_authorization(subscription)
    [authorization, signature] = decode_serialized(serialized)
    token = decode_address(subscription.currency)
    recipient = decode_address(subscription.recipient)
    valid_rules = [[decode_hex!(@transfer_selector), [recipient]]]
    valid_limit = [token, encode_uint(1_000_000), encode_uint(86_400)]

    cases = [
      {[], "unsupported or missing fields"},
      {List.replace_at(authorization, 0, []), "invalid keyAuthorization chainId"},
      {List.replace_at(authorization, 1, <<3>>), "invalid keyAuthorization key type"},
      {List.replace_at(authorization, 2, <<1>>), "invalid access key address"},
      {List.replace_at(authorization, 3, <<>>), "invalid keyAuthorization expiry"},
      {List.replace_at(authorization, 4, <<>>), "invalid keyAuthorization token limits"},
      {List.replace_at(authorization, 4, [[<<1>>, encode_uint(1), encode_uint(1)]]), "invalid limit token address"},
      {List.replace_at(authorization, 4, [[token]]), "invalid keyAuthorization token limit"},
      {List.replace_at(authorization, 4, [[token, encode_uint(1), <<>>]]), "invalid keyAuthorization limit period"},
      {List.replace_at(authorization, 5, <<>>), "invalid keyAuthorization call scopes"},
      {List.replace_at(authorization, 5, [[<<1>>, valid_rules]]), "invalid scope target address"},
      {List.replace_at(authorization, 5, [[token]]), "invalid keyAuthorization call scope"},
      {List.replace_at(authorization, 5, [[token, [[<<1>>, [recipient]]]]]), "invalid keyAuthorization selector rule"},
      {List.replace_at(authorization, 5, [[token, [[decode_hex!(@transfer_selector), [<<1>>]]]]]),
       "invalid scope recipient address"},
      {List.replace_at(authorization, 6, <<1>>), "keyAuthorization witness must be exactly 32 bytes"},
      {authorization ++ [<<2>>], "invalid keyAuthorization admin marker"},
      {authorization ++ [<<1>>, <<1>>], "invalid keyAuthorization account address"},
      {authorization ++ [<<>>, <<>>, <<>>, <<>>], "unsupported or missing fields"},
      {List.replace_at(authorization, 4, [valid_limit]), nil}
    ]

    for {mutated, expected} <- cases do
      result = deserialize_fields(mutated, signature)

      if expected do
        assert {:error, reason} = result
        assert reason =~ expected
      else
        assert {:ok, _authorization} = result
      end
    end

    # Proof-path bounds: non-list limits/scopes and non-address limit token
    key_bin = decode_address(SubscriptionHelpers.access_address())

    assert {:error, "invalid proof key authorization"} =
             KeyAuthorization.from_proof([[<<1>>, <<>>, key_bin, <<>>, "bad"], <<>>])

    assert {:error, "invalid proof key authorization"} =
             KeyAuthorization.from_proof([[<<1>>, <<>>, key_bin, <<>>, <<>>, "bad"], <<>>])

    assert {:error, "invalid proof key authorization"} =
             KeyAuthorization.from_proof([[<<1>>, <<>>, key_bin, <<>>, [[<<1>>, <<1>>]]], <<>>])
  end

  test "rejects invalid verifier inputs and subscription mismatches" do
    subscription = SubscriptionHelpers.subscription()
    {_serialized, authorization, _rpc} = SubscriptionHelpers.signed_authorization(subscription)

    invalid_opts = [
      {[chain_id: -1, access_key: SubscriptionHelpers.access_address(), key_type: :secp256k1], "invalid chain_id"},
      {[chain_id: SubscriptionHelpers.chain_id(), access_key: "invalid", key_type: :secp256k1],
       "access_key must be an address"},
      {[chain_id: SubscriptionHelpers.chain_id(), access_key: SubscriptionHelpers.access_address(), key_type: :rsa],
       "invalid subscription access key type"},
      {[chain_id: SubscriptionHelpers.chain_id(), access_key: SubscriptionHelpers.access_address(), key_type: :p256],
       "keyAuthorization key type mismatch"}
    ]

    for {opts, reason} <- invalid_opts do
      assert {:error, ^reason} = KeyAuthorization.verify(authorization, subscription, opts)
    end

    assert {:error, "subscription amount is invalid"} = verify(authorization, %{subscription | amount: "invalid"})

    later_expiry =
      subscription.subscription_expires
      |> DateTime.from_iso8601()
      |> elem(1)
      |> DateTime.shift(second: 1)
      |> DateTime.to_iso8601()

    assert {:error, "keyAuthorization expiry mismatch"} =
             verify(authorization, %{subscription | subscription_expires: later_expiry})
  end

  test "rejects every malformed wallet keyAuthorization response boundary" do
    subscription = SubscriptionHelpers.subscription()
    {_serialized, _authorization, rpc} = SubscriptionHelpers.signed_authorization(subscription)

    cases = [
      Map.put(rpc, "chainId", "0xzz"),
      Map.put(rpc, "keyType", "rsa"),
      Map.put(rpc, "keyId", "0x01"),
      Map.put(rpc, "expiry", -1),
      Map.put(rpc, "limits", "invalid"),
      Map.put(rpc, "limits", [%{}]),
      put_in(rpc, ["limits", Access.at(0), "token"], "0x01"),
      put_in(rpc, ["limits", Access.at(0), "limit"], "invalid"),
      Map.put(rpc, "allowedCalls", "invalid"),
      Map.put(rpc, "allowedCalls", [%{}]),
      put_in(rpc, ["allowedCalls", Access.at(0), "target"], "0x01"),
      put_in(rpc, ["allowedCalls", Access.at(0), "selectorRules"], "invalid"),
      put_in(rpc, ["allowedCalls", Access.at(0), "selectorRules", Access.at(0), "selector"], "0x01"),
      put_in(rpc, ["allowedCalls", Access.at(0), "selectorRules", Access.at(0), "recipients"], ["0x01"]),
      put_in(rpc, ["signature", "r"], "invalid"),
      put_in(rpc, ["signature", "yParity"], 2),
      Map.put(rpc, "witness", "0x01"),
      Map.put(rpc, "isAdmin", "yes"),
      Map.put(rpc, "account", "0x01")
    ]

    for malformed <- cases do
      assert {:error, reason} = KeyAuthorization.from_rpc(malformed)
      assert is_binary(reason)
    end

    integer_rpc =
      rpc
      |> Map.put("chainId", SubscriptionHelpers.chain_id())
      |> Map.update!("expiry", &hex_to_integer/1)
      |> update_in(["limits", Access.at(0), "limit"], &hex_to_integer/1)
      |> update_in(["limits", Access.at(0), "period"], &hex_to_integer/1)
      |> update_in(["signature", "r"], &hex_to_integer/1)
      |> update_in(["signature", "s"], &hex_to_integer/1)
      |> update_in(["signature"], &Map.delete(&1, "yParity"))

    assert {:ok, _authorization} = KeyAuthorization.from_rpc(integer_rpc)
  end

  defp verify(authorization, subscription) do
    KeyAuthorization.verify(authorization, subscription,
      chain_id: SubscriptionHelpers.chain_id(),
      access_key: SubscriptionHelpers.access_address(),
      key_type: :secp256k1,
      challenge_id: SubscriptionHelpers.challenge_id()
    )
  end

  defp signed_p256_rpc(subscription, key_type) do
    {_serialized, _authorization, rpc} = SubscriptionHelpers.signed_authorization(subscription)
    rpc = Map.put(rpc, "keyType", if(key_type == :web_authn, do: "webAuthn", else: "p256"))
    authorization = rpc_authorization(rpc)
    digest = authorization |> ExRLP.encode() |> Hash.keccak()
    {public_key, private_key} = :crypto.generate_key(:ecdh, :secp256r1)
    <<4, x::binary-size(32), y::binary-size(32)>> = public_key

    signature =
      case key_type do
        :p256 -> p256_rpc_signature(digest, false, false, private_key, x, y)
        :p256_prehash -> p256_rpc_signature(digest, true, true, private_key, x, y)
        :p256_wrong_flag -> p256_rpc_signature(digest, true, false, private_key, x, y)
        :p256_prehash_wrong_flag -> p256_rpc_signature(digest, false, true, private_key, x, y)
        :web_authn -> web_authn_rpc_signature(digest, private_key, x, y)
      end

    Map.put(rpc, "signature", signature)
  end

  # preHash = false signs the keccak digest itself; true signs SHA256(digest), as mpp-rs does.
  defp p256_rpc_signature(digest, sign_sha256?, prehash_flag, private_key, x, y) do
    {r, s} =
      if sign_sha256?,
        do: ecdsa_signature(digest, :sha256, private_key),
        else: ecdsa_signature({:digest, digest}, :sha256, private_key)

    %{
      "type" => "p256",
      "r" => fixed_hex(r),
      "s" => fixed_hex(s),
      "pubKeyX" => hex(x),
      "pubKeyY" => hex(y),
      "preHash" => prehash_flag
    }
  end

  defp web_authn_rpc_signature(digest, private_key, x, y) do
    authenticator_data = :binary.copy(<<0>>, 37)
    client_data = Jason.encode!(%{"challenge" => Base.url_encode64(digest, padding: false)})
    signed = authenticator_data <> :crypto.hash(:sha256, client_data)
    {r, s} = ecdsa_signature(signed, :sha256, private_key)

    %{
      "type" => "webAuthn",
      "webauthnData" => hex(authenticator_data <> client_data),
      "r" => fixed_hex(r),
      "s" => fixed_hex(s),
      "pubKeyX" => hex(x),
      "pubKeyY" => hex(y)
    }
  end

  defp ecdsa_signature(payload, digest_type, private_key) do
    der = :crypto.sign(:ecdsa, digest_type, payload, [private_key, :secp256r1])
    {:"ECDSA-Sig-Value", r, s} = :public_key.der_decode(:"ECDSA-Sig-Value", der)
    {r, if(s > div(@p256_order, 2), do: @p256_order - s, else: s)}
  end

  defp rpc_authorization(rpc) do
    key_type = if rpc["keyType"] == "p256", do: <<1>>, else: <<2>>

    limits =
      Enum.map(rpc["limits"], fn limit ->
        [
          decode_address(limit["token"]),
          encode_uint(hex_to_integer(limit["limit"])),
          encode_uint(hex_to_integer(limit["period"]))
        ]
      end)

    scopes =
      Enum.map(rpc["allowedCalls"], fn scope ->
        rules =
          Enum.map(scope["selectorRules"], fn rule ->
            [decode_hex!(rule["selector"]), Enum.map(rule["recipients"], &decode_address/1)]
          end)

        [decode_address(scope["target"]), rules]
      end)

    [
      encode_uint(hex_to_integer(rpc["chainId"])),
      key_type,
      decode_address(rpc["keyId"]),
      encode_uint(hex_to_integer(rpc["expiry"])),
      limits,
      scopes
      | rpc_trailing(rpc)
    ]
  end

  defp rpc_trailing(%{"witness" => witness}) when is_binary(witness), do: [decode_hex!(witness)]
  defp rpc_trailing(_rpc), do: []

  defp deserialize_fields(authorization, signature) do
    [authorization, signature]
    |> ExRLP.encode()
    |> hex()
    |> KeyAuthorization.deserialize()
  end

  defp decode_serialized("0x" <> value), do: value |> Base.decode16!(case: :mixed) |> ExRLP.decode()

  defp valid_limit(subscription) do
    [decode_address(subscription.currency), encode_uint(String.to_integer(subscription.amount)), encode_uint(86_400)]
  end

  defp valid_scope(subscription), do: [decode_address(subscription.currency), valid_rules(subscription)]
  defp valid_rules(subscription), do: [valid_transfer_rule(subscription)]
  defp valid_transfer_rule(subscription), do: [decode_hex!(@transfer_selector), [decode_address(subscription.recipient)]]

  defp decode_address("0x" <> address), do: Base.decode16!(address, case: :mixed)
  defp decode_hex!("0x" <> value), do: Base.decode16!(value, case: :mixed)
  defp encode_uint(0), do: <<>>
  defp encode_uint(value), do: :binary.encode_unsigned(value)
  defp fixed_hex(value), do: value |> :binary.encode_unsigned() |> left_pad(32) |> hex()
  defp left_pad(value, size), do: :binary.copy(<<0>>, size - byte_size(value)) <> value
  defp hex(value), do: "0x" <> Base.encode16(value, case: :lower)
  defp hex_to_integer("0x" <> value), do: String.to_integer(value, 16)
end
