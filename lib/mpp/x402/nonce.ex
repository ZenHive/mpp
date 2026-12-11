defmodule MPP.X402.Nonce do
  @moduledoc """
  x402 exact EIP-3009 nonce rules.

  Native Payment-auth credentials use `MPP.Methods.EVM.Authorization.challenge_hash/2`
  (`keccak256(id <> realm)`). x402 exact uses a random 32-byte nonce, or an
  mppx extension-bound SHA-256 nonce when `extensions.mppx` is present.
  With Tempo settlement binding, that value salts a Keccak commitment to the
  settlement recipient and chain (`refs/mppx/src/x402/internal/TempoSettlement.ts`).
  """

  alias MPP.JCS
  alias MPP.Methods.EVM.Authorization
  alias Onchain.ABI
  alias Onchain.Address
  alias Onchain.Hash
  alias Onchain.Hex

  @mppx_key "mppx"
  @tempo_domain "tempo:x402:settlement:v1"
  @tempo_types "(string,uint256,address,bytes32)"
  @uint256_limit 2 ** 256

  @doc "Select the base nonce from the extensions, before optional Tempo recipient binding."
  @spec contract(map() | nil) :: :random | :extension_bound
  def contract(%{"mppx" => _mppx}), do: :extension_bound
  def contract(_extensions), do: :random

  @doc "Generate a random 32-byte `0x`-prefixed EIP-3009 nonce."
  @spec random() :: String.t()
  def random do
    "0x" <> Base.encode16(:crypto.strong_rand_bytes(32), case: :lower)
  end

  @doc """
  Compute the mppx extension-bound nonce.

  SHA-256 of `serialize(accepted)|serialize(resource)|serialize(extensions)`
  where `serialize` is JCS then base64url (no padding), matching
  `refs/mppx/src/x402/internal/RouteBinding.ts`.
  """
  @spec extension_bound(map(), map(), map()) :: String.t()
  def extension_bound(accepted, resource, extensions) when is_map(accepted) and is_map(resource) and is_map(extensions) do
    input = Enum.map_join([accepted, resource, extensions], "|", &serialize/1)

    "0x" <> Base.encode16(:crypto.hash(:sha256, input), case: :lower)
  end

  @doc "Read the optional nonce-v1 settlement recipient from the accepted requirements."
  @spec tempo_recipient(map()) :: {:ok, String.t() | nil} | {:error, atom()}
  def tempo_recipient(%{"extra" => %{"tempoSettlementBinding" => "nonce-v1"} = extra}) do
    with {:ok, address} <- decode_recipient(extra["tempoSettlement"]) do
      {:ok, Address.checksum!(address)}
    end
  end

  def tempo_recipient(%{"extra" => %{"tempoSettlementBinding" => _}}), do: {:error, :unsupported_tempo_binding}
  def tempo_recipient(_accepted), do: {:ok, nil}

  @doc "Compute the nonce-v1 commitment for a Tempo settlement recipient and a wire-format salt."
  @spec tempo_bound(non_neg_integer(), String.t(), String.t()) :: {:ok, String.t()} | {:error, atom()}
  def tempo_bound(chain_id, recipient, salt) when is_integer(chain_id) and chain_id >= 0 and chain_id < @uint256_limit do
    with {:ok, address} <- decode_recipient(recipient),
         {:ok, salt_bytes} <- decode_tempo_salt(salt) do
      encoded = ABI.encode(@tempo_types, [{@tempo_domain, chain_id, address, salt_bytes}])
      {:ok, encoded |> Hash.keccak() |> Hex.encode()}
    end
  end

  def tempo_bound(_chain_id, _recipient, _salt), do: {:error, :invalid_network}

  @doc "Decode the 0x-prefixed bytes32 salt carried in the exact payment payload."
  @spec decode_tempo_salt(term()) :: {:ok, <<_::256>>} | {:error, :invalid_tempo_salt}
  def decode_tempo_salt(salt), do: decode_hex(salt, 64, :invalid_tempo_salt)

  defp decode_recipient(recipient), do: decode_hex(recipient, 40, :invalid_tempo_recipient)

  defp decode_hex("0x" <> hex, size, error) when byte_size(hex) == size do
    case Base.decode16(hex, case: :mixed) do
      {:ok, _bytes} = ok -> ok
      :error -> {:error, error}
    end
  end

  defp decode_hex(_value, _size, error), do: {:error, error}

  @doc """
  Return true when `nonce` is the native challengeHash for `id`/`realm`.

  Used to prove the shared signing primitive cannot satisfy the x402 contract
  by presenting a native nonce, and vice versa.
  """
  @spec challenge_hash?(String.t(), String.t(), String.t()) :: boolean()
  def challenge_hash?(nonce, id, realm) when is_binary(nonce) and is_binary(id) and is_binary(realm) do
    String.downcase(nonce) == String.downcase(Authorization.challenge_hash(id, realm))
  end

  @doc "Insert a fresh `info.nonce` salt under `extensions.mppx` for extension-bound signing."
  @spec with_nonce_salt(map()) :: map()
  def with_nonce_salt(%{@mppx_key => mppx} = extensions) when is_map(mppx) do
    info = Map.get(mppx, "info", %{})
    info = if is_map(info), do: info, else: %{}
    mppx = Map.put(mppx, "info", Map.put(info, "nonce", Base.encode16(:crypto.strong_rand_bytes(32), case: :lower)))
    Map.put(extensions, @mppx_key, mppx)
  end

  def with_nonce_salt(extensions) when is_map(extensions), do: extensions

  defp serialize(term), do: term |> JCS.canonicalize() |> Base.url_encode64(padding: false)
end
