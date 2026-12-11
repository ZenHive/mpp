defmodule MPP.Methods.Tempo.Proof do
  @moduledoc """
  EIP-712 proof credentials for zero-amount Tempo charge flows.

  Wallet-bound MPP domain version `3`: the signed `account` field binds the
  proof to a specific payer so it cannot be replayed against another wallet for
  the same challenge. Matches `refs/mppx/src/tempo/internal/proof.ts`.
  """

  use Onchain.Hex

  alias MPP.Hex
  alias MPP.Methods.Tempo.AccessKey
  alias MPP.Methods.Tempo.AccountConfig
  alias MPP.Methods.Tempo.ProofSignature
  alias MPP.Methods.Tempo.SignatureEnvelope
  alias Onchain.Hash
  alias Onchain.Recover
  alias Onchain.Signature
  alias Onchain.Typed
  alias Onchain.Typed.Domain
  alias Onchain.Typed.Type

  @domain_name "MPP"
  @domain_version "3"
  @primary_type "Proof"

  @type params :: %{
          account: String.t(),
          chain_id: non_neg_integer(),
          challenge_id: String.t(),
          realm: String.t()
        }

  @doc """
  Build the EIP-712 typed-data map for a Tempo proof credential.
  """
  @spec typed_data(params()) :: Typed.t()
  def typed_data(%{account: account, chain_id: chain_id, challenge_id: challenge_id, realm: realm}) do
    %Typed{
      domain: %Domain{name: @domain_name, version: @domain_version, chain_id: chain_id},
      types: proof_types(),
      value: %{
        "account" => decode_address!(account),
        "challengeId" => challenge_id,
        "realm" => realm
      }
    }
  end

  @doc """
  Compute the EIP-712 signing digest (32-byte binary) for a proof credential.
  """
  @spec hash(params()) :: <<_::256>>
  def hash(params) do
    params
    |> typed_data()
    |> Typed.encode()
    |> Hash.keccak()
  end

  @doc """
  Verify a proof signature recovers to `expected_account`.

  Returns `:ok` or `{:error, reason}`.
  """
  @spec verify_signature(params(), String.t(), String.t()) :: :ok | {:error, String.t()}
  def verify_signature(params, signature_hex, expected_account) do
    digest = hash(params)

    with {:ok, signature} <- decode_signature(signature_hex),
         {:ok, recovered} <- recover_address(digest, signature, expected_account) do
      if Onchain.Address.equal?(recovered, expected_account),
        do: :ok,
        else: {:error, "Proof signature does not match source"}
    end
  end

  @doc false
  @spec verify_credential(params(), String.t(), keyword()) :: :ok | {:error, term()}
  def verify_credential(%{account: account} = params, signature_hex, rpc_opts) do
    with {:ok, envelope} <- ProofSignature.deserialize(signature_hex) do
      verify_authority(envelope, hash(params), account, rpc_opts)
    end
  end

  defp verify_authority({:configurable, config}, digest, account, rpc_opts) do
    with true <- AccountConfig.verify_approvals(config, digest, account),
         {:ok, stored} <- AccountConfig.get_config_commitment(account, rpc_opts),
         true <- AccountConfig.matches_commitment?(config, stored) do
      :ok
    else
      false -> {:error, "Proof signature does not match source"}
      error -> error
    end
  end

  defp verify_authority(envelope, digest, account, rpc_opts) do
    with {:ok, signer} <- recover_authorized_signer(envelope, digest, account) do
      if Onchain.Address.equal?(signer, account) do
        verify_root(envelope, account, rpc_opts)
      else
        key_type = ProofSignature.key_type(envelope)

        case AccessKey.fetch_active(account, signer, rpc_opts) do
          {:ok, ^key_type} -> :ok
          _ -> {:error, "Proof signature does not match source"}
        end
      end
    end
  end

  defp verify_root({:keychain, _, _, _}, _account, _opts), do: {:error, "Proof signature does not match source"}

  defp verify_root(_primitive, account, opts) do
    case AccountConfig.get_config_commitment(account, opts) do
      {:ok, <<0::256>>} -> :ok
      {:ok, _} -> {:error, "Proof signature does not match source"}
      error -> error
    end
  end

  @doc """
  Recover the authorized access-key signer when direct wallet verification fails.

  Matches `recoverAuthorizedProofSigner` in `refs/mppx/src/tempo/server/Charge.ts`.
  Returns `{:ok, access_key_address}` or `{:error, reason}`.
  """
  @spec recover_authorized_proof_signer(params(), String.t(), String.t()) ::
          {:ok, String.t()} | {:error, String.t()}
  def recover_authorized_proof_signer(params, signature_hex, source_address) do
    with {:ok, key} <- recover_authorized_proof_key(params, signature_hex, source_address) do
      {:ok, key.address}
    end
  end

  @doc "Recover a verified proof signer together with its primitive key type."
  @spec recover_authorized_proof_key(params(), String.t(), String.t()) ::
          {:ok, %{address: String.t(), key_type: MPP.Methods.Tempo.KeyAuthorization.key_type()}} | {:error, String.t()}
  def recover_authorized_proof_key(params, signature_hex, source_address) do
    digest = hash(params)

    with {:ok, envelope} <- ProofSignature.deserialize(signature_hex),
         {:ok, signer} <- recover_authorized_signer(envelope, digest, source_address) do
      {:ok, %{address: signer, key_type: ProofSignature.key_type(envelope)}}
    else
      {:error, "unsupported proof signature type: WebAuthn"} = error -> error
      _ -> {:error, "proof signature recovery failed"}
    end
  end

  defp recover_authorized_signer({:keychain, _user, {:keychain, _, _, _}, _version}, _digest, _source) do
    {:error, "proof signature recovery failed"}
  end

  defp recover_authorized_signer({:keychain, user_address, inner, version}, digest, source_address) do
    if Onchain.Address.equal?(user_address, source_address) do
      keychain_payload = keychain_payload(digest, source_address, version)

      recover_authorized_signer(inner, keychain_payload, source_address)
    else
      {:error, "proof signature recovery failed"}
    end
  end

  defp recover_authorized_signer({:secp256k1, _} = envelope, digest, _source_address) do
    with {:ok, signer} <- SignatureEnvelope.extract_address(envelope, digest),
         true <- SignatureEnvelope.verify_secp256k1(envelope, digest, signer) do
      {:ok, signer}
    else
      _ -> {:error, "proof signature recovery failed"}
    end
  end

  defp recover_authorized_signer({:p256, _} = envelope, digest, _source_address) do
    ProofSignature.extract_address(envelope, digest)
  end

  defp recover_authorized_signer({:configurable, _}, _digest, _account), do: {:error, "proof signature recovery failed"}

  defp keychain_payload(digest, source_address, :v2) do
    addr = decode_address!(source_address)
    Hash.keccak(<<0x04>> <> digest <> addr)
  end

  defp keychain_payload(digest, _source_address, :v1), do: digest

  @spec proof_types() :: %{String.t() => Type.t()}
  defp proof_types do
    %{
      @primary_type => %Type{
        fields: [
          {"account", :address},
          {"challengeId", :string},
          {"realm", :string}
        ]
      }
    }
  end

  @spec decode_address!(String.t()) :: <<_::160>>
  defp decode_address!(address) do
    hex = Hex.strip_0x(address)

    case Base.decode16(hex, case: :mixed) do
      {:ok, <<addr::binary-size(20)>>} -> addr
      _ -> raise ArgumentError, "invalid proof account address"
    end
  end

  @spec decode_signature(String.t()) :: {:ok, Signature.t()} | {:error, String.t()}
  defp decode_signature(signature_hex) when is_binary(signature_hex) do
    hex = Hex.strip_0x(signature_hex)

    with {:ok, <<r::binary-size(32), s::binary-size(32), _v>> = bytes} <- Base.decode16(hex, case: :mixed),
         true <- byte_size(bytes) == 65 do
      {:ok,
       %Signature{
         r: :binary.decode_unsigned(r),
         s: :binary.decode_unsigned(s),
         recid: nil
       }}
    else
      _ -> {:error, "invalid proof signature"}
    end
  end

  @spec recover_address(<<_::256>>, Signature.t(), String.t()) :: {:ok, String.t()} | {:error, String.t()}
  defp recover_address(digest, signature, expected_account) do
    expected = decode_address!(expected_account)

    case Recover.find_recid_from_digest(digest, signature, expected) do
      {:ok, recid} ->
        recovered = Recover.recover_eth_from_digest(digest, %{signature | recid: recid})
        {:ok, to_hex(recovered)}

      {:error, _} ->
        {:error, "proof signature recovery failed"}
    end
  rescue
    ArgumentError -> {:error, "invalid proof account address"}
  end
end
