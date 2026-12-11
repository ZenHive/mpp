defmodule MPP.Methods.Tempo.ProofTest do
  use ExUnit.Case, async: true
  use Onchain.Hex

  alias MPP.Methods.Tempo.KeyAuthorization
  alias MPP.Methods.Tempo.Proof
  alias MPP.Methods.Tempo.ProofSignature
  alias Onchain.Recover
  alias Onchain.Signer.Secp256k1

  # Pinned from refs/mppx/src/tempo/Proof.conformance.test.ts (wallet-bound MPP v3).
  @vector_account "0x1a642f0E3c3aF545E7AcBD38b07251B3990914F1"
  @vector_chain_id 42_431
  @vector_challenge_id "kM9xPqWvT2nJrHsY4aDfEb"
  @vector_realm "api.example.com"
  @vector_digest "0x3860a700a55e02ad3c2dc047e92489feceecbdb0a801d948e1d9f0b61ea9bc3f"
  @vector_signature "0x53f5d64d9f995e841b4212639b2e17e508e96752e10316df3814a16443dcbdb626c082190a4c3ecc3148101eb443d15bd83b579380b1be735a9c99f0df36c9fe1b"

  defp vector_params do
    %{
      account: @vector_account,
      chain_id: @vector_chain_id,
      challenge_id: @vector_challenge_id,
      realm: @vector_realm
    }
  end

  describe "conformance vector (mppx Proof.conformance.test.ts)" do
    test "hash matches the deterministic EIP-712 digest" do
      assert vector_params() |> Proof.hash() |> to_hex() |> String.downcase() ==
               String.downcase(@vector_digest)
    end

    test "signature recovers to the bound wallet" do
      assert :ok = Proof.verify_signature(vector_params(), @vector_signature, @vector_account)
    end

    test "digest changes when account is swapped" do
      other = "0x000000000000000000000000000000000000dEaD"

      refute Proof.hash(Map.put(vector_params(), :account, other)) ==
               Proof.hash(vector_params())
    end

    test "rejects malformed signature hex" do
      assert {:error, "invalid proof signature"} =
               Proof.verify_signature(vector_params(), "0xdead", @vector_account)
    end

    test "rejects invalid expected account without raising" do
      assert {:error, "invalid proof account address"} =
               Proof.verify_signature(vector_params(), @vector_signature, "0xdead")
    end

    test "rejects signature that fails recovery" do
      bad_sig = "0x" <> String.duplicate("ab", 65)

      assert {:error, "proof signature recovery failed"} =
               Proof.verify_signature(vector_params(), bad_sig, @vector_account)
    end
  end

  # viem 2.57.1 fixture from mpp-rs #664 (75a0538),
  # refs/mpp-rs/src/protocol/methods/tempo/proof.rs:424-500: the proof typed
  # data for root key 0x11..11, signed by that key and as a Keychain V2
  # envelope by access key 0x22..22.
  describe "viem keychain V2 vector (mpp-rs proof.rs)" do
    @viem_proof_hash "0x2db9f3ad46355ef4479f0b322396221c624618117d42cfa3ddcce707682ab155"
    @viem_signature "0x3baf02ba159042829a9bcaa17774cecb25b0194cccff0dd076db7474befcaa2b26592fc409ed59c24888f9d3b276debe61696c86793e9a35632cbff79c3496d01c"
    @viem_keychain_signature "0x0419e7e376e7c213b7e7e7e46cc70a5dd086daff2aa64ad10a15b8ed2c208c147daf58f5ec3989b4de18173565f10d3acad84fc1cf3ccc20181099d57723b7b9f9ed3821442c44f641e0eb4e8a4f2965d15be9e8621c"

    defp fixture_address(byte) do
      {:ok, address} = Secp256k1.get_address(:binary.copy(<<byte>>, 32))
      "0x" <> Base.encode16(address, case: :lower)
    end

    defp viem_params do
      %{
        account: fixture_address(0x11),
        chain_id: 42_431,
        challenge_id: "kM9xPqWvT2nJrHsY4aDfEb",
        realm: "api.example.com"
      }
    end

    test "the proof hash and the root signature match viem" do
      assert viem_params() |> Proof.hash() |> to_hex() |> String.downcase() == @viem_proof_hash
      assert :ok = Proof.verify_signature(viem_params(), @viem_signature, fixture_address(0x11))
    end

    test "the keychain V2 envelope recovers the access key for its own user only" do
      root = fixture_address(0x11)
      access = fixture_address(0x22)

      assert {:ok, signer} = Proof.recover_authorized_proof_signer(viem_params(), @viem_keychain_signature, root)
      assert Onchain.Address.equal?(signer, access)

      assert {:error, "proof signature recovery failed"} =
               Proof.recover_authorized_proof_signer(
                 %{viem_params() | account: fixture_address(0x33)},
                 @viem_keychain_signature,
                 fixture_address(0x33)
               )
    end

    @tag :cross_validation
    test "decodes an ox/tempo pre-authorization around the mpp-rs keychain V2 proof" do
      # refs/mpp-rs/src/protocol/methods/tempo/proof.rs:490 pins the inner bytes.
      # refs/mppx/src/tempo/server/Charge.test.ts:5050 signs this minimal authorization.
      rt = start_supervised!({QuickBEAM, apis: :browser})
      entry = Path.join(__DIR__, "pre_authorized_proof.mjs")
      {bundle, status} = System.cmd("npx", ["esbuild", entry, "--bundle", "--format=iife", "--target=es2020"])
      assert status == 0, "Failed to bundle ox/tempo"
      assert {:ok, _} = QuickBEAM.eval(rt, bundle)
      root = fixture_address(0x11)
      access = fixture_address(0x22)

      assert {:ok, [wrapped, signed_authorization]} =
               QuickBEAM.call(rt, "preAuthorizedProof", [access, @viem_keychain_signature])

      assert {:ok, {:keychain, ^root, _, :v2} = keychain} =
               ProofSignature.deserialize(@viem_keychain_signature)

      assert {:ok, {:pre_authorized, ^keychain, authorization}} = ProofSignature.deserialize(wrapped)
      assert authorization.source == root
      assert authorization.key_id == access
      assert authorization.chain_id == 42_431
      assert KeyAuthorization.serialize(authorization) == signed_authorization
    end
  end

  describe "access-key proof signer recovery (mppx Charge.test.ts)" do
    @root_private_key "01" |> String.duplicate(32) |> Base.decode16!(case: :mixed)
    @access_private_key "02" |> String.duplicate(32) |> Base.decode16!(case: :mixed)

    test "recovers access key when proof is bound to root account" do
      {:ok, root_address} = Secp256k1.get_address(@root_private_key)
      {:ok, access_address} = Secp256k1.get_address(@access_private_key)
      root_hex = "0x" <> Base.encode16(root_address, case: :lower)

      params = %{
        account: root_hex,
        chain_id: @vector_chain_id,
        challenge_id: @vector_challenge_id,
        realm: @vector_realm
      }

      signature = sign_proof_digest!(Proof.hash(params), @access_private_key, access_address)

      refute Proof.verify_signature(params, signature, root_hex) == :ok

      assert {:ok, recovered} =
               Proof.recover_authorized_proof_signer(params, signature, root_hex)

      assert String.downcase(recovered) == String.downcase("0x" <> Base.encode16(access_address, case: :lower))
    end

    test "still recovers signer when claimed source differs (authorization checked later)" do
      {:ok, root_address} = Secp256k1.get_address(@root_private_key)
      {:ok, access_address} = Secp256k1.get_address(@access_private_key)
      root_hex = "0x" <> Base.encode16(root_address, case: :lower)
      other_root = "0x000000000000000000000000000000000000bEEF"
      access_hex = "0x" <> Base.encode16(access_address, case: :lower)

      params = %{
        account: root_hex,
        chain_id: @vector_chain_id,
        challenge_id: @vector_challenge_id,
        realm: @vector_realm
      }

      signature = sign_proof_digest!(Proof.hash(params), @access_private_key, access_address)

      assert {:ok, recovered} = Proof.recover_authorized_proof_signer(params, signature, other_root)
      assert String.downcase(recovered) == String.downcase(access_hex)
    end

    test "recovers access key from keychain v2 envelope when root matches source" do
      {:ok, root_address} = Secp256k1.get_address(@root_private_key)
      {:ok, access_address} = Secp256k1.get_address(@access_private_key)
      root_hex = "0x" <> Base.encode16(root_address, case: :lower)

      params = %{
        account: root_hex,
        chain_id: @vector_chain_id,
        challenge_id: @vector_challenge_id,
        realm: @vector_realm
      }

      digest = Proof.hash(params)
      keychain_payload = Onchain.Hash.keccak(<<0x04>> <> digest <> root_address)
      inner = sign_proof_digest!(keychain_payload, @access_private_key, access_address)
      signature = wrap_keychain_v2!(root_address, inner)

      assert {:ok, recovered} = Proof.recover_authorized_proof_signer(params, signature, root_hex)

      assert String.downcase(recovered) ==
               String.downcase("0x" <> Base.encode16(access_address, case: :lower))
    end

    test "rejects keychain envelope when user address does not match source" do
      {:ok, root_address} = Secp256k1.get_address(@root_private_key)
      {:ok, access_address} = Secp256k1.get_address(@access_private_key)
      root_hex = "0x" <> Base.encode16(root_address, case: :lower)

      other_root =
        Base.decode16!(String.replace_prefix("0x000000000000000000000000000000000000bEEF", "0x", ""), case: :mixed)

      params = %{
        account: root_hex,
        chain_id: @vector_chain_id,
        challenge_id: @vector_challenge_id,
        realm: @vector_realm
      }

      digest = Proof.hash(params)
      inner = sign_proof_digest!(digest, @access_private_key, access_address)
      signature = wrap_keychain_v1!(other_root, inner)

      assert {:error, "proof signature recovery failed"} =
               Proof.recover_authorized_proof_signer(params, signature, root_hex)
    end
  end

  describe "TIP-1165 pre-authorized proof credentials" do
    @reference_time 2_000_000_000
    @witness <<17::256>>
    @magic :binary.copy(<<0x11, 0x65>>, 16)

    setup do
      {:ok, root} = Secp256k1.get_address(@root_private_key)
      {:ok, access} = Secp256k1.get_address(@access_private_key)
      digest = Onchain.Hash.keccak(<<4, Proof.hash(vector_params())::binary, root::binary>>)
      inner = sign_proof_digest!(digest, @access_private_key, access)
      keychain = <<4, root::binary, Onchain.Hex.from_hex!(inner)::binary>>

      {:ok, charge} =
        MPP.Intents.Charge.new(
          amount: "0",
          currency: "0x20c0000000000000000000000000000000000000",
          recipient: @vector_account,
          method_details: %{
            "rpc_url" => "https://tempo.test",
            "req_options" => [plug: {Req.Test, __MODULE__}],
            "store" => false,
            "chain_id" => @vector_chain_id,
            "credential_source" => "did:pkh:eip155:#{@vector_chain_id}:#{@vector_account}",
            "challenge_id" => @vector_challenge_id,
            "realm" => @vector_realm
          }
        )

      %{root: root, access: access, grant: [@vector_chain_id, <<>>, access], keychain: keychain, charge: charge}
    end

    test "accepts an unregistered key with an open-ended or unexpired grant", ctx do
      stub_pre_authorization_state(ctx)

      for tail <- [[], [@reference_time + 1], [<<>>, <<>>, <<>>, @witness, <<>>, ctx.root]] do
        assert {:ok, %MPP.Receipt{reference: @vector_challenge_id}} = verify_bundle(ctx, ctx.grant ++ tail)
      end
    end

    test "accepts a registrable scoped grant larger than a configurable-account envelope", ctx do
      recipients = for i <- 1..64, do: <<i::160>>
      transfer = <<0xA9, 0x05, 0x9C, 0xBB>>
      scopes = for token_id <- 1..14, do: [<<0x20C0::16, 0::80, token_id::64>>, [[transfer, recipients]]]
      assert byte_size(ExRLP.encode(scopes)) > 18_000

      stub_pre_authorization_state(ctx)

      assert {:ok, %MPP.Receipt{reference: @vector_challenge_id}} =
               verify_bundle(ctx, ctx.grant ++ [<<>>, <<>>, scopes])
    end

    test "requires the root signature, the same chain, signer, key type and account binding", ctx do
      stub_pre_authorization_state(ctx)

      for {grant, signer} <- [
            {ctx.grant, @access_private_key},
            {List.replace_at(ctx.grant, 0, @vector_chain_id + 1), @root_private_key},
            {List.replace_at(ctx.grant, 2, ctx.root), @root_private_key},
            {List.replace_at(ctx.grant, 1, <<1>>), @root_private_key},
            {ctx.grant ++ [<<>>, <<>>, <<>>, <<>>, <<>>, ctx.access], @root_private_key},
            {ctx.grant ++ [@reference_time], @root_private_key}
          ] do
        assert {:error, %MPP.Errors{detail: "Proof signature does not match source"}} =
                 verify_bundle(ctx, grant, signer)
      end
    end

    test "a registered key keeps verifying with the on-chain key type", ctx do
      state = [registered_key: ctx.access, expiry: 0xFFFFFFFFFFFFFFFF]
      stub_pre_authorization_state(ctx, state)
      assert {:ok, %MPP.Receipt{reference: @vector_challenge_id}} = verify_bundle(ctx, ctx.grant)

      stub_pre_authorization_state(ctx, Keyword.put(state, :key_type, 1))
      assert {:error, %MPP.Errors{detail: "Proof signature does not match source"}} = verify_bundle(ctx, ctx.grant)
    end

    test "rejects a revoked or expired registered key, a retired root or key, and a burned witness", ctx do
      for {state, tail} <- [
            {[revoked: 1], []},
            {[registered_key: ctx.access], []},
            {[root_active: 0], []},
            {[key_active: 0], []},
            {[burned: 1], [<<>>, <<>>, <<>>, @witness]}
          ] do
        stub_pre_authorization_state(ctx, state)

        assert {:error, %MPP.Errors{detail: "Proof signature does not match source"}} =
                 verify_bundle(ctx, ctx.grant ++ tail)
      end
    end
  end

  defp verify_bundle(ctx, fields, signer \\ @root_private_key) do
    {:ok, address} = Secp256k1.get_address(signer)
    digest = Onchain.Hash.keccak(ExRLP.encode(fields))
    "0x" <> signature = sign_proof_digest!(digest, signer, address)
    signed = [fields, Base.decode16!(signature, case: :mixed)]
    wrapped = to_hex(ExRLP.encode([ctx.keychain, signed]) <> @magic)
    MPP.Test.TempoTestHelpers.verify_nonced(%{"type" => "proof", "signature" => wrapped}, ctx.charge)
  end

  defp stub_pre_authorization_state(%{root: root, access: access}, state \\ []) do
    key = Keyword.get(state, :registered_key, <<0::160>>)
    revoked = Keyword.get(state, :revoked, 0)
    expiry = Keyword.get(state, :expiry, 0)
    key_type = Keyword.get(state, :key_type, 0)

    responses = %{
      Onchain.ABI.encode_call("getKey(address,address)", [root, access]) =>
        <<key_type::256, 0::96, key::binary, expiry::256, 0::256, revoked::256>>,
      Onchain.ABI.encode_call("isAdminKey(address,address)", [root, root]) =>
        <<Keyword.get(state, :root_active, 1)::256>>,
      Onchain.ABI.encode_call("isAdminKey(address,address)", [access, access]) =>
        <<Keyword.get(state, :key_active, 1)::256>>,
      Onchain.ABI.encode_call("isKeyAuthorizationWitnessBurned(address,bytes32)", [root, @witness]) =>
        <<Keyword.get(state, :burned, 0)::256>>
    }

    Req.Test.stub(__MODULE__, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      request = Jason.decode!(body)

      result =
        case request do
          %{"method" => "eth_getBlockByNumber", "params" => ["latest", false]} ->
            %{"number" => "0x10", "timestamp" => "0x" <> Integer.to_string(@reference_time, 16)}

          %{"method" => "eth_call", "params" => [call, "0x10"]} ->
            assert String.downcase(call["to"]) == "0xaaaaaaaa00000000000000000000000000000000"
            "0x" <> data = call["data"] || call["input"]
            responses |> Map.fetch!(Base.decode16!(data, case: :mixed)) |> to_hex()
        end

      Req.Test.json(conn, %{"jsonrpc" => "2.0", "id" => request["id"], "result" => result})
    end)
  end

  defp wrap_keychain_v1!(user_address, inner_hex) do
    inner = Base.decode16!(String.replace_prefix(inner_hex, "0x", ""), case: :mixed)
    "0x" <> Base.encode16(<<0x03>> <> user_address <> inner, case: :lower)
  end

  defp wrap_keychain_v2!(user_address, inner_hex) do
    inner = Base.decode16!(String.replace_prefix(inner_hex, "0x", ""), case: :mixed)
    "0x" <> Base.encode16(<<0x04>> <> user_address <> inner, case: :lower)
  end

  defp sign_proof_digest!(digest, private_key, address) do
    {:ok, sig} = Secp256k1.sign_payload(digest, private_key)
    sig = Recover.normalize_low_s(sig)
    {:ok, recid} = Recover.find_recid_from_digest(digest, sig, address)

    r = sig.r |> Onchain.Hex.encode_bytes(32) |> Base.encode16(case: :lower)
    s = sig.s |> Onchain.Hex.encode_bytes(32) |> Base.encode16(case: :lower)
    "0x" <> r <> s <> Base.encode16(<<27 + recid>>, case: :lower)
  end
end
