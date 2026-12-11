defmodule MPP.Methods.Tempo.ProofSignature do
  @moduledoc false

  import Bitwise, only: [band: 2]

  alias MPP.Hex
  alias MPP.Methods.Tempo.AccountConfig
  alias MPP.Methods.Tempo.KeyAuthorization
  alias MPP.Methods.Tempo.SignatureEnvelope
  alias Onchain.Hash

  @p256_half_order 0x7FFFFFFF800000007FFFFFFFFFFFFFFFDE737D56D38BCF4279DCE5617E3192A8
  @magic_suffix :binary.copy(<<0x77>>, 32)
  # ox/tempo/SignaturePreAuthorized.ts:21 and :263 (TIP-1165).
  @pre_authorized_magic :binary.copy(<<0x11, 0x65>>, 16)
  @unsupported_web_authn "unsupported proof signature type: WebAuthn"

  @max_owner_signature_bytes 2049
  @max_signature_bytes 1 + 4 + 21 + 4 + 33 + 9 + 2 + 4 + 48 * 24 + 4 + 8 * (3 + @max_owner_signature_bytes)
  # At 30M gas a registrable grant has fewer than 6000 scope targets, rules and recipients
  # combined. 256 KiB covers their RLP, 256 token limits and both primitive signatures.
  @max_pre_authorized_bytes 256 * 1024
  @pre_authorized_hex Base.encode16(@pre_authorized_magic)

  @type primitive :: SignatureEnvelope.secp256k1() | {:p256, binary()} | {:web_authn, binary()}
  @type recoverable :: primitive() | {:keychain, String.t(), recoverable(), :v1 | :v2}
  @type t :: recoverable() | {:configurable, AccountConfig.t()} | {:pre_authorized, recoverable(), KeyAuthorization.t()}

  @doc "Decode proof signatures while retaining legacy secp256k1 envelope semantics."
  @spec deserialize(String.t()) :: {:ok, t()} | {:error, String.t()}
  def deserialize(hex) do
    stripped = Hex.strip_0x(hex)

    with true <- valid_size?(stripped),
         {:ok, bytes} <- Base.decode16(stripped, case: :mixed) do
      decode_outer(bytes)
    else
      _ -> {:error, "invalid proof signature"}
    end
  end

  defp valid_size?(hex) when byte_size(hex) <= @max_signature_bytes * 2, do: true

  defp valid_size?(<<first, _::binary>> = hex) when first in [?f, ?F] and byte_size(hex) <= @max_pre_authorized_bytes * 2,
    do: String.ends_with?(hex, @pre_authorized_hex)

  defp valid_size?(_hex), do: false

  defp decode_outer(<<legacy::binary-size(65), @magic_suffix>>), do: decode(legacy)

  defp decode_outer(<<0x05, rlp::binary>> = bytes) when byte_size(bytes) != 65 do
    with {:ok, config} <- AccountConfig.decode(rlp), do: {:ok, {:configurable, config}}
  end

  defp decode_outer(<<prefix, _::binary>> = bytes) when prefix >= 0xC0 and byte_size(bytes) > 65 do
    body_size = byte_size(bytes) - byte_size(@pre_authorized_magic)

    case bytes do
      <<body::binary-size(^body_size), @pre_authorized_magic>> -> decode_pre_authorized(body)
      _ -> decode(strip_magic(bytes))
    end
  end

  defp decode_outer(bytes), do: decode(strip_magic(bytes))

  defp decode_pre_authorized(rlp) do
    with [<<4, account::binary-size(20), inner::binary>>, signed] = fields <- ExRLP.decode(rlp),
         true <- ExRLP.encode(fields) == rlp,
         {:ok, primitive} <- decode_pre_authorized_primitive(inner),
         {:ok, authorization} <- KeyAuthorization.from_proof(signed) do
      {:ok, {:pre_authorized, {:keychain, hex(account), primitive, :v2}, authorization}}
    else
      _ -> {:error, "invalid proof signature"}
    end
  rescue
    _ in [ExRLP.DecodeError, MatchError, ArgumentError, FunctionClauseError] -> {:error, "invalid proof signature"}
  end

  @doc false
  @spec decode_pre_authorized_primitive(term()) :: {:ok, primitive()} | {:error, String.t()}
  def decode_pre_authorized_primitive(<<_::512, v>> = bytes) when v in [27, 28] do
    with {:ok, {:secp256k1, signature} = envelope} <- legacy_decode(bytes),
         ^signature <- Onchain.Recover.normalize_low_s(signature) do
      {:ok, envelope}
    else
      _ -> {:error, "invalid proof signature"}
    end
  end

  def decode_pre_authorized_primitive(<<1, _::1024, prehash>> = bytes) when prehash in [0, 1], do: {:ok, {:p256, bytes}}

  # With no attestation or extensions the signed authenticator data is 37 bytes.
  # ox/tempo/internal/webauthnData.ts splits the JSON object at its opening/closing braces.
  def decode_pre_authorized_primitive(<<2, _auth::binary-size(37), ?{, _::binary>> = bytes)
      when byte_size(bytes) in 168..@max_owner_signature_bytes and binary_part(bytes, byte_size(bytes) - 129, 1) == "}",
      do: {:ok, {:web_authn, bytes}}

  def decode_pre_authorized_primitive(_bytes), do: {:error, "invalid proof signature"}

  @doc "Return the primitive key type, including through a keychain wrapper."
  @spec key_type(recoverable()) :: KeyAuthorization.key_type()
  def key_type({:keychain, _user, inner, _version}), do: key_type(inner)
  def key_type({:p256, _signature}), do: :p256
  def key_type({:web_authn, _signature}), do: :web_authn
  def key_type({:secp256k1, _signature}), do: :secp256k1

  @doc "Verify a primitive proof signature and return its signer address."
  @spec extract_address(primitive(), <<_::256>>) :: {:ok, String.t()} | {:error, String.t()}
  def extract_address({:p256, signature}, digest), do: verify_p256(signature, digest)
  def extract_address({:web_authn, signature}, digest), do: recover_owner_approval(signature, digest)
  def extract_address(envelope, digest), do: SignatureEnvelope.extract_address(envelope, digest)

  defp decode(<<rs::binary-size(64), parity>>) when parity in [0, 1], do: legacy_decode(<<rs::binary, parity + 27>>)
  defp decode(bytes) when byte_size(bytes) == 65, do: legacy_decode(bytes)
  defp decode(<<1, _::binary-size(129)>> = signature), do: {:ok, {:p256, signature}}
  defp decode(<<2, _::binary>>), do: {:error, @unsupported_web_authn}

  defp decode(<<prefix, user::binary-size(20), inner::binary>>) when prefix in [3, 4] do
    with {:ok, envelope} <- decode(inner) do
      {:ok, {:keychain, hex(user), envelope, if(prefix == 3, do: :v1, else: :v2)}}
    end
  end

  defp decode(_bytes), do: {:error, "invalid proof signature"}
  defp legacy_decode(bytes), do: SignatureEnvelope.deserialize(hex(bytes))

  defp strip_magic(bytes) when byte_size(bytes) > 32 do
    size = byte_size(bytes) - 32

    case bytes do
      <<signature::binary-size(^size), @magic_suffix>> -> signature
      _ -> bytes
    end
  end

  defp strip_magic(bytes), do: bytes

  @doc false
  @spec owner_approval?(term()) :: boolean()
  def owner_approval?(<<_::512, v>>), do: v in [27, 28]
  def owner_approval?(<<1, _::1024, prehash>>), do: prehash in [0, 1]
  def owner_approval?(<<2, bytes::binary>>), do: byte_size(bytes) in 128..(@max_owner_signature_bytes - 1)
  def owner_approval?(_other), do: false

  @doc false
  @spec recover_owner_approval(binary(), <<_::256>>) :: {:ok, String.t()} | {:error, String.t()}
  def recover_owner_approval(<<_::512, _v>> = bytes, digest) do
    with {:ok, {:secp256k1, signature} = envelope} <- legacy_decode(bytes),
         ^signature <- Onchain.Recover.normalize_low_s(signature) do
      SignatureEnvelope.extract_address(envelope, digest)
    else
      _ -> {:error, "invalid owner approval"}
    end
  end

  def recover_owner_approval(<<1, _::binary>> = bytes, digest), do: verify_p256(bytes, digest)

  def recover_owner_approval(<<2, data::binary>>, digest) when byte_size(data) > 37 + 128 do
    json_size = byte_size(data) - 37 - 128
    <<auth::binary-size(37), json::binary-size(^json_size), r::256, s::256, key::binary-size(64)>> = data
    flags = :binary.at(auth, 32)
    challenge = Base.url_encode64(digest, padding: false)

    with true <- band(flags, 0x01) != 0 and band(flags, 0xC0) == 0,
         true <- band(flags, 0x10) == 0 or band(flags, 0x08) != 0,
         {:ok, %Jason.OrderedObject{values: fields}} <- Jason.decode(json, objects: :ordered_objects),
         ["webauthn.get"] <- for({"type", value} <- fields, do: value),
         [^challenge] <- for({"challenge", value} <- fields, do: value) do
      message = :crypto.hash(:sha256, auth <> :crypto.hash(:sha256, json))
      verify_p256_digest(r, s, key, message)
    else
      _ -> {:error, "invalid owner approval"}
    end
  end

  def recover_owner_approval(_bytes, _digest), do: {:error, "invalid owner approval"}

  defp verify_p256(<<1, r::256, s::256, public_key::binary-size(64), prehash>>, digest) do
    digest = if prehash == 0, do: digest, else: :crypto.hash(:sha256, digest)
    verify_p256_digest(r, s, public_key, digest)
  end

  defp verify_p256_digest(r, s, public_key, digest) when r > 0 and s > 0 and s <= @p256_half_order do
    signature = :public_key.der_encode(:"ECDSA-Sig-Value", {:"ECDSA-Sig-Value", r, s})

    if :crypto.verify(:ecdsa, :sha256, {:digest, digest}, signature, [<<4, public_key::binary>>, :secp256r1]) do
      {:ok, public_key |> Hash.keccak() |> binary_part(12, 20) |> hex()}
    else
      {:error, "invalid P-256 proof signature"}
    end
  rescue
    _error in [ArgumentError, ErlangError] -> {:error, "invalid P-256 proof signature"}
  end

  defp verify_p256_digest(_r, _s, _public_key, _digest), do: {:error, "invalid P-256 proof signature"}
  defp hex(bytes), do: "0x" <> Base.encode16(bytes, case: :lower)
end
