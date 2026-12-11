defmodule MPP.Methods.Tempo.ProofSignatureTest do
  use ExUnit.Case, async: true

  alias MPP.Methods.Tempo.AccountConfig
  alias MPP.Methods.Tempo.Proof
  alias MPP.Methods.Tempo.ProofSignature
  alias MPP.Test.SubscriptionHelpers
  alias MPP.Test.TempoAccessKey
  alias Onchain.Hash
  alias Onchain.Signer.Secp256k1

  @order 0xFFFFFFFF00000000FFFFFFFFFFFFFFFFBCE6FAADA7179E84F3B9CAC2FC632551
  @account "0x" <> String.duplicate("12", 20)
  @params %{account: @account, chain_id: 42_431, challenge_id: "p256-proof", realm: "example.test"}

  test "P-256 digest and SHA256 prehash signatures verify and bind to the challenge" do
    digest = Proof.hash(@params)

    for prehash <- [0, 1, 255] do
      {signature, address} = sign(digest, prehash)
      assert {:ok, envelope} = ProofSignature.deserialize(hex(signature))
      assert ProofSignature.key_type(envelope) == :p256
      assert {:ok, ^address} = ProofSignature.extract_address(envelope, digest)

      assert {:ok, %{address: ^address, key_type: :p256}} =
               Proof.recover_authorized_proof_key(@params, hex(signature), @account)

      assert {:error, _} =
               Proof.recover_authorized_proof_signer(%{@params | realm: "other.test"}, hex(signature), @account)
    end
  end

  test "P-256 keychain versions bind the root and v2 payload" do
    {:ok, account} = Onchain.Address.validate(@account)
    digest = Proof.hash(@params)

    for version <- [3, 4] do
      payload = if version == 3, do: digest, else: Hash.keccak(<<4, digest::binary, account::binary>>)
      {signature, address} = sign(payload, 0)
      wrapped = hex(<<version, account::binary, signature::binary>>)
      assert {:ok, ^address} = Proof.recover_authorized_proof_signer(@params, wrapped, @account)
      assert {:error, _} = Proof.recover_authorized_proof_signer(@params, wrapped, "0x" <> String.duplicate("34", 20))
      assert {:ok, envelope} = ProofSignature.deserialize(wrapped)
      assert ProofSignature.key_type(envelope) == :p256
      nested = hex(<<version, account::binary, version, account::binary, signature::binary>>)
      assert {:error, _} = Proof.recover_authorized_proof_signer(@params, nested, @account)
    end
  end

  test "rejects invalid lengths, scalars, public keys and high-s signatures" do
    digest = Proof.hash(@params)
    {<<1, r::256, s::256, key::binary-size(64), flag>>, _address} = sign(digest, 0)

    for invalid <- [<<1, 0>>, <<1>>, <<1, 0::1040>>, <<>>, <<9>>] do
      assert {:error, _} = ProofSignature.deserialize(hex(invalid))
    end

    assert {:error, _} = ProofSignature.deserialize("0xzz")
    assert {:error, _} = ProofSignature.deserialize("0x" <> String.duplicate("aa", 16_385))

    # 65-byte secp256k1 with parity 0/1 and wallet magic suffix
    private = :binary.copy(<<1>>, 32)
    {:ok, secp_addr} = Secp256k1.get_address(private)
    "0x" <> raw_hex = TempoAccessKey.sign_proof!(digest, private, secp_addr)
    <<rs::binary-size(64), v>> = raw_sig = Base.decode16!(raw_hex, case: :mixed)
    parity_sig = <<rs::binary, v - 27>>
    assert {:ok, {:secp256k1, _}} = ProofSignature.deserialize(hex(parity_sig <> :binary.copy(<<0x77>>, 32)))

    # >= 0xC0 prefix > 65 bytes without pre-authorized magic, and malformed RLP with magic
    assert {:error, _} = ProofSignature.deserialize(hex(<<0xC5, 0::520>>))
    pre_auth_magic = :binary.copy(<<0x11, 0x65>>, 16)

    assert {:error, "invalid proof signature"} =
             ProofSignature.deserialize(hex(<<0xF8, 0xFF, 0::512>> <> pre_auth_magic))

    refute ProofSignature.owner_approval?(<<9, 0::64>>)
    assert {:error, "invalid owner approval"} = ProofSignature.recover_owner_approval(<<9, 0::64>>, digest)

    # AccountConfig malformed RLP, non-canonical version, and RPC commitment decoding
    assert {:error, "invalid configurable account signature"} = AccountConfig.decode(<<0xF8, 0xFF>>)
    {:ok, account_bin} = Onchain.Address.validate(@account)
    bad_ver = ExRLP.encode([account_bin, [<<0::256>>, <<0, 1>>, <<1>>, [[account_bin, <<1>>]]], [raw_sig]])
    assert {:error, "invalid configurable account signature"} = AccountConfig.decode(bad_ver)

    for {rpc_result, expected} <- [
          {"0x", {:ok, <<0::256>>}},
          {"0x" <> String.duplicate("z", 64), {:error, :invalid_config_commitment}}
        ] do
      Req.Test.stub(__MODULE__, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        %{"id" => id} = Jason.decode!(body)
        Req.Test.json(conn, %{"jsonrpc" => "2.0", "id" => id, "result" => rpc_result})
      end)

      assert AccountConfig.get_config_commitment(@account,
               rpc_url: "https://tempo.test",
               req_options: [plug: {Req.Test, __MODULE__}]
             ) == expected
    end

    for signature <- [
          <<1, 0::256, s::256, key::binary, flag>>,
          <<1, r::256, 0::256, key::binary, flag>>,
          <<1, r::256, @order - s::256, key::binary, flag>>,
          <<1, @order::256, s::256, key::binary, flag>>,
          <<1, r::256, s::256, 0::512, flag>>
        ] do
      assert {:ok, envelope} = ProofSignature.deserialize(hex(signature))
      assert {:error, "invalid P-256 proof signature"} = ProofSignature.extract_address(envelope, digest)
    end
  end

  test "WebAuthn fails explicitly, including malformed and wrapped envelopes" do
    {:ok, account} = Onchain.Address.validate(@account)

    for bytes <- [<<2>>, <<2, 0::1024>>, <<3, account::binary, 2>>, <<4, account::binary, 2, 0::1024>>] do
      assert {:error, "unsupported proof signature type: WebAuthn"} = ProofSignature.deserialize(hex(bytes))

      assert {:error, "unsupported proof signature type: WebAuthn"} =
               Proof.recover_authorized_proof_signer(@params, hex(bytes), @account)
    end
  end

  test "weighted owner approvals must be necessary to reach the threshold" do
    {:ok, account} = Onchain.Address.validate(@account)
    digest = Proof.hash(@params)
    owner_digest = Hash.keccak(<<"tempo:configurable-account:signature", digest::binary, account::binary, 1::64>>)

    [{first, light}, {second, heavy}] =
      Enum.sort(
        for _ <- 1..2 do
          {approval, address} = sign(owner_digest, 0)
          {:ok, owner} = Onchain.Address.validate(address)
          {owner, approval}
        end
      )

    owners = [[first, 1], [second, 2]]

    for {threshold, approvals, expected} <- [
          {3, [light, heavy], true},
          {3, [heavy], false},
          {2, [heavy], true},
          {2, [light, heavy], false}
        ] do
      fields = [account, [<<0::256>>, 1, threshold, owners], approvals]
      assert {:ok, config} = AccountConfig.decode(ExRLP.encode(fields))
      assert AccountConfig.verify_approvals(config, digest, account) == expected
    end
  end

  test "WebAuthn owner approvals bind the assertion type, challenge, and authenticator flags" do
    digest = Proof.hash(@params)
    challenge = Base.url_encode64(digest, padding: false)
    fields = %{"challenge" => challenge, "type" => "webauthn.get"}
    json = Jason.encode!(fields)

    {valid, address} = webauthn_approval(0x05, json)
    assert {:ok, ^address} = ProofSignature.recover_owner_approval(valid, digest)

    for {flags, client_data} <- [
          {0, json},
          {0x41, json},
          {0x81, json},
          {0x11, json},
          {0x05, Jason.encode!(%{fields | "type" => "webauthn.create"})},
          {0x05, Jason.encode!(%{fields | "challenge" => Base.url_encode64(<<0::256>>, padding: false)})}
        ] do
      {approval, _address} = webauthn_approval(flags, client_data)
      assert {:error, "invalid owner approval"} = ProofSignature.recover_owner_approval(approval, digest)
    end
  end

  test "wallet magic suffix and secp256k1 length precedence are preserved" do
    digest = Proof.hash(@params)
    {signature, address} = sign(digest, 0)
    assert {:ok, envelope} = ProofSignature.deserialize(hex(signature <> :binary.copy(<<0x77>>, 32)))
    assert {:ok, ^address} = ProofSignature.extract_address(envelope, digest)

    for prefix <- [2, 5] do
      assert {:ok, secp} = ProofSignature.deserialize(hex(<<prefix, 1::504, 27>>))
      assert ProofSignature.key_type(secp) == :secp256k1
    end
  end

  test "legacy signer extraction delegates without changing secp256k1 signatures" do
    private = :binary.copy(<<1>>, 32)
    {:ok, address} = Secp256k1.get_address(private)
    digest = Proof.hash(@params)
    signature = TempoAccessKey.sign_proof!(digest, private, address)
    assert {:ok, envelope} = ProofSignature.deserialize(signature)
    assert ProofSignature.extract_address(envelope, digest) == {:ok, hex(address)}
  end

  test "TIP-1165 accepts only a canonical two-item wrapper containing a V2 primitive proof" do
    {_, authorization, _} = SubscriptionHelpers.signed_authorization(SubscriptionHelpers.subscription())
    {:ok, account} = Onchain.Address.validate(authorization.source)
    {:ok, access} = Onchain.Address.validate(authorization.key_id)
    private = Base.decode16!(SubscriptionHelpers.access_private_key(), case: :mixed)
    digest = Proof.hash(%{@params | account: authorization.source})
    payload = Hash.keccak(<<4, digest::binary, account::binary>>)
    "0x" <> encoded = TempoAccessKey.sign_proof!(payload, private, access)
    <<rs::binary-size(64), v>> = inner = Base.decode16!(encoded, case: :mixed)
    keychain = <<4, account::binary, inner::binary>>
    signed = authorization.field
    body = ExRLP.encode([keychain, signed])
    magic = :binary.copy(<<0x11, 0x65>>, 16)
    assert {:ok, {:pre_authorized, _, _}} = ProofSignature.deserialize(hex(body <> magic))

    invalid_bodies = [
      body <> <<0>>,
      ExRLP.encode([keychain, ExRLP.encode(signed)]),
      ExRLP.encode([keychain, signed, <<>>]),
      ExRLP.encode([inner, signed]),
      ExRLP.encode([<<3, account::binary, inner::binary>>, signed]),
      ExRLP.encode([<<4, account::binary, keychain::binary>>, signed]),
      ExRLP.encode([keychain <> :binary.copy(<<0x77>>, 32), signed]),
      ExRLP.encode([<<4, account::binary, rs::binary, v - 27>>, signed]),
      ExRLP.encode([<<4, account::binary, 1, 0::1024, 2>>, signed])
    ]

    for invalid <- invalid_bodies do
      assert {:error, "invalid proof signature"} = ProofSignature.deserialize(hex(invalid <> magic))
    end
  end

  describe "pre-authorized P-256 and WebAuthn proof signatures" do
    test "verifies each primitive for its signed challenge" do
      root_key = MPP.Test.TempoTestHelpers.test_sender_key()
      {:ok, root} = Secp256k1.get_address(root_key)
      params = %{@params | account: hex(root)}
      keychain_digest = Hash.keccak(<<4, Proof.hash(params)::binary, root::binary>>)
      json = Jason.encode!(%{type: "webauthn.get", challenge: Base.url_encode64(keychain_digest, padding: false)})
      opts = [rpc_url: "http://tempo.test", req_options: [plug: {Req.Test, __MODULE__}]]

      for {inner, address} <- [sign(keychain_digest, 0), sign(keychain_digest, 1), webauthn_approval(0x05, json)] do
        {:ok, key} = Onchain.Address.validate(address)
        <<key_type, _::binary>> = inner
        authorization = [params.chain_id, key_type, key]
        digest = authorization |> ExRLP.encode() |> Hash.keccak()
        signature = TempoAccessKey.sign_proof!(digest, root_key, root)
        signed = [authorization, Onchain.Hex.from_hex!(signature)]
        wrapper = ExRLP.encode([<<4, root::binary, inner::binary>>, signed]) <> :binary.copy(<<0x11, 0x65>>, 16)

        stub_pending_key(root, key)
        assert :ok = Proof.verify_credential(params, hex(wrapper), opts)

        assert {:error, "Proof signature does not match source"} =
                 Proof.verify_credential(%{params | challenge_id: "different"}, hex(wrapper), opts)
      end
    end
  end

  defp stub_pending_key(root, key) do
    responses = %{
      Onchain.ABI.encode_call("getKey(address,address)", [root, key]) => <<0::1280>>,
      Onchain.ABI.encode_call("isAdminKey(address,address)", [root, root]) => <<1::256>>,
      Onchain.ABI.encode_call("isAdminKey(address,address)", [key, key]) => <<1::256>>
    }

    Req.Test.stub(__MODULE__, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      request = Jason.decode!(body)

      result =
        case request do
          %{"method" => "eth_getBlockByNumber", "params" => ["latest", false]} ->
            %{"number" => "0x1", "timestamp" => "0x1"}

          %{"method" => "eth_call", "params" => [call, "0x1"]} ->
            data = Onchain.Hex.from_hex!(call["data"] || call["input"])
            responses |> Map.fetch!(data) |> hex()
        end

      Req.Test.json(conn, %{"jsonrpc" => "2.0", "id" => request["id"], "result" => result})
    end)
  end

  defp webauthn_approval(flags, json) do
    auth = <<:crypto.hash(:sha256, "example.com")::binary, flags, 0::32>>
    digest = :crypto.hash(:sha256, auth <> :crypto.hash(:sha256, json))
    {<<1, signature_and_key::binary-size(128), 0>>, address} = sign(digest, 0)
    {<<2, auth::binary, json::binary, signature_and_key::binary>>, address}
  end

  defp sign(digest, prehash) do
    {<<4, key::binary>>, private} = :crypto.generate_key(:ecdh, :secp256r1)
    payload = if prehash == 0, do: digest, else: :crypto.hash(:sha256, digest)
    der = :crypto.sign(:ecdsa, :sha256, {:digest, payload}, [private, :secp256r1])
    {:"ECDSA-Sig-Value", r, s} = :public_key.der_decode(:"ECDSA-Sig-Value", der)
    s = min(s, @order - s)
    address = key |> Hash.keccak() |> binary_part(12, 20) |> hex()
    {<<1, r::256, s::256, key::binary, prehash>>, address}
  end

  defp hex(bytes), do: "0x" <> Base.encode16(bytes, case: :lower)
end
