defmodule MPP.Methods.Tempo.AccountConfig do
  @moduledoc false

  alias MPP.Methods.Tempo.ProofSignature
  alias Onchain.ABI
  alias Onchain.Address
  alias Onchain.Hash
  alias Onchain.RPC

  @precompile "0xAACC000000000000000000000000000000000000"
  @max_owners 48
  @max_approvals 8
  @zero <<0::256>>
  @invalid {:error, "invalid configurable account signature"}

  @enforce_keys [:account, :salt, :version, :threshold, :owners, :approvals]
  defstruct @enforce_keys

  @type t :: %__MODULE__{
          account: <<_::160>>,
          salt: <<_::256>>,
          version: non_neg_integer(),
          threshold: pos_integer(),
          owners: [{<<_::160>>, pos_integer()}],
          approvals: [binary()]
        }

  @doc false
  @spec get_config_commitment(binary(), keyword()) :: {:ok, <<_::256>>} | {:error, term()}
  def get_config_commitment(address, opts) do
    with url when is_binary(url) and url != "" <- opts[:rpc_url],
         {:ok, address} <- Address.validate(address),
         {:ok, data} <- ABI.encode_hex_call("getConfigCommitment(address)", [address]),
         {:ok, result} <- RPC.eth_call(@precompile, data, Keyword.put_new(opts, :block, "pending")) do
      decode_commitment(result)
    else
      {:error, _} = error -> error
      _ -> {:error, :missing_rpc_url}
    end
  end

  defp decode_commitment("0x"), do: {:ok, @zero}

  defp decode_commitment("0x" <> hex) when byte_size(hex) == 64 do
    case Base.decode16(hex, case: :mixed) do
      {:ok, commitment} -> {:ok, commitment}
      :error -> {:error, :invalid_config_commitment}
    end
  end

  defp decode_commitment(_result), do: {:error, :invalid_config_commitment}

  @doc false
  @spec decode(binary()) :: {:ok, t()} | {:error, String.t()}
  def decode(rlp) do
    with [<<account::binary-size(20)>>, [<<salt::binary-size(32)>>, version, <<threshold>>, entries], approvals] =
           fields
         when account != <<0::160>> and threshold > 0 and length(entries) in 1..@max_owners and
                length(approvals) in 1..@max_approvals <- ExRLP.decode(rlp),
         true <- ExRLP.encode(fields) == rlp,
         {:ok, version} <- decode_version(version),
         true <- Enum.all?(approvals, &ProofSignature.owner_approval?/1),
         {:ok, owners} <- decode_owners(entries, account, version, threshold) do
      {:ok,
       %__MODULE__{
         account: account,
         salt: salt,
         version: version,
         threshold: threshold,
         owners: owners,
         approvals: approvals
       }}
    else
      _ -> @invalid
    end
  rescue
    _ in [ExRLP.DecodeError, MatchError, ArgumentError, FunctionClauseError] -> @invalid
  end

  defp decode_version(""), do: {:ok, 0}

  defp decode_version(<<first, _::binary>> = bytes) when first > 0 and byte_size(bytes) <= 8,
    do: {:ok, :binary.decode_unsigned(bytes)}

  defp decode_version(_version), do: @invalid

  defp decode_owners(entries, account, version, threshold) do
    owners =
      for [<<owner::binary-size(20)>>, <<weight>>] <- entries,
          owner != <<0::160>> and weight > 0 and (version > 0 or owner != account),
          do: {owner, weight}

    addresses = Enum.map(owners, &elem(&1, 0))
    weights = Enum.map(owners, &elem(&1, 1))
    reachable = weights |> Enum.sort(:desc) |> Enum.take(@max_approvals) |> Enum.sum()

    if length(owners) == length(entries) and addresses == Enum.sort(Enum.uniq(addresses)) and
         Enum.sum(weights) <= 255 and reachable >= threshold,
       do: {:ok, owners},
       else: @invalid
  end

  @doc false
  @spec verify_approvals(t(), <<_::256>>, binary()) :: boolean()
  def verify_approvals(config, digest, expected_account) do
    signed =
      Hash.keccak(<<"tempo:configurable-account:signature", digest::binary, config.account::binary, config.version::64>>)

    owners = Map.new(config.owners)

    with true <- Address.equal?(config.account, expected_account),
         {:ok, [first | rest]} <- approval_weights(config.approvals, owners, signed, nil, []) do
      {total, min_weight} = Enum.reduce(rest, {first, first}, fn w, {sum, lo} -> {sum + w, min(lo, w)} end)
      total >= config.threshold and total - min_weight < config.threshold
    else
      _ -> false
    end
  end

  defp approval_weights([], _owners, _digest, _previous, weights), do: {:ok, weights}

  defp approval_weights([approval | rest], owners, digest, previous, weights) do
    with {:ok, signer} <- ProofSignature.recover_owner_approval(approval, digest),
         {:ok, address} <- Address.validate(signer),
         true <- is_nil(previous) or previous < address,
         {:ok, weight} <- Map.fetch(owners, address) do
      approval_weights(rest, owners, digest, address, [weight | weights])
    end
  end

  @doc false
  @spec matches_commitment?(t(), <<_::256>>) :: boolean()
  def matches_commitment?(config, stored) do
    set =
      IO.iodata_to_binary([
        <<config.threshold, length(config.owners)>> | Enum.map(config.owners, fn {owner, weight} -> [owner, weight] end)
      ])

    actual = Hash.keccak(<<"tempo:configurable-account:config", config.salt::binary, config.version::64, set::binary>>)

    case stored do
      @zero ->
        <<_::96, address::binary-size(20)>> =
          Hash.keccak(<<"tempo:configurable-account:account", config.salt::binary, set::binary>>)

        actual != @zero and config.version == 0 and config.account == address

      _ ->
        stored == actual
    end
  end
end
