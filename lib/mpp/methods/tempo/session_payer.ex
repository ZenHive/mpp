defmodule MPP.Methods.Tempo.SessionPayer do
  @moduledoc false

  alias MPP.Errors
  alias MPP.Methods.Tempo.AccessKey
  alias MPP.Methods.Tempo.EnvelopeFields
  alias MPP.Methods.Tempo.KeyAuthorization
  alias MPP.Methods.Tempo.SponsoredSimulation
  alias Onchain.Address
  alias Onchain.Hex
  alias Onchain.Tempo.Transaction

  # Both legacy escrow and TIP-1034 opens authenticate the funding account.
  # The funding verifier separately confirms the calldata and escrow state.
  @spec recover(String.t(), keyword()) :: {:ok, String.t() | nil} | {:error, Errors.t()}
  def recover(raw, opts) do
    chain_id = opts[:chain_id]

    with {:ok, %Transaction{chain_id: ^chain_id} = tx} <- Transaction.deserialize(raw),
         {:ok, sender} <- Transaction.sender(tx) do
      authenticate(tx, Hex.encode_hex(sender), opts)
    else
      _ -> {:ok, nil}
    end
  end

  # Transaction.sender verifies the inner signature but the wrapper's root
  # account is only a claim until the signing key's authorization is checked.
  defp authenticate(%Transaction{signature: {:keychain, _, _, {type, _}}} = tx, payer, opts) do
    key_type = if type == :webauthn, do: :web_authn, else: type

    case SponsoredSimulation.keychain_key_id(tx) do
      {:ok, key} ->
        if authorized_inline?(tx, payer, key, key_type),
          do: {:ok, payer},
          else: lookup_key(payer, Hex.encode_hex(key), key_type, opts)

      {:error, _} ->
        {:ok, nil}
    end
  end

  defp authenticate(_tx, payer, _opts), do: {:ok, payer}

  defp authorized_inline?(%Transaction{key_authorization: nil}, _, _, _), do: false

  defp authorized_inline?(tx, payer, key, type) do
    with {:ok, field} <- EnvelopeFields.key_authorization_field(tx),
         {:ok, auth} <- KeyAuthorization.from_proof(field) do
      auth.chain_id in [0, tx.chain_id] and auth.key_type == type and
        Address.equal?(auth.source, payer) and Address.equal?(auth.key_id, key) and
        (is_nil(auth.account) or Address.equal?(auth.account, payer)) and
        (is_nil(auth.expiry) or auth.expiry > System.system_time(:second))
    else
      _ -> false
    end
  end

  defp lookup_key(payer, key, type, opts) do
    with url when is_binary(url) and url != "" <- opts[:rpc_url],
         {:ok, ^type} <- AccessKey.fetch_active(payer, key, Keyword.take(opts, [:rpc_url, :req_options])) do
      {:ok, payer}
    else
      {:ok, _other_type} ->
        {:ok, nil}

      {:error, :inactive_access_key} ->
        {:ok, nil}

      {:error, "unsupported access key type"} ->
        {:ok, nil}

      _ ->
        if is_nil(opts[:credential_source]),
          do: {:ok, nil},
          else: {:error, Errors.new(:settlement_unavailable, "could not look up payer access key")}
    end
  end
end
