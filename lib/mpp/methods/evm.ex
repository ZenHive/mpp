# The shared callback set IS a behaviour (`use MPP.Method`); reach's source frontend
# can't see the macro-injected `@behaviour`, so the candidate smell false-positives.
# reach:disable-next-line behaviour_candidate
defmodule MPP.Methods.EVM do
  @moduledoc """
  Generic EVM payment method — verifies on-chain ERC-20 or native ETH transfers.

  Works on any EVM chain (Ethereum, Base, Polygon, Arbitrum, etc.) by configuring
  the appropriate RPC endpoint and chain ID. The client broadcasts a transaction,
  then presents the transaction hash and a signed proof. The server fetches the receipt
  via RPC and verifies the transfer matches the charge intent.

  ## Configuration

  Pass EVM-specific config via `:method_config` in `MPP.Plug` opts:

      plug MPP.Plug,
        secret_key: "a-random-secret-of-at-least-32-bytes",
        realm: "api.example.com",
        method: MPP.Methods.EVM,
        amount: "1000000",
        currency: "0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48",
        method_config: %{
          "rpc_url" => "https://mainnet.infura.io/v3/YOUR_KEY",
          "chain_id" => 1
        }

  ## Config Keys

    * `"rpc_url"` — (required) JSON-RPC endpoint URL for the target EVM chain
    * `"chain_id"` — (required) EIP-155 chain ID of the target network,
      advertised as `chainId` in challenge `methodDetails` (e.g. `1` for
      Ethereum mainnet, `8453` for Base, `11155111` for Sepolia). Clients
      reject challenges whose `chainId` they do not support.
    * `"permit2_address"` — (optional) Permit2 contract advertised as
      `permit2Address` in challenge `methodDetails`. Defaults to the canonical
      deployment `0x000000000022D473030F116dDEE9F6B43aC78BA3`
    * `"require_presenter_binding"` — hash credentials require a signed proof by
      default (including `nil`). Set to `false` to accept unsigned hashes.
      A supplied `presenterSignature` is always verified.
    * `"store"` — (optional) replay-dedup store, **on by default** (see "Replay
      protection"): when absent, the app-started `MPP.Tempo.ConCacheStore` enforces
      single-use of each on-chain transaction hash out of the box. Pass a module
      implementing `MPP.Tempo.Store` (Redis/Postgres for multi-node) or
      `{MPP.Tempo.ConCacheStore, opts}`; a configured store MUST implement the atomic
      `check_and_mark/2`. Pass `store: false` to opt out (not recommended)
    * `"private_key"` — (required for direct `type="authorization"` and `type="permit2"`)
      server-only secp256k1 key used to submit settlement (pays gas)
    * `"settle_authorization"` — (optional, server-only) `{callback/2, configuration}`
      for custom EIP-3009 submission without an MPP private key. See
      `MPP.Methods.EVM.Authorization.settle/3` and the README consumer example.
    * `"permit2"` — (optional) `true` to advertise and settle `type="permit2"`
    * `"transaction"` — (optional) `true` to accept and advertise `type="transaction"`
      for ERC-20 charges without splits. The client signs an EIP-1559 transfer and
      the server broadcasts it; the client pays gas. Without the flag, the type is
      rejected: EVM challenges always populate `credentialTypes`, so the draft's
      omitted-list MUST-accept default does not apply
    * `"splits"` — (optional) ordered extra `%{"recipient" => ..., "amount" => ...}`
      legs; advertised and settled only via Permit2. Sum must be strictly less
      than the charge amount (primary recipient gets the remainder)
    * `"authorization"` — (optional) EIP-712 domain `%{"name" => ..., "version" => ...}`
      for a custom EIP-3009 token. Known Circle USDC/EURC contracts are
      resolved automatically
    * `"max_fee_per_gas"` / `"max_priority_fee_per_gas"` — (optional) EIP-1559
      fees for authorization and Permit2 settlement, as wei integers or `{n, :gwei}` tuples
    * `"req_options"` — (optional) merged into the `Onchain.RPC` call as
      `:req_options` (e.g. `[plug: {Req.Test, MyMod}]`) for testing stubs

  ## Replay protection

  By default the store checks each transaction hash before RPC verification
  and atomically marks it used after a successful transfer match, reusing the same
  `MPP.Tempo.Store` behaviour (and `MPP.Tempo.ConCacheStore`) as the Tempo method.
  The store's TTL must be ≥ your challenge `expires_in` (a good default is 2×) so a
  hash cannot be evicted and replayed while its challenge is still valid.

  ## Presenter binding

  When `presenterBinding` is advertised, typed and untyped hash credentials
  must include a top-level `source` (`did:pkh:eip155:<chain_id>:<address>`) and a
  payload `presenterSignature`. The source account signs the EIP-712 `Proof`
  (`account`, `challengeId`, `realm`) in the MPP v3 domain on the configured chain.
  The account must match the ERC-20 transfer sender or both native transaction
  and receipt senders. The store enforces single use independently of this proof.

  Presenter binding verifies 65-byte EOA ECDSA signatures. For smart-contract
  wallets (ERC-1271), set `"require_presenter_binding" => false` to allow unsigned
  hashes or use `authorization` or `permit2` where supported.

  ## Credential Payload

  Four charge payload types are accepted:

    * `type="hash"` (or an untyped `"hash"` field) — client-broadcast transaction
      hash. The server fetches the receipt and matches `token`/`to`/`amount`.
    * `type="transaction"` — client-signed EIP-1559 ERC-20 `transfer`. The
      server validates chain, token, recipient, amount, and challenge expiry,
      then broadcasts. Accepted and advertised only when `"transaction" => true`
      and the charge is an ERC-20 without splits. Splits are rejected.
    * `type="authorization"` — EIP-3009 `transferWithAuthorization` for tokens
      that implement it (Circle USDC/EURC). The client signs off-chain; the
      server submits the authorization and pays gas. The EIP-3009 nonce MUST be
      `keccak256(challenge.id <> challenge.realm)` (`challengeHash`). Advertised
      only when the currency is a known EIP-3009 token (or
      `"authorization" => %{"name" => ..., "version" => ...}` is configured)
      and `"private_key"` or `"settle_authorization"` is set for settlement.

    * `type="permit2"` — off-chain Permit2 witness authorization. Enable with
      `"permit2" => true` and `"private_key"`. The server pays gas and settles
      primary and split transfers atomically. Use `MPP.Methods.EVM.Permit2.sign/5`
      with the server's spender address; the payer needs an ERC-20 approval.
      `"splits"` contains ordered recipient/amount maps, subtracted from the total.
      Split charges accept only Permit2 credentials.

  ## Currency Conventions

    * ERC-20 tokens: use the token contract address as currency
      (e.g., `"0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48"` for USDC on Ethereum)
    * Native ETH: use `"ETH"` or the zero address
      (`"0x0000000000000000000000000000000000000000"`)

  ## Dependencies

  Requires the `onchain` package for address validation and Transfer event parsing.
  """

  use MPP.Method
  use Descripex, namespace: "/methods"

  alias MPP.DID
  alias MPP.Errors
  alias MPP.Intents.Charge
  alias MPP.Methods.EVM.Authorization
  alias MPP.Methods.EVM.Permit2
  alias MPP.Methods.EVM.RPC, as: EvmRPC
  alias MPP.Methods.EVM.Transaction
  alias MPP.Methods.Shared
  alias MPP.Methods.Tempo.Proof
  alias MPP.Receipt
  alias MPP.Tempo.ConCacheStore
  alias MPP.Tempo.Store

  require Logger

  # draft-evm-charge-00.md:276-291
  # (tempoxyz/mpp-specs@3fa03a9385fb4cc65b05815ba4acdaf5b0d9766a):
  # methodDetails.chainId is REQUIRED (EIP-155 chain ID).
  @required_config_keys ~w(rpc_url chain_id)
  @zero_address "0x0000000000000000000000000000000000000000"

  # draft-evm-charge-00.md:235 (canonical Permit2)
  @canonical_permit2_address "0x000000000022D473030F116dDEE9F6B43aC78BA3"

  # Single-use dedup: an EVM tx hash is namespaced separately from Tempo's
  # "mpp:charge:" keyspace so one shared store can back both methods without
  # cross-method key collisions.
  @store_key_prefix "mpp:evm:"
  @internal_payment_error_detail "An internal payment error occurred."
  @zero_amount_non_proof_detail "Zero-amount challenges require a proof credential"

  api(:method_name, "Return the payment method identifier for EVM.")

  @impl MPP.Method
  @spec method_name() :: String.t()
  def method_name, do: "evm"

  api(
    :credential_types,
    "Return the implemented EVM charge payload types: permit2, authorization, transaction, and hash."
  )

  @impl MPP.Method
  @spec credential_types() :: [String.t()]
  def credential_types, do: ~w(permit2 authorization transaction hash)

  api(
    :validate_config!,
    "Validate EVM method_config at init time. Raises on missing `rpc_url` or `chain_id`.",
    params: [
      config: [kind: :value, description: "method_config map to validate"]
    ],
    returns: %{type: :atom, description: "`:ok` on success, raises `ArgumentError` on missing keys"}
  )

  @impl MPP.Method
  @spec validate_config!(map()) :: :ok
  def validate_config!(config) do
    missing = Enum.filter(@required_config_keys, &is_nil(config[&1]))

    if missing != [] do
      raise ArgumentError,
            "MPP.Methods.EVM requires these keys in method_config: #{Enum.join(missing, ", ")}"
    end

    if config["require_presenter_binding"] not in [nil, true, false] do
      raise ArgumentError, ~s{MPP.Methods.EVM "require_presenter_binding" must be a boolean or nil}
    end

    validate_store!(config["store"])
    Authorization.validate_config!(config["authorization"])
    Authorization.validate_settlement!(config["settle_authorization"])
    :ok
  end

  api(:verify, "Verify an EVM credential by checking on-chain settlement via transaction receipt.",
    params: [
      payload: [
        kind: :value,
        description:
          ~s{Credential payload map: `"hash"` (0x-prefixed transaction hash), `type="transaction"` signed EIP-1559 transfer, `type="authorization"` EIP-3009 fields, or `type="permit2"` Permit2 fields}
      ],
      charge: [
        kind: :value,
        description: "Charge intent struct with amount, currency, recipient, and method_details (including `rpc_url`)"
      ]
    ],
    returns: %{type: :tagged_tuple, description: "`{:ok, receipt}` on success, `{:error, error}` on failure"},
    errors: [:invalid_payload, :verification_failed]
  )

  @impl MPP.Method
  @spec verify(map(), Charge.t()) :: {:ok, Receipt.t()} | {:error, Errors.t()}
  def verify(%{"type" => "permit2"} = payload, %Charge{} = charge), do: Permit2.settle(payload, charge)

  def verify(payload, %Charge{} = charge) do
    with {:ok, receipt, _payer} <- verify_with_payer(payload, charge), do: {:ok, receipt}
  end

  api(
    :verify_with_payer,
    "Verify an EVM payment credential and return `{:ok, receipt, payer}`.",
    params: [
      payload: [kind: :value, description: "EVM credential payload map"],
      charge: [kind: :value, description: "`%Charge{}` intent struct with EVM method_details"]
    ],
    returns: %{
      type: :tagged_tuple,
      description: "`{:ok, receipt, payer}` on success, `{:error, %Errors{}}` on failure"
    }
  )

  @impl MPP.Method
  @spec verify_with_payer(map(), Charge.t()) :: {:ok, Receipt.t(), String.t()} | {:error, Errors.t()}
  def verify_with_payer(%{"type" => "permit2"} = payload, %Charge{} = charge) do
    # settle/2 checks the transfer logs against the recovered owner but only returns the receipt.
    with {:ok, owner} <- Permit2.verify(payload, charge),
         {:ok, receipt} <- Permit2.settle(payload, charge) do
      {:ok, receipt, owner}
    end
  end

  def verify_with_payer(%{"type" => "transaction"} = payload, %Charge{} = charge) do
    config = charge.method_details || %{}
    store = Store.for_method(config["store"], "evm")

    with :ok <- reject_non_proof_for_zero_amount(charge),
         :ok <- require_recipient(charge),
         {:ok, prepared} <- Transaction.validate(payload, charge),
         {:ok, rpc_url} <- Shared.require_config(config, "rpc_url", "EVM"),
         :ok <- check_hash_unused(store, prepared.hash),
         {:ok, hash} <- Transaction.broadcast(prepared, charge),
         :ok <- match_broadcast_hash(prepared.hash, hash),
         {:ok, receipt, payer} <- verify_erc20_transfer(hash, charge, rpc_url, config),
         :ok <- commit_hash_used(store, hash, config) do
      {:ok, receipt, payer}
    end
  end

  def verify_with_payer(%{"type" => "authorization"} = payload, %Charge{} = charge) do
    config = charge.method_details || %{}
    store = Store.for_method(config["store"], "evm")

    with :ok <- reject_non_proof_for_zero_amount(charge),
         :ok <- reject_splits(config, "authorization"),
         :ok <- require_recipient(charge),
         {:ok, rpc_url} <- Shared.require_config(config, "rpc_url", "EVM"),
         {:ok, hash} <- Authorization.settle(payload, charge),
         :ok <- check_hash_unused(store, hash),
         {:ok, receipt, payer} <- verify_erc20_transfer(hash, charge, rpc_url, config, payload["from"]),
         :ok <- commit_hash_used(store, hash, config) do
      {:ok, receipt, payer}
    end
  end

  def verify_with_payer(payload, %Charge{} = charge) do
    config = charge.method_details || %{}
    store = Store.for_method(config["store"], "evm")

    with :ok <- reject_non_proof_for_zero_amount(charge),
         :ok <- reject_splits(config, "hash"),
         {:ok, hash} <- Shared.extract_hash(payload),
         {:ok, rpc_url} <- Shared.require_config(config, "rpc_url", "EVM"),
         :ok <- require_recipient(charge),
         {:ok, expected_from} <- verify_hash_presenter(payload, config),
         :ok <- check_hash_unused(store, hash),
         {:ok, receipt, payer} <- verify_transfer(hash, charge, rpc_url, config, expected_from),
         :ok <- commit_hash_used(store, hash, config) do
      {:ok, receipt, payer}
    end
  end

  @spec presenter_binding_required?(map()) :: boolean()
  defp presenter_binding_required?(config), do: config["require_presenter_binding"] != false

  @spec verify_hash_presenter(map(), map()) :: {:ok, String.t() | nil} | {:error, Errors.t()}
  defp verify_hash_presenter(payload, config) do
    case payload["presenterSignature"] do
      signature when is_binary(signature) and signature != "" ->
        verify_presenter_signature(signature, config)

      nil ->
        if presenter_binding_required?(config),
          do: {:error, Errors.new(:invalid_payload, "Presenter binding requires 'presenterSignature'")},
          else: {:ok, nil}

      _ ->
        {:error, Errors.new(:invalid_payload, "Invalid 'presenterSignature' field in credential payload")}
    end
  end

  @spec verify_presenter_signature(String.t(), map()) :: {:ok, String.t()} | {:error, Errors.t()}
  defp verify_presenter_signature(signature, config) do
    with {:ok, chain_id} <- EvmRPC.require_chain_id(config),
         source when is_binary(source) <- config["credential_source"],
         true <- String.starts_with?(source, "did:pkh:eip155:#{chain_id}:0x"),
         {:ok, %{chain_id: ^chain_id, address: account}} <- DID.parse_evm_did(source),
         true <- Regex.match?(~r/\A(?:0x)?[a-fA-F0-9]{128}(?:00|01|1[bBcC])\z/, signature),
         id when is_binary(id) and id != "" <- config["challenge_id"],
         realm when is_binary(realm) and realm != "" <- config["realm"],
         params = %{account: account, chain_id: chain_id, challenge_id: id, realm: realm},
         :ok <- Proof.verify_signature(params, signature, account) do
      {:ok, account}
    else
      _ -> {:error, Errors.new(:verification_failed, "Invalid presenter proof for credential source and challenge")}
    end
  end

  # Dispatches to native or ERC-20 verification. Called between the dedup
  # fast-reject (check_hash_unused) and the atomic commit (commit_hash_used).
  @spec verify_transfer(String.t(), Charge.t(), String.t(), map(), String.t() | nil) ::
          {:ok, Receipt.t(), String.t()} | {:error, Errors.t()}
  defp verify_transfer(hash, charge, rpc_url, config, expected_from) do
    if native_currency?(charge.currency) do
      verify_native_transfer(hash, charge, rpc_url, config, expected_from)
    else
      verify_erc20_transfer(hash, charge, rpc_url, config, expected_from)
    end
  end

  api(
    :challenge_method_details,
    "Return EVM-specific fields (`chainId`, `credentialTypes`, `permit2Address`) for the 402 challenge.",
    params: [
      charge: [
        kind: :value,
        description: "Charge struct with method_details containing required `chain_id` and optional `permit2_address`"
      ]
    ],
    returns: %{
      type: :map,
      description:
        "Map with required `chainId` (EIP-155), `credentialTypes`, `permit2Address`, and `presenterBinding` when required"
    }
  )

  @impl MPP.Method
  @spec challenge_method_details(Charge.t()) :: map()
  def challenge_method_details(%Charge{} = charge) do
    config = charge.method_details || %{}

    types = advertised_credential_types(charge)

    details = %{
      "credentialTypes" => types,
      "permit2Address" => config["permit2_address"] || @canonical_permit2_address
    }

    details =
      if Permit2.offered?(charge) and Map.has_key?(config, "splits"),
        do: Map.put(details, "splits", config["splits"]),
        else: details

    details =
      if presenter_binding_required?(config) and "hash" in types,
        do: Map.put(details, "presenterBinding", true),
        else: details

    case config["chain_id"] do
      nil -> details
      chain_id -> Map.put(details, "chainId", chain_id)
    end
  end

  @spec advertised_credential_types(Charge.t()) :: [String.t()]
  defp advertised_credential_types(charge) do
    types = if Authorization.offered?(charge), do: ~w(authorization hash), else: ~w(hash)
    types = if Map.has_key?(charge.method_details || %{}, "splits"), do: [], else: types
    types = if Transaction.offered?(charge), do: insert_transaction(types), else: types
    if Permit2.offered?(charge), do: ["permit2" | types], else: types
  end

  defp insert_transaction(types) do
    {before, rest} = Enum.split_while(types, &(&1 != "hash"))
    before ++ ["transaction" | rest]
  end

  # --- ERC-20 verification ---

  # Fetches the transaction receipt, parses Transfer logs, and finds a matching transfer.
  # `expected_from` is the EIP-3009 signer or the verified hash presenter.
  defp verify_erc20_transfer(hash, charge, rpc_url, config, expected_from \\ nil) do
    with {:ok, receipt} <- fetch_receipt(hash, rpc_url, config),
         :ok <- Shared.check_receipt_status(receipt),
         {:ok, transfer} <- find_matching_transfer(receipt, charge, expected_from) do
      {:ok, Receipt.new(method: "evm", reference: hash, external_id: charge.external_id), String.downcase(transfer.from)}
    end
  end

  # --- Native ETH verification ---

  # Fetches the transaction, checks value matches charge amount, and verifies recipient.
  @spec verify_native_transfer(String.t(), Charge.t(), String.t(), map(), String.t() | nil) ::
          {:ok, Receipt.t(), String.t()} | {:error, Errors.t()}
  defp verify_native_transfer(hash, charge, rpc_url, config, expected_from) do
    with {:ok, receipt} <- fetch_receipt(hash, rpc_url, config),
         :ok <- Shared.check_receipt_status(receipt),
         {:ok, tx} <- fetch_transaction(hash, rpc_url, config),
         :ok <- check_native_transfer(tx, charge, expected_from),
         true <- from_matches?(receipt, expected_from) do
      {:ok, Receipt.new(method: "evm", reference: hash, external_id: charge.external_id),
       Onchain.Hex.encode_hex(receipt.from)}
    else
      false -> {:error, Errors.new(:verification_failed, "Receipt sender does not match presenter")}
      {:error, _} = error -> error
    end
  end

  # Verifies a native ETH transfer: recipient and value must match the charge.
  @spec check_native_transfer(map(), Charge.t(), String.t() | nil) :: :ok | {:error, Errors.t()}
  defp check_native_transfer(tx, charge, expected_from) do
    with {:ok, expected_amount} <- Shared.parse_charge_amount(charge.amount) do
      cond do
        not from_matches?(tx, expected_from) ->
          {:error, Errors.new(:verification_failed, "Transaction sender does not match presenter")}

        !Onchain.Address.equal?(tx.to, charge.recipient) ->
          {:error, Errors.new(:verification_failed, "Transaction recipient does not match charge recipient")}

        tx.value != expected_amount ->
          {:error,
           Errors.new(
             :verification_failed,
             "Transaction value #{tx.value} does not match charge amount #{charge.amount}"
           )}

        true ->
          :ok
      end
    end
  end

  # --- Transfer matching ---

  # Parses Transfer events from receipt logs and finds one matching the charge.
  defp find_matching_transfer(%{logs: logs}, %Charge{} = charge, expected_from) do
    with {:ok, amount_int} <- Shared.parse_charge_amount(charge.amount),
         {:ok, transfers} <- Onchain.Transfer.parse_logs(logs) do
      match =
        Enum.find(transfers, fn transfer ->
          Onchain.Address.equal?(transfer.token, charge.currency) and
            Onchain.Address.equal?(transfer.to, charge.recipient) and
            transfer.amount == amount_int and
            from_matches?(transfer, expected_from)
        end)

      case match do
        nil -> {:error, Errors.new(:verification_failed, "No matching Transfer event found in transaction")}
        transfer -> {:ok, transfer}
      end
    end
  end

  defp from_matches?(_transfer, nil), do: true
  defp from_matches?(transfer, expected_from), do: Onchain.Address.equal?(transfer.from, expected_from)

  # --- RPC (delegated to Onchain.RPC) ---
  # Onchain.RPC returns atom-keyed, hex-decoded receipts/transactions and is
  # Req-stubbable via the `:req_options` opt (e.g. `[plug: {Req.Test, EVM}]`).

  defp fetch_receipt(hash, rpc_url, config) do
    case Onchain.RPC.get_transaction_receipt(hash, EvmRPC.rpc_opts(rpc_url, config)) do
      {:ok, nil} ->
        {:error, Errors.new(:verification_failed, "Transaction not found on-chain")}

      {:ok, receipt} ->
        {:ok, receipt}

      {:error, reason} ->
        Logger.warning("MPP.Methods.EVM: RPC get_transaction_receipt failed: #{inspect(reason)}")
        {:error, Errors.new(:internal_payment_error, @internal_payment_error_detail)}
    end
  end

  @spec fetch_transaction(String.t(), String.t(), map()) :: {:ok, map()} | {:error, Errors.t()}
  defp fetch_transaction(hash, rpc_url, config) do
    case EvmRPC.transaction_by_hash(hash, EvmRPC.rpc_opts(rpc_url, config)) do
      {:ok, nil} ->
        {:error, Errors.new(:verification_failed, "Transaction not found on-chain")}

      {:ok, tx} ->
        {:ok, tx}

      {:error, reason} ->
        Logger.warning("MPP.Methods.EVM: RPC eth_getTransactionByHash failed: #{inspect(reason)}")
        {:error, Errors.new(:internal_payment_error, @internal_payment_error_detail)}
    end
  end

  # Only Permit2 settles the split legs. Advertising already excludes hash and
  # authorization on a split charge (`Authorization.offered?/1`,
  # `advertised_credential_types/1`); this rejects an unsolicited one, which
  # would otherwise pay the primary recipient the full amount and no split leg.
  defp reject_splits(config, credential_type) do
    if Map.has_key?(config, "splits"),
      do: {:error, Errors.new(:verification_failed, "EVM #{credential_type} credentials do not support splits")},
      else: :ok
  end

  # --- Shared helpers ---

  # EVM verification requires a recipient address — fail fast if nil.
  defp require_recipient(%Charge{recipient: nil}),
    do: {:error, Errors.new(:verification_failed, "EVM method requires a recipient address")}

  defp require_recipient(%Charge{}), do: :ok

  defp reject_non_proof_for_zero_amount(%Charge{amount: "0"}) do
    {:error, Errors.new(:verification_failed, @zero_amount_non_proof_detail)}
  end

  defp reject_non_proof_for_zero_amount(_charge), do: :ok

  # The hash eth_sendRawTransaction returns MUST be the keccak of the canonical raw
  # bytes we computed before broadcast: the dedup fast-reject keys on the computed
  # hash and the atomic commit keys on the broadcast hash, so a divergence would
  # split one credential across two store keys.
  defp match_broadcast_hash(hash, hash), do: :ok

  defp match_broadcast_hash(_computed, _broadcast) do
    {:error, Errors.new(:verification_failed, "Broadcast hash does not match the signed transaction")}
  end

  # Returns true if the currency represents native ETH (not an ERC-20 token).
  defp native_currency?(currency) when is_binary(currency) do
    down = String.downcase(currency)
    down == "eth" or down == String.downcase(@zero_address)
  end

  # --- Single-use dedup (mirrors MPP.Methods.Tempo's type="hash" path) ---
  # Reuses the MPP.Tempo.Store behaviour: fast-reject read before on-chain
  # verification, atomic commit after. These thin wrappers are extraction
  # candidates for the shared-helper refactor (roadmap task 73).

  # Read-only pre-check: reject a tx hash already recorded as used.
  defp check_hash_unused(nil, _hash), do: :ok

  defp check_hash_unused(store, hash) do
    case Store.get(store, store_key(hash)) do
      :not_found -> :ok
      {:ok, _} -> {:error, Errors.new(:invalid_challenge, "Transaction hash already used")}
      {:error, _reason} -> {:error, Errors.new(:internal_payment_error, @internal_payment_error_detail)}
    end
  end

  # Commits a hash as used AFTER successful on-chain verification, via the store's
  # atomic check_and_mark/2: concurrent same-hash requests collide here, so exactly
  # one wins and the loser gets "already used". Atomicity is guaranteed by
  # validate_store!/1 (a non-atomic store is rejected at init) — no fallback (GHSA-w8j7-7qc3-5f24).
  defp commit_hash_used(nil, _hash, _config), do: :ok

  defp commit_hash_used(store, hash, config) do
    case Store.check_and_mark(store, store_key(hash), System.system_time(:millisecond),
           challenge_expires: config["challenge_expires"]
         ) do
      :ok -> :ok
      {:error, :already_exists} -> {:error, Errors.new(:invalid_challenge, "Transaction hash already used")}
      {:error, _reason} -> {:error, Errors.new(:internal_payment_error, @internal_payment_error_detail)}
    end
  end

  # Canonical dedup key: lowercase the (0x-prefixed) hash so casing variants
  # of the same transaction collapse to one entry.
  defp store_key(hash), do: @store_key_prefix <> String.downcase(hash)

  # Validates the :store config. `nil`/absent resolves to the default store (replay
  # protection on by default); `false` is an explicit opt-out. A configured store MUST
  # implement the atomic check_and_mark/2 — a non-atomic get/put store is rejected here
  # rather than silently degrading to a racy fallback (GHSA-w8j7-7qc3-5f24).
  defp validate_store!(nil), do: :ok
  defp validate_store!(false), do: :ok

  defp validate_store!({ConCacheStore, opts}) do
    if !Keyword.keyword?(opts) do
      raise ArgumentError,
            "MPP.Methods.EVM :store opts for {MPP.Tempo.ConCacheStore, opts} must be a keyword list; got: #{inspect(opts)}"
    end

    validate_store!(ConCacheStore)
  end

  defp validate_store!(ConCacheStore), do: :ok

  defp validate_store!({store, _opts}) do
    raise ArgumentError,
          "MPP.Methods.EVM :store tuple form is only supported for {MPP.Tempo.ConCacheStore, opts}; got: #{inspect(store)}"
  end

  defp validate_store!(store) do
    if !Store.dedup_capable?(store) do
      raise ArgumentError,
            "MPP.Methods.EVM :store must be a module implementing MPP.Tempo.Store " <>
              "(get/1, put/2, check_and_mark/2 — atomic single-use is required; use `store: false` to disable dedup)"
    end

    :ok
  end
end
