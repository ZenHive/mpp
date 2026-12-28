defmodule MPP.Methods.Tempo do
  @moduledoc """
  Tempo payment method — verifies payment via on-chain TIP-20 token transfer.

  Tempo supports two credential types:

    * `type="hash"` — Client already broadcast the transaction; server verifies
      the receipt via RPC (`eth_getTransactionReceipt`).
    * `type="transaction"` — Client sends a signed Tempo Transaction (0x76);
      server decodes, optionally adds fee payer signature, broadcasts, and verifies.

  ## Configuration

  Pass Tempo-specific config via `:method_config` in `MPP.Plug` opts:

      plug MPP.Plug,
        secret_key: "a-random-secret-of-at-least-32-bytes",
        realm: "api.example.com",
        method: MPP.Methods.Tempo,
        amount: "1000000",
        currency: "0x20c0000000000000000000000000000000000000",
        method_config: %{
          "rpc_url" => "https://rpc.moderato.tempo.xyz",
          "chain_id" => 42431,
          "fee_payer" => false
        }

  ## Config Keys

    * `"rpc_url"` — (required) Tempo RPC endpoint URL
    * `"chain_id"` — (optional) network chain ID, defaults to `42431` (Moderato testnet)
    * `"credential_grace_ms"` — milliseconds to accept a late hash credential when
      its transaction was mined strictly before the challenge expired. Defaults to
      zero. The maximum is 300,000 milliseconds.
    * `"fee_payer"` — (optional) enable server-side fee sponsorship, defaults to `false`.
      When `true`, the server co-signs client transactions with domain `0x78` to pay
      transaction fees. Requires `"fee_payer_private_key"` and `"fee_token"`, unless
      `"fee_payer_url"` is set for hosted sponsorship. Sponsorship also requires an
      explicitly selected atomic `"store"`.
    * `"fee_payer_url"` — (optional) URL of a hosted fee-payer service that implements
      `eth_fillTransaction`. When set, the server delegates co-signing to the remote
      endpoint instead of using `"fee_payer_private_key"`. Mutually exclusive with the
      local key path.
    * `"fee_payer_req_options"` — (optional) keyword list of `Req` options used only
      for requests to `"fee_payer_url"`, such as an `Authorization` header for the
      hosted service. `"req_options"` applies to the chain RPC only and never reaches
      the fee payer, and these options never reach the RPC. Hosted fee-payer requests
      never follow redirects, are never retried and always post the fill request to
      `"fee_payer_url"`, whatever these options say.
    * `"sponsor_budget_id"` — required with `"fee_payer_url"`; stable identity shared
      by every endpoint using the same hosted sponsor wallet. It is normalized before
      use and should normally be that wallet's address.
    * `"fee_payer_private_key"` — (required when `fee_payer: true` and no `fee_payer_url`)
      hex-encoded 32-byte
      secp256k1 private key for the fee payer account
    * `"fee_token"` — (required for local co-sign when `fee_payer: true` and no
      `fee_payer_url`) hex address of a USD-denominated
      TIP-20 token to use for fee payment (e.g., pathUSD or OUSD). Must be on the sponsor
      allowlist (`fee_payer_allowed_fee_tokens` or per-chain defaults).
    * `"fee_payer_allowed_fee_tokens"` — (optional, `fee_payer: true` only) list of
      hex addresses overriding the default sponsor fee-token allowlist
      (OUSD, then the chain's default currency — USDC.e on mainnet, pathUSD on
      Moderato — then pathUSD). A hosted fee payer chooses
      the fee token it charges; name that token here when it is outside the
      default, or the filled transaction is rejected.
    * `"fee_payer_policy"` — (optional, `fee_payer: true` only) map of sponsor
      ceilings overriding the per-chain defaults: `"max_gas"`,
      `"max_fee_per_gas"`, `"max_priority_fee_per_gas"`, `"max_total_fee"` (wei),
      and `"max_validity_window_seconds"` (seconds, at least 15). A sponsored
      transaction must carry at least 15 seconds of remaining `valid_before`
      validity, checked before co-sign and again before broadcast. Sponsored
      pull charges must use an endpoint `:expires_in` of at least 15 seconds.
      Bounds the client-supplied
      gas fields and validity window before the server co-signs so a malicious
      client cannot drain the fee-payer wallet via inflated gas price, total fee
      budget, or a padded access list, nor hold a co-signed sponsorship
      broadcastable far into the future. The same map accepts
      `"max_in_flight_total_fee"` and `"max_in_flight_reservations"` for aggregate
      worst-case exposure. See `MPP.Methods.Tempo.FeePayerPolicy`.
    * `"clock"` — (optional, server-only) zero-arity function returning the
      current Unix time in milliseconds, read for every sponsored
      remaining-validity check. It must track and advance with real time: the
      checks before co-sign and before send measure elapsed time, so a frozen
      or backdated clock disables them. Defaults to the system clock; inject
      one for deterministic time in tests.
    * `"sponsor_budget_reconcile"` — (optional, defaults to `false`) when `true`, an
      at-capacity request checks a bounded set of pending async transaction receipts
      before rejecting.
    * `"memo"` — removed. Configuring a static memo raises at startup (`MPP.Plug.init/1`),
      so a challenge never carries `methodDetails.memo`. See *Memo rules* below.
    * `"wait_for_confirmation"` — (optional) when `false`, broadcasts without waiting
      for on-chain confirmation. Pre-simulates the transaction first (same guard as the
      default path: `eth_simulateV1` of the full transaction, or for a sponsored one an
      `eth_call` of the sender's calls before co-sign and of the co-signed transaction
      with its fee payer signature) to reject a tx that would revert before broadcast,
      then broadcasts async and returns an optimistic receipt.
      Default `true`.
    * `"confirmation_timeout_ms"` — (optional, default `30_000`) the receipt wait of a
      confirming broadcast. The synchronous send may use two thirds of it. When the
      send's outcome is ambiguous (a timeout, a lost connection, an HTTP 5xx, or the
      node already holding the transaction), the receipt is polled until this
      deadline, or until 2 s after the transaction's `validBefore` plus one final
      lookup, and a confirmed receipt settles the charge. A send without a receipt
      wait makes one lookup instead. An outcome that stays open fails with an
      `internal_payment_error` whose detail names the transaction hash and
      `validBefore` (clients receive the fixed internal-error text). A failed
      settlement does not consume the credential: resending it under the same
      challenge settles the transaction this server sent, by its receipt or by
      sending it again, and a settled one is rejected as already used.
    * `"receipt_poll_interval_ms"` — (optional, default `1_000`) the interval of that
      receipt polling.
    * `"store"` — (optional) replay-dedup store. It also holds the record of a
      send whose outcome is open (see *Memo rules*). **On by default** — when absent, the
      app-started `MPP.Tempo.ConCacheStore` is used so replay protection is enabled out of
      the box (issue #7). Pass a module implementing `MPP.Tempo.Store` (Redis,
      Postgres, etc. — for multi-node deployments) or `{MPP.Tempo.ConCacheStore, opts}` to
      configure the built-in store (for example a custom cache `:name`). A configured store
      MUST implement the atomic `check_and_mark/2`. Pass `store: false` to explicitly opt out
      of dedup (not recommended).
      Fee sponsorship is stricter: the store must be selected explicitly and implement
      atomic `update/3`. `MPP.Tempo.ConCacheStore` provides a single-node bound. Every
      node and endpoint sponsoring the same wallet must use the same physical shared
      atomic backend for a cluster-wide bound.
    * `"machine_token_enabled"` — (optional) advertise and verify first-party
      machine-token charge payments through both live deployments (MACH and
      machineUSD). When `true`, 402 method details include
      `"machineTokenEnabled" => true`, hash receipts may settle from either
      canonical swapper, and `type="transaction"` credentials may match that
      deployment's exact `[approve, swapTo]` route. A machine-token address is
      not a charge currency. Supported only on Tempo mainnet (`4217`) and
      Moderato (`42431`). Defaults to `false`.
    * `"require_presenter_binding"` — (optional) require `type="hash"` and
      `type="transaction"` credential presenters to prove control of the transfer's
      sender wallet via a `"presenterSignature"` payload field (see *Presenter
      binding* below). Defaults to `false`.
    * `"supported_modes"` — (optional) non-empty list of `"pull"` and/or `"push"`.
      Advertised as `methodDetails.supportedModes`. `"pull"` is `type="transaction"`
      (server broadcasts); `"push"` is `type="hash"` (client already broadcast).
      Fee-sponsored routes must include `"pull"` when setting this option.
      When set, a credential whose mode is not listed is rejected before RPC.
      Omitted (the default) allows both modes. Zero-amount `type="proof"`
      credentials ignore this field (draft-tempo-charge-00; mpp-rs #455).

  ## Credential Payload

  The credential `payload` map must contain one of:

    * `"type" => "hash"`, `"hash" => "0x..."` — transaction hash for receipt verification
    * `"type" => "transaction"`, `"signature" => "..."` — RLP-serialized signed Tempo Transaction

  Both may additionally carry `"presenterSignature" => "0x..."` (see below).

  `type="hash"` and `type="proof"` credentials are accepted only for a challenge
  that carries an issuance nonce (`_mpp_nonce` in `opaque`, which `MPP.Plug` adds
  to every challenge it issues). `MPP.Verifier` passes that fact as
  `"challenge_nonce" => true`; a caller of `verify/2` that issues its own
  challenges creates them with `MPP.Challenge.create/2` and `nonce: true` and
  passes the same key. For `type="hash"`, also pass the challenge's non-empty
  `"challenge_id"` and `"realm"` in `method_details` to verify the attribution memo.

  ## Memo rules

  The charge draft's memo rules (draft-tempo-charge-00, mppx #1273):

    * `type="hash"` — the counted transfer must carry this challenge's
      attribution memo (`TransferWithMemo`). That memo is what ties a transfer
      the client broadcast to one challenge.
    * `type="transaction"` — both the payment call and the settled transfer
      must carry the challenge's attribution memo. For a challenge without
      a body digest, sponsorship or a recorded send for the same challenge
      makes the memo optional. Any attribution memo must match the challenge.

  Before sending a `type="transaction"` credential the server looks up the
  transaction's hash. One that is already included was not sent by this
  server and is rejected as a used hash, whatever its memo; a failed lookup
  stops the payment before the send. The exception is the server's own send
  whose outcome stayed open: it is recorded in the store under
  `mpp:charge:broadcast:<hash>` for the challenge that sent it, and a retry
  under that challenge settles by its receipt, as does a recorded hosted
  fee-payer fill. The same transaction presented for another challenge while
  that record exists is rejected as used. A definitive rejection of the send
  ends the record; when the store cannot remove it, the transaction's
  reservation stays held until it expires, so the record never settles it.
  A caller of `verify/2` without a `"challenge_id"` keeps no record. When
  the node answers the send
  with "already known", the transfer must carry this challenge's memo unless
  this challenge holds a record of an earlier send and has no body digest.

  ## Recurring subscriptions

  Routes configured with `intent: "subscription"` use the shared
  `MPP.Intents.Subscription` schema and delegate activation and renewal to
  `MPP.Methods.Tempo.Subscription`. Subscription configuration requires
  `"rpc_url"`, `"chain_id"`, and `"subscription_access_key_private_key"`.
  It accepts a `"subscription_store"` implementing `MPP.Subscription.Store`;
  the application-started `MPP.Subscription.ETSStore` is the single-node
  default. Subscription fee sponsorship supports the local fee-payer path,
  not `"fee_payer_url"`.

  ## Presenter Binding

  On the hash/transaction paths, dedup is keyed on the tx hash alone — nothing in the
  base protocol proves the credential *presenter* controls the wallet that broadcast
  the transfer, so a third party who observes a settled transfer can race its hash
  against their own fresh challenge (the residual documented in GHSA-34g7-vx6g-82mq).
  Setting `"require_presenter_binding" => true` closes that race: the presenter must
  include `"presenterSignature"`, an EIP-712 signature over the same `Proof` typed
  data the `type="proof"` path uses (domain `{name: "MPP", version: "3", chainId}`,
  struct `{account, challengeId, realm}` — see `MPP.Methods.Tempo.Proof`), signed by
  the transfer sender's wallet or one of its authorized access keys.

    * `type="hash"` — the credential's top-level `source` (a `did:pkh:eip155:` DID)
      is required and names the account; the signature must recover to it, and the
      matched transfer's `from` must equal it (or, when `"machine_token_enabled"`
      is set, equal a canonical MACH or machineUSD swapper while the transaction
      sender equals it).
    * `type="transaction"` — the account is the sender recovered from the signed
      transaction itself; a `source`, when present, must match it.

  When the flag is off (default) a supplied `"presenterSignature"` is still verified
  (an invalid one is rejected), so compliant clients can send it unconditionally.
  The requirement is advertised to clients as `"presenterBinding" => true` in the
  402 challenge's method details.

  This is a deliberate hardening extension beyond the reference SDKs: neither mpp-rs
  nor mppx binds the presenter on the hash path (both default the expected sender to
  the receipt's `from` — `refs/mpp-rs/src/protocol/methods/tempo/method.rs` `verify_hash`,
  `refs/mppx/src/tempo/server/Charge.ts` hash branch), which is why it is opt-in.

  ## Dependencies

  Requires the `onchain` and `onchain_tempo` packages for RPC calls, transfer log
  parsing, and 0x76 Tempo transaction handling.
  """

  use MPP.Method
  use Descripex, namespace: "/methods"

  alias MPP.DID
  alias MPP.Errors
  alias MPP.Hex
  alias MPP.Intents.Charge
  alias MPP.Intents.Subscription
  alias MPP.Methods.Shared
  alias MPP.Methods.Tempo.AccessKey
  alias MPP.Methods.Tempo.Broadcast
  alias MPP.Methods.Tempo.CredentialGrace
  alias MPP.Methods.Tempo.FeePayerPolicy
  alias MPP.Methods.Tempo.HostedFeePayer
  alias MPP.Methods.Tempo.MachineToken
  alias MPP.Methods.Tempo.Proof
  alias MPP.Methods.Tempo.SponsorBudget
  alias MPP.Methods.Tempo.SponsoredSimulation
  alias MPP.Methods.Tempo.Subscription, as: TempoSubscription
  alias MPP.Receipt
  alias MPP.Tempo.ConCacheStore
  alias MPP.Tempo.Store
  alias Onchain.Signature
  alias Onchain.Signer
  alias Onchain.Tempo.RPC
  alias Onchain.Tempo.Transaction
  alias Onchain.Tempo.Transfer

  require Logger

  @moderato_chain_id 42_431
  @swap_exact_amount_out_selector Onchain.Tempo.TIP20.swap_exact_amount_out_selector()
  @required_config_keys ~w(rpc_url)
  @attribution_memo_length 32
  @submission_modes ~w(pull push)
  @attribution_tag binary_part(Onchain.Hash.keccak("mpp"), 0, 4)
  @attribution_version 1
  @attribution_server_fingerprint_length 10
  @attribution_client_fingerprint_length 10
  @attribution_nonce_length 7
  @store_key_prefix "mpp:charge:"
  @hosted_fill_key_prefix "mpp:charge:hosted:"
  @broadcast_key_prefix "mpp:charge:broadcast:"
  @max_unix_seconds 253_402_300_799
  @default_confirmation_timeout_ms 30_000
  @default_receipt_poll_interval_ms 1_000
  @proof_store_key_prefix "mpp:proof:"
  @internal_payment_error_detail "An internal payment error occurred."
  @simulation_rejected_detail "Pre-broadcast simulation rejected the transaction"
  @sponsor_capacity_detail "Tempo sponsor capacity is temporarily unavailable"

  api(:method_name, "Return the payment method identifier for Tempo.")

  @impl MPP.Method
  @spec method_name() :: String.t()
  def method_name, do: "tempo"

  api(:credential_types, "Return the Tempo charge payload types: hash, transaction, and proof.")

  @impl MPP.Method
  @spec credential_types() :: [String.t()]
  def credential_types, do: ~w(hash transaction proof keyAuthorization)

  api(
    :validate_config!,
    "Validate Tempo method_config at init time. Raises on missing `rpc_url` or unavailable `onchain` / `onchain_tempo` dependencies.",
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
            "MPP.Methods.Tempo requires these keys in method_config: #{Enum.join(missing, ", ")}"
    end

    CredentialGrace.validate!(config)
    reject_static_memo!(config)
    validate_store!(config["store"])
    validate_fee_payer!(config)
    validate_fee_payer_req_options!(config["fee_payer_req_options"])
    validate_sponsor_budget!(config)
    validate_fee_payer_allowed_tokens!(config)
    validate_presenter_binding!(config["require_presenter_binding"])
    validate_machine_token!(config)
    validate_supported_modes!(config["supported_modes"], fee_payer_enabled?(config))
    validate_clock!(config["clock"])
    validate_positive_ms!(config, "confirmation_timeout_ms")
    validate_positive_ms!(config, "receipt_poll_interval_ms")
    if config["intent"] == "subscription", do: TempoSubscription.validate_config!(config)
    :ok
  end

  api(:default_currencies, "Ordered charge currencies for Tempo mainnet or Moderato.",
    params: [chain_id: [kind: :value, description: "Tempo mainnet (4217) or Moderato (42431) chain ID"]],
    returns: %{type: :list, description: "OUSD followed by USDC.e on mainnet or pathUSD on Moderato"}
  )

  @doc "Ordered charge currencies for Tempo mainnet or Moderato."
  @spec default_currencies(non_neg_integer()) :: [String.t()]
  def default_currencies(chain_id) do
    # Same account as docs.tempo.xyz/guide/ousd (printed lowercase). Challenges use
    # the EIP-55 form from viem `ousd(4217).address` / mppx `tokens.ousd` (#933).
    # USDC.e matches mppx `tokens.usdc`; pathUSD matches `tokens.pathUsd`.
    ousd = "0x20c0000000000000000000006a37DA5C996874BE"

    case chain_id do
      4217 -> [ousd, "0x20C000000000000000000000b9537d11c60E8b50"]
      42_431 -> [ousd, "0x20c0000000000000000000000000000000000000"]
      _ -> raise ArgumentError, "Tempo: explicit currency required for chain ID #{chain_id}"
    end
  end

  api(:verify, "Verify a Tempo credential by checking on-chain settlement.",
    params: [
      payload: [
        kind: :value,
        description: ~s{Credential payload map with `"type"` (`"hash"` or `"transaction"`) and corresponding proof field}
      ],
      charge: [
        kind: :value,
        description: "Charge intent struct with amount, currency, and method_details (including `rpc_url`)"
      ]
    ],
    returns: %{type: :tagged_tuple, description: "`{:ok, receipt}` on success, `{:error, error}` on failure"},
    errors: [:invalid_payload, :verification_failed, :sponsor_capacity_exhausted]
  )

  @impl MPP.Method
  @spec verify(map(), Charge.t() | Subscription.t()) :: {:ok, Receipt.t()} | {:error, Errors.t()}
  def verify(payload, charge) do
    with {:ok, receipt, _payer} <- verify_with_payer(payload, charge), do: {:ok, receipt}
  end

  api(
    :verify_with_payer,
    "Verify a Tempo payment credential and return `{:ok, receipt, payer}`.",
    params: [
      payload: [kind: :value, description: "Tempo credential payload map"],
      charge_or_subscription: [kind: :value, description: "`%Charge{}` or `%Subscription{}` intent struct"]
    ],
    returns: %{
      type: :tagged_tuple,
      description: "`{:ok, receipt, payer}` on success (payer address or nil), `{:error, %Errors{}}` on failure"
    }
  )

  @impl MPP.Method
  @spec verify_with_payer(map(), Charge.t() | Subscription.t()) ::
          {:ok, Receipt.t(), String.t() | nil} | {:error, Errors.t()}
  def verify_with_payer(%{"type" => "hash"} = payload, %Charge{} = charge) do
    config = charge.method_details || %{}

    with :ok <- require_challenge_nonce(config, "hash"),
         :ok <- require_hash_context(config),
         :ok <- reject_non_proof_for_zero_amount(charge, "hash"),
         :ok <- ensure_submission_mode_allowed(config, "hash"),
         :ok <- reject_hash_when_fee_payer(config) do
      verify_hash_credential(payload, charge, config)
    end
  end

  def verify_with_payer(%{"type" => "transaction"} = payload, %Charge{} = charge) do
    config = charge.method_details || %{}

    with :ok <- reject_non_proof_for_zero_amount(charge, "transaction"),
         :ok <- ensure_submission_mode_allowed(config, "transaction") do
      verify_transaction_credential(payload, charge, config)
    end
  end

  def verify_with_payer(%{"type" => "proof"} = payload, %Charge{} = charge) do
    config = charge.method_details || %{}
    store = Store.for_method(config["store"], "tempo")
    expected_chain_id = config["chain_id"] || @moderato_chain_id

    with :ok <- require_challenge_nonce(config, "proof"),
         :ok <- require_zero_amount(charge),
         {:ok, signature} <- extract_proof_signature(payload),
         {:ok, source} <- require_proof_source(config["credential_source"]),
         {:ok, parsed} <- parse_proof_source(source, expected_chain_id),
         :ok <- verify_proof_signature(parsed, config, signature),
         :ok <- commit_proof_used(store, config) do
      reference = config["challenge_id"] || "proof"
      {:ok, Receipt.new(method: "tempo", reference: reference, external_id: charge.external_id), parsed.address}
    end
  end

  def verify_with_payer(payload, %Subscription{} = subscription),
    do: TempoSubscription.verify_with_payer(payload, subscription)

  def verify_with_payer(_payload, %Charge{}) do
    {:error,
     Errors.new(:invalid_payload, ~s(Missing or invalid 'type' field — expected "hash", "transaction", or "proof"))}
  end

  defp verify_hash_credential(payload, charge, config) do
    store = Store.for_method(config["store"], "tempo")
    expected_chain_id = config["chain_id"] || @moderato_chain_id

    with {:ok, expiry} <- CredentialGrace.presentation_expiry(config),
         {:ok, source} <- parse_hash_credential_source(config["credential_source"], expected_chain_id),
         {:ok, hash} <- Shared.extract_hash(payload),
         :ok <- check_hash_unused(store, hash, config),
         :ok <- verify_hash_presenter_binding(payload, source, expected_chain_id, config),
         {:ok, rpc_url} <- Shared.require_config(config, "rpc_url", "Tempo"),
         {:ok, receipt} <- rpc_fetch_receipt(hash, rpc_url, rpc_options(config)),
         :ok <- Shared.check_receipt_status(receipt),
         {:ok, sender_policy} <- hash_sender_policy(hash, rpc_url, config),
         {:ok, transfer, counted} <- find_matching_transfer(receipt, charge, source, sender_policy, :hash),
         :ok <- CredentialGrace.check_settlement(config, receipt, expiry),
         :ok <- commit_hash_used(store, hash, config) do
      {:ok,
       Receipt.new(
         method: "tempo",
         reference: hash,
         external_id: charge.external_id,
         funding_currency: hash_funding_currency(hash, transfer, charge, config, sender_policy, source)
       ), hash_payer(counted, sender_policy)}
    end
  end

  # A relayer can submit a transfer for another account. Only canonical
  # settlement contracts debit the transaction sender on the payer's behalf.
  defp hash_payer(transfers, policy) do
    case transfers |> Enum.map(&transfer_payer(&1, policy)) |> Enum.uniq() do
      [payer] -> payer
      _ambiguous -> nil
    end
  end

  defp transfer_payer(transfer, %{settlement_senders: senders, transaction_sender: sender}) do
    if settlement_sender?(transfer.from, senders), do: String.downcase(sender), else: String.downcase(transfer.from)
  end

  defp transfer_payer(transfer, nil), do: String.downcase(transfer.from)

  defp hash_funding_currency(hash, transfer, charge, config, %{settlement_senders: senders}, sender) do
    if settlement_sender?(transfer.from, senders) do
      MachineToken.funding_token(config["chain_id"] || @moderato_chain_id, transfer.from)
    else
      hash_direct_funding_currency(hash, charge, config, sender)
    end
  end

  defp hash_funding_currency(hash, _transfer, charge, config, nil, sender) do
    hash_direct_funding_currency(hash, charge, config, sender)
  end

  # mppx `Charge.ts` sets hash `fundingCurrency` only for a direct payment of the
  # charge currency (one Tempo call, or a legacy `to`) whose transaction sender is
  # the payer. Extra calls omit the field. With no credential source, the receipt
  # sender is the transaction sender; `RPC.fetch_receipt/3` drops `from`, so that
  # check is the source binding below.
  defp hash_direct_funding_currency(hash, charge, config, sender) do
    case rpc_json_request("eth_getTransactionByHash", [hash], config["rpc_url"], rpc_options(config)) do
      {:ok, %{"from" => from} = tx} when is_binary(from) ->
        if funding_sender_matches?(from, sender), do: direct_route_funding_currency(tx, charge)

      _ ->
        nil
    end
  end

  defp funding_sender_matches?(_from, nil), do: true
  defp funding_sender_matches?(from, sender), do: Onchain.Address.equal?(from, sender)

  defp direct_route_funding_currency(%{"calls" => [%{"to" => token}]}, charge) when is_binary(token) do
    if Onchain.Address.equal?(token, charge.currency), do: charge.currency
  end

  defp direct_route_funding_currency(%{"calls" => calls}, _charge) when is_list(calls), do: nil

  defp direct_route_funding_currency(%{"to" => token}, charge) when is_binary(token) do
    if Onchain.Address.equal?(token, charge.currency), do: charge.currency
  end

  defp direct_route_funding_currency(_tx, _charge), do: nil

  defp transaction_funding_currency(_tx, %{machine_token?: true, settlement_sender: sender}, _charge, config) do
    MachineToken.funding_token(config["chain_id"] || @moderato_chain_id, sender)
  end

  defp transaction_funding_currency(%Transaction{calls: [_call]}, _payment, charge, _config), do: charge.currency
  defp transaction_funding_currency(_tx, _payment, _charge, _config), do: nil

  defp verify_transaction_credential(payload, charge, config) do
    store = Store.for_method(config["store"], "tempo")
    expected_chain_id = config["chain_id"] || @moderato_chain_id
    wait? = config["wait_for_confirmation"] != false

    result =
      with {:ok, signature} <- extract_signature(payload),
           {:ok, tx} <- Transaction.deserialize(signature),
           {:ok, tx, _hash} <- canonicalize_transaction(tx),
           :ok <- verify_chain_id(tx, expected_chain_id),
           :ok <- verify_transaction_presenter_binding(payload, tx, expected_chain_id, config),
           {:ok, payment} <- find_transaction_payment(tx, charge, config),
           :ok <- maybe_validate_call_scope(tx, charge, config, payment),
           {:continue, recorded_hash} <- recover_recorded_fill(tx, payment, charge, config, store),
           {:ok, budget} <- maybe_reserve_sponsor_budget(tx, config, expected_chain_id, recorded_hash) do
        verify_transaction_after_budget(tx, payment, charge, config, store, wait?, budget)
      end

    case result do
      {:error, %Errors{} = error} -> {:error, error}
      {:error, reason} when is_binary(reason) -> {:error, Errors.new(:verification_failed, reason)}
      other -> other
    end
  end

  api(
    :challenge_method_details,
    "Return Tempo-specific fields (`chainId`, `feePayer`, `machineTokenEnabled`, `presenterBinding`, `supportedModes`) for the 402 challenge.",
    params: [
      charge: [
        kind: :value,
        description:
          "Charge struct with method_details containing `chain_id`, `fee_payer`, and optionally `supported_modes`"
      ]
    ],
    returns: %{
      type: :map,
      description:
        "Map with `chainId` (default 42431), `feePayer` (default false), `machineTokenEnabled` (present and `true` only when enabled), `presenterBinding` (present and `true` only when required), and `supportedModes` (present only when configured). Never includes `memo`."
    }
  )

  @impl MPP.Method
  @spec challenge_method_details(Charge.t()) :: map()
  def challenge_method_details(%Charge{} = charge) do
    config = charge.method_details || %{}
    reject_machine_token_currency!(charge.currency, config["chain_id"] || @moderato_chain_id)

    details = %{
      "chainId" => config["chain_id"] || @moderato_chain_id,
      "feePayer" => fee_payer_enabled?(config)
    }

    details =
      case config["supported_modes"] do
        nil -> details
        modes -> Map.put(details, "supportedModes", modes)
      end

    details =
      if machine_token_enabled?(config) do
        Map.put(details, "machineTokenEnabled", true)
      else
        details
      end

    if presenter_binding_required?(config) do
      Map.put(details, "presenterBinding", true)
    else
      details
    end
  end

  @impl MPP.Method
  @spec challenge_method_details(Subscription.t()) :: map()
  def challenge_method_details(%Subscription{} = subscription),
    do: TempoSubscription.challenge_method_details(subscription)

  api(
    :validate_challenge_ttl!,
    "Refuse at init a sponsored pull charge endpoint whose challenge TTL leaves under 15 seconds of validity.",
    params: [
      intent: [kind: :value, description: "Charge or subscription intent with the endpoint's method config"],
      expires_in: [kind: :value, description: "Endpoint challenge TTL in seconds (`MPP.Plug` `:expires_in`)"]
    ],
    returns: %{type: :atom, description: "`:ok`; raises `ArgumentError` when the TTL is too short for sponsorship"}
  )

  @impl MPP.Method
  @spec validate_challenge_ttl!(MPP.Method.intent(), pos_integer()) :: :ok
  def validate_challenge_ttl!(%Charge{} = charge, expires_in),
    do: reject_short_sponsored_expiry!(charge, charge.method_details || %{}, expires_in)

  def validate_challenge_ttl!(_intent, _expires_in), do: :ok

  # --- Private helpers ---

  # Validates the store config. `nil`/absent resolves to the default store (replay
  # protection on by default); `false` is an explicit opt-out. A configured store
  # MUST implement the atomic check_and_mark/2 — a non-atomic get/put store is
  # rejected here rather than silently degrading to a racy fallback (GHSA-w8j7-7qc3-5f24).
  defp validate_store!(nil), do: :ok
  defp validate_store!(false), do: :ok

  defp validate_store!({ConCacheStore, opts}) do
    if !Keyword.keyword?(opts) do
      raise ArgumentError,
            "MPP.Methods.Tempo :store opts for {MPP.Tempo.ConCacheStore, opts} must be a keyword list; got: #{inspect(opts)}"
    end

    validate_store!(ConCacheStore)
  end

  defp validate_store!(ConCacheStore), do: :ok

  defp validate_store!({store, _opts}) do
    raise ArgumentError,
          "MPP.Methods.Tempo :store tuple form is only supported for {MPP.Tempo.ConCacheStore, opts}; got: #{inspect(store)}"
  end

  defp validate_store!(store) do
    if !Store.dedup_capable?(store) do
      raise ArgumentError,
            "MPP.Methods.Tempo :store must be a module implementing MPP.Tempo.Store " <>
              "(get/1, put/2, check_and_mark/2 — atomic single-use is required; use `store: false` to disable dedup)"
    end

    :ok
  end

  # --- Fee payer helpers ---

  # mppx #904 / mpp-rs #421: a configured static value is never this
  # challenge's attribution memo, so it is rejected rather than advertised or
  # used as a verification bypass. `nil` is not a memo.
  defp reject_static_memo!(%{"memo" => memo}) when not is_nil(memo) do
    raise ArgumentError,
          "MPP.Methods.Tempo: the static \"memo\" option was removed. " <>
            "A hash credential is bound by the challenge's attribution memo, which needs no configuration. " <>
            "Omit \"memo\" from method_config."
  end

  defp reject_static_memo!(_config), do: :ok

  defp validate_fee_payer!(%{"fee_payer_url" => url} = config) when is_binary(url) do
    if config["fee_payer_private_key"] || config["fee_token"] do
      raise ArgumentError,
            "MPP.Methods.Tempo fee_payer_url cannot be combined with fee_payer_private_key or fee_token"
    end

    if !valid_fee_payer_url?(url) do
      raise ArgumentError,
            "MPP.Methods.Tempo fee_payer_url must be an http or https URL"
    end

    :ok
  end

  # Validates fee payer config at init time. When fee_payer is enabled locally,
  # requires fee_payer_private_key (32-byte hex) and fee_token (20-byte hex address).
  defp validate_fee_payer!(%{"fee_payer" => true} = config) do
    key = config["fee_payer_private_key"]
    token = config["fee_token"]

    if !is_binary(key) or byte_size(Hex.strip_0x(key)) != 64 or !Hex.hex_string?(Hex.strip_0x(key)) do
      raise ArgumentError,
            "MPP.Methods.Tempo fee_payer requires \"fee_payer_private_key\" (32-byte hex string) in method_config"
    end

    if !is_binary(token) or byte_size(Hex.strip_0x(token)) != 40 or !Hex.hex_string?(Hex.strip_0x(token)) do
      raise ArgumentError,
            "MPP.Methods.Tempo fee_payer requires \"fee_token\" (20-byte hex address) in method_config"
    end

    :ok
  end

  defp validate_fee_payer!(_config), do: :ok

  defp validate_fee_payer_req_options!(nil), do: :ok

  # The rejected value is not echoed: it may hold the sponsor's auth headers.
  defp validate_fee_payer_req_options!(opts) do
    if !Keyword.keyword?(opts) do
      raise ArgumentError,
            "MPP.Methods.Tempo fee_payer_req_options must be a keyword list of Req options"
    end

    :ok
  end

  defp validate_sponsor_budget!(config) do
    if fee_payer_enabled?(config) do
      validate_explicit_sponsor_store!(config)
      validate_sponsor_budget_limits!(config)
      validate_sponsor_identity!(config)
    else
      :ok
    end
  end

  defp validate_explicit_sponsor_store!(config) do
    case Map.fetch(config, "store") do
      {:ok, store_config} when not is_nil(store_config) and store_config != false ->
        store = Store.resolve(store_config)

        if !Store.update_capable?(store) do
          raise ArgumentError,
                "MPP.Methods.Tempo sponsorship requires an explicitly selected atomic store implementing update/3"
        end

      _other ->
        raise ArgumentError,
              "MPP.Methods.Tempo sponsorship requires an explicit store; select MPP.Tempo.ConCacheStore for one node or a shared atomic backend for multiple nodes"
    end
  end

  defp validate_sponsor_budget_limits!(config) do
    overrides = config["fee_payer_policy"]

    if !is_nil(overrides) and !is_map(overrides) do
      raise ArgumentError, "MPP.Methods.Tempo fee_payer_policy must be a map"
    end

    overrides = overrides || %{}

    Enum.each(~w(max_in_flight_total_fee max_in_flight_reservations), fn key ->
      if Map.has_key?(overrides, key) and !(is_integer(overrides[key]) and overrides[key] > 0) do
        raise ArgumentError, "MPP.Methods.Tempo fee_payer_policy #{key} must be a positive integer"
      end
    end)

    validate_validity_window!(overrides)

    chain_id = config["chain_id"] || @moderato_chain_id
    policy = FeePayerPolicy.resolve(chain_id, overrides)

    if policy.max_total_fee > policy.max_in_flight_total_fee do
      raise ArgumentError,
            "MPP.Methods.Tempo max_in_flight_total_fee must be greater than or equal to max_total_fee"
    end
  end

  defp validate_validity_window!(%{"max_validity_window_seconds" => window}) do
    min_window = FeePayerPolicy.min_remaining_validity_seconds()

    if !(is_integer(window) and window >= min_window) do
      raise ArgumentError,
            "MPP.Methods.Tempo fee_payer_policy max_validity_window_seconds must be an integer of at least #{min_window}"
    end
  end

  defp validate_validity_window!(_overrides), do: :ok

  defp validate_sponsor_identity!(%{"fee_payer_url" => url} = config) when is_binary(url) do
    case normalize_sponsor_id(config["sponsor_budget_id"]) do
      {:ok, _sponsor_id} ->
        :ok

      {:error, _reason} ->
        raise ArgumentError, "MPP.Methods.Tempo hosted sponsorship requires a non-empty sponsor_budget_id"
    end
  end

  defp validate_sponsor_identity!(%{"fee_payer" => true} = config) do
    case local_sponsor_id(config) do
      {:ok, _sponsor_id} -> :ok
      {:error, _reason} -> raise ArgumentError, "MPP.Methods.Tempo could not derive the local sponsor identity"
    end
  end

  defp validate_sponsor_identity!(_config), do: :ok

  defp validate_fee_payer_allowed_tokens!(config) do
    if fee_payer_enabled?(config) do
      validate_fee_payer_allowed_tokens_list!(config["fee_payer_allowed_fee_tokens"])
    else
      :ok
    end
  end

  defp validate_fee_payer_allowed_tokens_list!(nil), do: :ok

  defp validate_fee_payer_allowed_tokens_list!(tokens) when is_list(tokens) do
    if Enum.all?(tokens, &valid_fee_token_address?/1) do
      :ok
    else
      raise ArgumentError,
            "MPP.Methods.Tempo fee_payer_allowed_fee_tokens must be a list of 20-byte hex addresses"
    end
  end

  defp validate_fee_payer_allowed_tokens_list!(_tokens) do
    raise ArgumentError,
          "MPP.Methods.Tempo fee_payer_allowed_fee_tokens must be a list of hex addresses"
  end

  defp valid_fee_token_address?(token) when is_binary(token) do
    hex = Hex.strip_0x(token)
    byte_size(hex) == 40 and Hex.hex_string?(hex)
  end

  defp valid_fee_token_address?(_), do: false

  # `type="hash"` is push mode and `type="transaction"` is pull mode.
  # `methodDetails.supportedModes` (or method_config `"supported_modes"`), when
  # present, lists the allowed modes. Proof credentials are exempt: zero-amount
  # charges have no submission mode (refs/mpp-rs #455; draft-tempo-charge-00).
  defp ensure_submission_mode_allowed(config, type) do
    {mode, kind} = submission_mode(type)

    case advertised_supported_modes(config) do
      nil ->
        :ok

      modes ->
        if is_list(modes) and mode in modes do
          :ok
        else
          {:error, Errors.new(:verification_failed, "#{kind} credentials are not supported for this challenge.")}
        end
    end
  end

  # Hash and proof credentials are accepted only for a challenge that carries an
  # issuance nonce (refs/mppx/src/tempo/server/Charge.ts:577). `MPP.Verifier` reports
  # whether the verified challenge has one; anything but `true` is refused.
  defp require_challenge_nonce(%{"challenge_nonce" => true}, _type), do: :ok

  defp require_challenge_nonce(_config, type) do
    {:error, Errors.new(:invalid_challenge, "#{type} credentials need a challenge with a nonce")}
  end

  defp require_hash_context(%{"challenge_id" => id, "realm" => realm})
       when is_binary(id) and id != "" and is_binary(realm) and realm != "", do: :ok

  defp require_hash_context(_config) do
    {:error, Errors.new(:invalid_challenge, "hash credentials need a challenge_id and realm")}
  end

  defp submission_mode("hash"), do: {"push", "Hash"}
  defp submission_mode("transaction"), do: {"pull", "Transaction"}

  defp advertised_supported_modes(%{"supported_modes" => modes}) when not is_nil(modes), do: modes
  defp advertised_supported_modes(%{"supportedModes" => modes}) when not is_nil(modes), do: modes
  defp advertised_supported_modes(_config), do: nil

  # Issuance floor (refs/mppx/src/tempo/server/Charge.ts:559-573,
  # refs/mpp-rs/src/protocol/methods/tempo/mod.rs:213-253): a sponsored pull
  # charge whose challenge expires sooner than the co-signer's remaining-validity
  # floor is unpayable. `expires_in` is the endpoint TTL `MPP.Plug` stamps every
  # challenge with, so it is the exact remaining lifetime at issuance.
  # Zero-amount proofs and push-only routes never use the fee payer.
  defp reject_short_sponsored_expiry!(%Charge{amount: amount}, config, expires_in) do
    floor = FeePayerPolicy.min_remaining_validity_seconds()
    modes = advertised_supported_modes(config)

    if fee_payer_enabled?(config) and positive_amount?(amount) and (is_nil(modes) or "pull" in modes) and
         is_integer(expires_in) and expires_in < floor do
      raise ArgumentError,
            "MPP.Methods.Tempo fee-sponsored charge challenges must expire at least #{floor} seconds " <>
              "after issuance (expires_in #{expires_in})"
    end

    :ok
  end

  defp positive_amount?(amount) when is_binary(amount) do
    match?({value, ""} when value > 0, Integer.parse(amount))
  end

  defp positive_amount?(_amount), do: false

  defp validate_clock!(nil), do: :ok
  defp validate_clock!(clock) when is_function(clock, 0), do: :ok

  defp validate_clock!(_clock) do
    raise ArgumentError, "MPP.Methods.Tempo clock must be a zero-arity function returning unix milliseconds"
  end

  defp validate_positive_ms!(config, key) do
    case config[key] do
      nil -> :ok
      ms when is_integer(ms) and ms > 0 -> :ok
      other -> raise ArgumentError, "MPP.Methods.Tempo #{key} must be a positive integer, got: #{inspect(other)}"
    end
  end

  defp validate_supported_modes!(nil, _sponsored), do: :ok

  defp validate_supported_modes!(modes, sponsored) when is_list(modes) do
    cond do
      modes == [] or Enum.any?(modes, &(&1 not in @submission_modes)) ->
        raise ArgumentError, ~s{MPP.Methods.Tempo "supported_modes" must be a non-empty list of "pull" and/or "push"}

      sponsored and "pull" not in modes ->
        raise ArgumentError, ~s{MPP.Methods.Tempo fee-sponsored routes require "pull" in "supported_modes"}

      true ->
        :ok
    end
  end

  defp validate_supported_modes!(other, _sponsored) do
    raise ArgumentError,
          ~s{MPP.Methods.Tempo "supported_modes" must be a non-empty list of "pull" and/or "push", got: #{inspect(other)}}
  end

  defp reject_hash_when_fee_payer(config) do
    if fee_payer_enabled?(config) do
      {:error, Errors.new(:invalid_payload, ~s(type="hash" is not allowed when feePayer is true))}
    else
      :ok
    end
  end

  defp fee_payer_enabled?(%{"fee_payer_url" => url}) when is_binary(url), do: true
  defp fee_payer_enabled?(%{"fee_payer" => true}), do: true
  defp fee_payer_enabled?(_), do: false

  defp valid_fee_payer_url?(url) do
    uri = URI.parse(url)
    uri.scheme in ["http", "https"] and is_binary(uri.host) and uri.host != ""
  end

  defp reject_non_proof_for_zero_amount(_charge, "proof"), do: :ok

  defp reject_non_proof_for_zero_amount(%Charge{amount: amount}, _type) do
    case Shared.parse_charge_amount(amount) do
      {:ok, 0} -> {:error, Errors.new(:verification_failed, "Zero-amount challenges require a proof credential")}
      _ -> :ok
    end
  end

  defp require_zero_amount(%Charge{amount: amount}) do
    case Shared.parse_charge_amount(amount) do
      {:ok, 0} -> :ok
      _ -> {:error, Errors.new(:verification_failed, "Proof credentials are only valid for zero-amount challenges")}
    end
  end

  defp extract_proof_signature(%{"signature" => sig}) when is_binary(sig) and byte_size(sig) > 0 do
    {:ok, sig}
  end

  defp extract_proof_signature(_) do
    {:error, Errors.new(:invalid_payload, "Missing or invalid 'signature' field in proof credential")}
  end

  defp require_proof_source(nil) do
    {:error, Errors.new(:invalid_payload, "Proof credential must include a source")}
  end

  defp require_proof_source(source) when is_binary(source), do: {:ok, source}

  defp require_proof_source(_) do
    {:error, Errors.new(:invalid_payload, "Proof credential must include a source")}
  end

  defp parse_proof_source(source, expected_chain_id) do
    with {:ok, %{chain_id: chain_id, address: address}} <- DID.parse_evm_did(source),
         true <- chain_id == expected_chain_id do
      {:ok, %{chain_id: chain_id, address: address}}
    else
      _ -> {:error, Errors.new(:invalid_payload, "Proof credential source is invalid")}
    end
  end

  defp verify_proof_signature(%{address: address, chain_id: chain_id}, config, signature) do
    with {:ok, params} <- proof_params(address, chain_id, config),
         {:ok, rpc_url} <- Shared.require_config(config, "rpc_url", "Tempo"),
         opts = Keyword.put(rpc_options(config), :rpc_url, rpc_url),
         :ok <- Proof.verify_credential(params, signature, opts) do
      :ok
    else
      {:error, %Errors{}} = error ->
        error

      {:error, "unsupported proof signature type: WebAuthn" = detail} ->
        {:error, Errors.new(:verification_failed, detail)}

      _ ->
        {:error, Errors.new(:verification_failed, "Proof signature does not match source")}
    end
  end

  defp proof_params(account, chain_id, %{"challenge_id" => id, "realm" => realm}) when is_binary(id) and is_binary(realm),
    do: {:ok, %{account: account, chain_id: chain_id, challenge_id: id, realm: realm}}

  defp proof_params(_account, _chain_id, _config),
    do: {:error, Errors.new(:verification_failed, "Proof verification missing challenge binding")}

  defp verify_proof_access_key_authorization(proof_params, config, signature, source_address, mismatch_detail) do
    with {:ok, rpc_url} <- Shared.require_config(config, "rpc_url", "Tempo"),
         rpc_opts = Keyword.merge([rpc_url: rpc_url], rpc_options(config)),
         {:ok, %{address: access_key, key_type: key_type}} <-
           Proof.recover_authorized_proof_key(proof_params, signature, source_address),
         {:ok, ^key_type} <- AccessKey.fetch_active(source_address, access_key, rpc_opts) do
      :ok
    else
      {:error, "unsupported proof signature type: WebAuthn" = detail} ->
        {:error, Errors.new(:verification_failed, detail)}

      _ ->
        {:error, Errors.new(:verification_failed, mismatch_detail)}
    end
  end

  # --- Presenter binding helpers (hash/transaction paths) ---
  #
  # Deliberate hardening divergence, opt-in via "require_presenter_binding": neither
  # reference SDK binds the credential presenter to the transfer sender on the hash
  # path — both default the expected sender to the receipt's `from` with no presenter
  # proof (refs/mpp-rs/src/protocol/methods/tempo/method.rs verify_hash, expected_sender
  # fallback; refs/mppx/src/tempo/server/Charge.ts hash branch, `source?.address ??
  # receipt.from`). The signature envelope reuses the proof path's EIP-712 typed data
  # (MPP domain v3 {account, challengeId, realm}, refs/mppx/src/tempo/internal/proof.ts),
  # so no new wire format is introduced and existing proof-capable clients can satisfy
  # the requirement. challengeId inside the signed digest makes a captured presenter
  # signature useless against any other challenge.

  defp presenter_binding_required?(config), do: config["require_presenter_binding"] == true

  defp validate_presenter_binding!(nil), do: :ok
  defp validate_presenter_binding!(flag) when is_boolean(flag), do: :ok

  defp validate_presenter_binding!(other) do
    raise ArgumentError,
          ~s{MPP.Methods.Tempo "require_presenter_binding" must be a boolean, got: #{inspect(other)}}
  end

  defp machine_token_enabled?(%{"machine_token_enabled" => true}), do: true
  defp machine_token_enabled?(_config), do: false

  defp reject_machine_token_currency!(currency, chain_id) do
    if MachineToken.machine_token?(chain_id, currency) do
      raise ArgumentError,
            "Machine tokens cannot be advertised as charge currency; configure the settlement currency with machine_token_enabled: true"
    end
  end

  defp validate_machine_token!(config) do
    chain_id = config["chain_id"] || @moderato_chain_id

    reject_machine_token_currency!(config["currency"], chain_id)

    case config["machine_token_enabled"] do
      nil ->
        :ok

      false ->
        :ok

      true ->
        chain_id = config["chain_id"] || @moderato_chain_id

        if MachineToken.supported?(chain_id) do
          :ok
        else
          raise ArgumentError, "MPP.Methods.Tempo machine tokens are not supported on chain ID #{chain_id}"
        end

      other ->
        raise ArgumentError,
              ~s{MPP.Methods.Tempo "machine_token_enabled" must be a boolean, got: #{inspect(other)}}
    end
  end

  # Hash path: the account being proven is named by the credential's top-level
  # `source` DID; the matched transfer's `from` is then enforced against the same
  # address by transfer_sender_allowed?/3 (source is guaranteed non-nil here when
  # the binding verifies). When machine tokens are enabled, `from` may be the
  # canonical swapper if the transaction sender equals that source.
  defp verify_hash_presenter_binding(payload, source, expected_chain_id, config) do
    case {payload["presenterSignature"], presenter_binding_required?(config)} do
      {nil, false} ->
        :ok

      {nil, true} ->
        {:error, missing_presenter_signature_error()}

      {sig, _required?} when is_binary(sig) and byte_size(sig) > 0 ->
        if is_binary(source) do
          verify_presenter_signature(source, expected_chain_id, config, sig)
        else
          {:error,
           Errors.new(
             :invalid_payload,
             "'presenterSignature' requires a credential source (did:pkh) naming the transfer sender"
           )}
        end

      {_other, _required?} ->
        {:error, Errors.new(:invalid_payload, "Missing or invalid 'presenterSignature' field in credential payload")}
    end
  end

  # Transaction path: the account is the sender recovered from the signed 0x76
  # transaction itself; a credential `source`, when present, must name it on
  # every transaction credential, before any co-sign or broadcast (mpp-rs #477).
  defp verify_transaction_presenter_binding(payload, tx, expected_chain_id, config) do
    case {payload["presenterSignature"], presenter_binding_required?(config)} do
      {nil, false} ->
        check_transaction_source(tx, config["credential_source"], expected_chain_id)

      {nil, true} ->
        {:error, missing_presenter_signature_error()}

      {sig, _required?} when is_binary(sig) and byte_size(sig) > 0 ->
        with {:ok, sender} <- recover_transaction_sender(tx),
             :ok <- check_source_matches_sender(config["credential_source"], sender, expected_chain_id) do
          verify_presenter_signature(sender, expected_chain_id, config, sig)
        end

      {_other, _required?} ->
        {:error, Errors.new(:invalid_payload, "Missing or invalid 'presenterSignature' field in credential payload")}
    end
  end

  defp missing_presenter_signature_error do
    Errors.new(
      :invalid_payload,
      "Presenter binding is required — credential payload must include 'presenterSignature'"
    )
  end

  defp verify_presenter_signature(account, chain_id, config, signature) do
    with {:ok, params} <- proof_params(account, chain_id, config) do
      case Proof.verify_signature(params, signature, account) do
        :ok ->
          :ok

        {:error, _} ->
          verify_proof_access_key_authorization(
            params,
            config,
            signature,
            account,
            "Presenter signature does not match the transfer sender"
          )
      end
    end
  end

  # Sender recovery alone cannot establish a keychain root's authorization.
  defp transaction_payer(%Transaction{signature: {:keychain, _, _, _}}, false), do: nil

  defp transaction_payer(tx, _confirmed?) do
    case recover_transaction_sender(tx) do
      {:ok, sender} -> sender
      {:error, _} -> nil
    end
  end

  defp recover_transaction_sender(tx) do
    case Transaction.sender(tx) do
      {:ok, <<_::binary-size(20)>> = addr} ->
        {:ok, "0x" <> Base.encode16(addr, case: :lower)}

      {:error, _reason} ->
        {:error, Errors.new(:verification_failed, "Could not recover the transaction sender")}
    end
  end

  defp check_transaction_source(_tx, nil, _expected_chain_id), do: :ok

  defp check_transaction_source(tx, source, expected_chain_id) do
    with {:ok, sender} <- recover_transaction_sender(tx) do
      check_source_matches_sender(source, sender, expected_chain_id)
    end
  end

  defp check_source_matches_sender(nil, _sender, _expected_chain_id), do: :ok

  defp check_source_matches_sender(source, sender, expected_chain_id) do
    case parse_hash_credential_source(source, expected_chain_id) do
      {:ok, address} when is_binary(address) ->
        if Onchain.Address.equal?(address, sender) do
          :ok
        else
          {:error, Errors.new(:verification_failed, "Credential source does not match the transaction sender")}
        end

      {:error, %Errors{}} = error ->
        error
    end
  end

  defp commit_proof_used(nil, _config), do: :ok

  defp commit_proof_used(store, %{"challenge_id" => challenge_id} = config) when is_binary(challenge_id) do
    claim_atomic(store, @proof_store_key_prefix <> challenge_id, System.system_time(:millisecond), config)
  end

  defp commit_proof_used(_store, _config), do: :ok

  defp check_fee_token_allowed(config, _token) do
    chain_id = config["chain_id"] || @moderato_chain_id
    check_returned_fee_token_allowed(config, config["fee_token"], chain_id)
  end

  defp check_returned_fee_token_allowed(config, fee_token_hex, chain_id) do
    overrides = config["fee_payer_allowed_fee_tokens"]

    if FeePayerPolicy.fee_token_allowed?(chain_id, fee_token_hex, overrides) do
      :ok
    else
      {:error, "Fee-sponsored transaction feeToken is not allowed"}
    end
  end

  defp fee_token_hex(%Transaction{fee_token: fee_token}) do
    case fee_token do
      <<token::binary-size(20)>> ->
        {:ok, "0x" <> Base.encode16(token, case: :lower)}

      _ ->
        {:error, "hosted fee payer did not return a feeToken"}
    end
  end

  # Validates call scope when fee_payer is enabled.
  # Machine-token `[approve, swapTo]` is an allowed sponsored route (mpp-rs
  # `validate_transaction_transfers_with_machine_token` skips DEX call-scope when
  # the canonical route matches). No-op when fee_payer is falsy.
  defp maybe_validate_call_scope(_tx, _charge, _config, %{machine_token?: true}), do: :ok

  defp maybe_validate_call_scope(tx, charge, config, _payment) do
    if fee_payer_enabled?(config) do
      with :ok <- Transaction.validate_call_scope(tx) do
        validate_swap_prefix(tx.calls, charge)
      end
    else
      :ok
    end
  end

  # The transfer already matches the full charge. The sponsored swap may buy
  # just the missing balance, with approval limited to the swap's maxAmountIn.
  defp validate_swap_prefix(
         [
           %{to: approve_target, input: <<_::binary-size(4), _spender::binary-size(32), approve_amount::unsigned-256>>},
           %{
             input:
               <<@swap_exact_amount_out_selector::binary, 0::96, token_in::binary-size(20), 0::96,
                 token_out::binary-size(20), amount_out::unsigned-256, max_amount_in::unsigned-256>>
           },
           _transfer
         ],
         charge
       ) do
    cond do
      not Onchain.Address.equal?(approve_target, token_in) ->
        {:error, "Fee-sponsored approve target does not match the swap tokenIn"}

      approve_amount != max_amount_in ->
        {:error, "Fee-sponsored approve amount does not match the swap max input"}

      not Onchain.Address.equal?(token_out, charge.currency) ->
        {:error, "Fee-sponsored swap output token is not the payment currency"}

      match?({:ok, amount} when amount_out > 0 and amount_out <= amount, Shared.parse_charge_amount(charge.amount)) ->
        :ok

      true ->
        {:error, "Fee-sponsored swap output must be positive and at most the payment amount"}
    end
  end

  defp validate_swap_prefix(
         [_approve, %{input: <<@swap_exact_amount_out_selector::binary, _::binary>>}, _transfer],
         _charge
       ), do: {:error, "Fee-sponsored swap calldata is malformed"}

  defp validate_swap_prefix(_calls, _charge), do: :ok

  defp find_transaction_payment(tx, charge, config) do
    case maybe_match_machine_token_route(tx, charge, config) do
      {:ok, _route} = ok -> ok
      :error -> find_tip20_payment_call(tx, charge)
    end
  end

  defp maybe_match_machine_token_route(tx, charge, config) do
    if machine_token_enabled?(config) do
      match_machine_token_route(tx, charge, config)
    else
      :error
    end
  end

  defp match_machine_token_route(tx, charge, config) do
    chain_id = config["chain_id"] || @moderato_chain_id

    case MachineToken.match_route(tx.calls, chain_id, charge.currency, charge.amount, charge.recipient, nil) do
      {:ok, route} -> {:ok, Map.put(route, :machine_token?, true)}
      :error -> :error
    end
  end

  defp find_tip20_payment_call(tx, charge) do
    Transaction.find_payment_call(tx, charge.currency,
      amount: charge.amount,
      recipient: charge.recipient
    )
  end

  defp maybe_reserve_sponsor_budget(tx, config, chain_id, recorded_hash) do
    if fee_payer_enabled?(config) do
      policy = FeePayerPolicy.resolve(chain_id, config["fee_payer_policy"])

      with {:ok, measurement} <- FeePayerPolicy.measure(tx, policy, FeePayerPolicy.ceil_now(config["clock"])),
           {:ok, store} <- sponsor_store(config),
           {:ok, sponsor_id} <- sponsor_identity(config),
           :none <- adopt_sponsor_budget(store, chain_id, sponsor_id, recorded_hash) do
        reserve_sponsor_budget(store, config, chain_id, sponsor_id, policy, measurement)
      else
        {:ok, _budget} = adopted -> adopted
        {:error, reason} when is_binary(reason) -> {:error, reason}
        {:error, _reason} -> {:error, Errors.new(:internal_payment_error, @internal_payment_error_detail)}
      end
    else
      {:ok, nil}
    end
  end

  defp adopt_sponsor_budget(_store, _chain_id, _sponsor_id, nil), do: :none

  defp adopt_sponsor_budget(store, chain_id, sponsor_id, recorded_hash) do
    case SponsorBudget.adopt(store, chain_id, sponsor_id, recorded_hash) do
      {:ok, handle} -> {:ok, %{handle: handle, store: store, adopted_hash: recorded_hash}}
      :none -> :none
      {:error, _reason} -> {:error, Errors.new(:internal_payment_error, @internal_payment_error_detail)}
    end
  end

  defp reserve_sponsor_budget(store, config, chain_id, sponsor_id, policy, measurement) do
    params = %{
      chain_id: chain_id,
      sponsor_id: sponsor_id,
      fee: measurement.total_fee,
      valid_before: measurement.valid_before,
      limits: %{
        max_in_flight_total_fee: policy.max_in_flight_total_fee,
        max_in_flight_reservations: policy.max_in_flight_reservations
      }
    }

    case SponsorBudget.reserve(store, params, sponsor_budget_options(config)) do
      {:ok, handle} ->
        {:ok, %{handle: handle, store: store}}

      {:error, {:capacity_exhausted, retry_after}} ->
        error =
          :sponsor_capacity_exhausted
          |> Errors.new(@sponsor_capacity_detail)
          |> Errors.put_retry_after(retry_after)

        {:error, error}

      {:error, _reason} ->
        {:error, Errors.new(:internal_payment_error, @internal_payment_error_detail)}
    end
  end

  defp sponsor_budget_options(%{"sponsor_budget_reconcile" => true} = config) do
    receipt_fetcher = fn tx_hash -> rpc_fetch_receipt(tx_hash, config["rpc_url"], rpc_options(config)) end
    [reconcile: receipt_fetcher]
  end

  defp sponsor_budget_options(_config), do: []

  defp sponsor_store(config) do
    with {:ok, configured} when configured not in [nil, false] <- Map.fetch(config, "store"),
         store = Store.resolve(configured),
         true <- Store.update_capable?(store) do
      {:ok, store}
    else
      _other -> {:error, :invalid_store}
    end
  end

  defp sponsor_identity(%{"fee_payer_url" => url} = config) when is_binary(url),
    do: normalize_sponsor_id(config["sponsor_budget_id"])

  defp sponsor_identity(%{"fee_payer" => true} = config), do: local_sponsor_id(config)
  defp sponsor_identity(_config), do: {:error, :missing_identity}

  defp local_sponsor_id(config) do
    case Signer.address_from_key(config["fee_payer_private_key"]) do
      {:ok, address} -> normalize_sponsor_id(address)
      {:error, _reason} = error -> error
    end
  end

  defp normalize_sponsor_id(sponsor_id) when is_binary(sponsor_id) do
    normalized = sponsor_id |> String.trim() |> String.downcase()
    if normalized == "", do: {:error, :missing_identity}, else: {:ok, normalized}
  end

  defp normalize_sponsor_id(_sponsor_id), do: {:error, :missing_identity}

  defp verify_transaction_after_budget(tx, payment, charge, config, store, wait?, budget) do
    case prepare_sponsored_transaction(tx, payment, config, store) do
      {:ok, tx, rpc_url, inclusion, reserved_hash, token} ->
        broadcast_reserved_transaction(tx, rpc_url, config, charge, wait?, %{
          store: store,
          budget: budget,
          hash: reserved_hash,
          token: token,
          inclusion: inclusion,
          funding_currency: transaction_funding_currency(tx, payment, charge, config)
        })

      {:error, reason} ->
        safe_budget_release(budget)
        {:error, explain_machine_token_failure(reason, tx, payment, charge, config)}
    end
  end

  # A MACH-route payment the simulation rejected before broadcast: when the
  # payer holds too little MACH on Tempo mainnet, say so and link the MACH
  # onramp (mppx Charge.ts `explainMachineTokenFailure`). A resent settled
  # transaction has already been answered as used, by its reserved hash or by
  # its receipt (`explain_rejected_simulation/5`).
  defp explain_machine_token_failure(
         %Errors{detail: @simulation_rejected_detail} = error,
         tx,
         %{machine_token?: true} = payment,
         charge,
         config
       ) do
    chain_id = config["chain_id"] || @moderato_chain_id
    rpc_opts = Keyword.merge([rpc_url: config["rpc_url"]], rpc_options(config))

    with true <- MachineToken.mach?(chain_id, transaction_funding_currency(tx, payment, charge, config)),
         {:ok, payer} <- recover_transaction_sender(tx),
         {:ok, amount} <- Shared.parse_charge_amount(charge.amount),
         {:ok, %{reason: reason, funding_url: url}} <- MachineToken.shortfall(chain_id, payer, amount, rpc_opts) do
      :verification_failed
      |> Errors.new("insufficient MACH balance (#{reason}).")
      |> Errors.put_funding_url(url)
    else
      _no_shortfall -> error
    end
  end

  defp explain_machine_token_failure(error, _tx, _payment, _charge, _config), do: error

  defp prepare_sponsored_transaction(tx, payment, config, store) do
    with {:ok, tx, hash} <- canonicalize_transaction(tx),
         :ok <- maybe_validate_fee_payer_envelope(tx, config),
         {:ok, token} <- reserve_hash_atomic(store, hash, config) do
      finish_reserved_transaction(tx, payment, config, store, hash, token)
    end
  end

  defp finish_reserved_transaction(tx, payment, config, store, hash, token) do
    case complete_reserved_transaction(tx, payment, config, store, hash) do
      {:ok, tx, rpc_url, inclusion} ->
        {:ok, tx, rpc_url, inclusion, hash, token}

      {:error, _reason} = error ->
        safe_dedup_release(store, hash, token)
        error
    end
  end

  defp complete_reserved_transaction(tx, payment, config, store, hash) do
    with :ok <- check_call_memo(payment, config, store, hash),
         :ok <- check_sponsored_validity(tx, config),
         {:ok, rpc_url} <- Shared.require_config(config, "rpc_url", "Tempo") do
      case recorded_hosted_fill(store, hash, config) do
        {:ok, filled} -> {:ok, filled, rpc_url, :unchecked}
        :none -> sponsor_and_simulate(tx, rpc_url, config, store)
        {:error, _reason} = error -> error
      end
    end
  end

  defp sponsor_and_simulate(tx, rpc_url, config, store) do
    with {:ok, tx} <- maybe_cosign_fee_payer(tx, rpc_url, config),
         {:ok, tx, _hash} <- canonicalize_transaction(tx),
         {:ok, inclusion} <- simulate_cosigned_tx(tx, rpc_url, config, store) do
      {:ok, tx, rpc_url, inclusion}
    end
  end

  # A retry of a hosted sponsorship whose recorded fill is already included
  # settles by that receipt alone: it signs nothing and spends no sponsor
  # budget, so the validity floor and budget capacity a fresh sponsorship
  # needs do not apply. Without a receipt the normal path resends the record.
  #
  # The lookup is bounded like the broadcast's own lookups; a record without a
  # visible receipt continues with its hash so the resend is accounted to the
  # sponsor reservation the first send left pending.
  defp recover_recorded_fill(tx, payment, charge, %{"fee_payer_url" => url} = config, store)
       when is_binary(url) and not is_nil(store) do
    with {:ok, _tx, hash} <- canonicalize_transaction(tx),
         {:ok, filled} <- recorded_hosted_fill(store, hash, config),
         {:ok, rpc_url} <- Shared.require_config(config, "rpc_url", "Tempo") do
      filled_hash = transaction_hash(filled)

      case Broadcast.lookup(filled_hash, rpc_url, broadcast_options(filled, config)) do
        # A receipt is terminal for the sponsor exposure whatever the payment
        # verdict, as on the broadcast path (mppx Charge.ts:979-980).
        {:ok, receipt} ->
          settle_recorded_budget(config, filled_hash)
          settle_own_recorded_fill(filled, receipt, hash, payment, charge, config, store)

        :not_found ->
          {:continue, filled_hash}
      end
    else
      {:error, %Errors{}} = error -> error
      _not_recoverable -> {:continue, nil}
    end
  end

  defp recover_recorded_fill(_tx, _payment, _charge, _config, _store), do: {:continue, nil}

  # The recorded fill settles only for the challenge whose send it was, as an
  # included transaction does on the broadcast path.
  defp settle_own_recorded_fill(filled, receipt, hash, payment, charge, config, store) do
    case broadcast_state(store, transaction_hash(filled), config) do
      :own ->
        funding_currency = transaction_funding_currency(filled, payment, charge, config)

        with :ok <- check_call_memo(payment, config, store, transaction_hash(filled)) do
          settle_recorded_fill(filled, receipt, hash, charge, config, store, funding_currency)
        end

      :none ->
        {:error, Errors.new(:invalid_challenge, "Transaction hash already used")}

      :fault ->
        {:error, Errors.new(:internal_payment_error, @internal_payment_error_detail)}
    end
  end

  defp settle_recorded_fill(filled, receipt, hash, charge, config, store, funding_currency) do
    with {:ok, token} <- reserve_hash_atomic(store, hash, config) do
      filled_hash = transaction_hash(filled)

      with {:ok, tx_hash, payer} <-
             filled
             |> verify_settled_receipt(filled_hash, receipt, charge, config, transaction_memo_policy(true, config))
             |> close_own_broadcast(store, filled, config),
           :ok <- claim_settled_hash(store, tx_hash, hash, config) do
        drop_hosted_fill(store, hash, filled, config)
        drop_own_broadcast(store, filled, config)

        {:ok,
         Receipt.new(
           method: "tempo",
           reference: tx_hash,
           external_id: charge.external_id,
           funding_currency: funding_currency
         ), payer}
      else
        {:error, {:record_kept, reason}} ->
          {:error, reason}

        {:error, _reason} = error ->
          safe_dedup_release(store, hash, token)
          error
      end
    end
  end

  defp settle_recorded_budget(config, tx_hash) do
    with {:ok, store} <- sponsor_store(config),
         {:ok, sponsor_id} <- sponsor_identity(config) do
      scope = SponsorBudget.scope(config["chain_id"] || @moderato_chain_id, sponsor_id)
      safe_budget_settle(%{store: store, handle: scope}, tx_hash)
    end
  end

  # A hosted fee payer may answer a second fill with another fee token or
  # signature, and so another transaction hash, which a retry could never
  # recover the first broadcast's receipt by. The exact filled transaction is
  # recorded under the client envelope's hash right before it is sent, and a
  # retry of the same envelope broadcasts that transaction again instead of
  # asking for a new fill (mpp-rs #664,
  # refs/mpp-rs/src/protocol/methods/tempo/method/transaction_credential.rs:383-427,511-517,606-617).
  # It passed both simulations before it was recorded; simulating it again
  # would fail once it is included.
  defp recorded_hosted_fill(nil, _hash, _config), do: :none

  defp recorded_hosted_fill(store, hash, %{"fee_payer_url" => url}) when is_binary(url) do
    with {:ok, raw} when is_binary(raw) <- store_get(store, hosted_fill_key(hash)),
         {:ok, filled} <- Transaction.deserialize(raw) do
      {:ok, filled}
    else
      :not_found -> :none
      _unusable -> {:error, Errors.new(:internal_payment_error, @internal_payment_error_detail)}
    end
  end

  defp recorded_hosted_fill(_store, _hash, _config), do: :none

  defp record_hosted_fill(store, hash, %Transaction{raw: raw} = tx, %{"fee_payer_url" => url} = config)
       when is_binary(url) and not is_nil(store) do
    ttl_ms = Store.expiry_ttl_ms(broadcast_record_expires(config, tx))

    case Store.put(store, hosted_fill_key(hash), raw, ttl_ms: ttl_ms) do
      :ok -> :ok
      {:error, _reason} -> {:error, {:pre_broadcast, Errors.new(:internal_payment_error, @internal_payment_error_detail)}}
    end
  end

  defp record_hosted_fill(_store, _hash, _tx, _config), do: :ok

  # Settled: the reservation and the transaction hash claim now guard it.
  defp drop_hosted_fill(store, hash, %Transaction{raw: raw}, %{"fee_payer_url" => url})
       when is_binary(url) and not is_nil(store) do
    swallow_store_fault("hosted fill record removal", fn ->
      case Store.delete(store, hosted_fill_key(hash), raw) do
        :ok -> :ok
        {:error, reason} -> Logger.warning("MPP.Methods.Tempo: hosted fill record removal failed: #{inspect(reason)}")
      end
    end)
  end

  defp drop_hosted_fill(_store, _hash, _tx, _config), do: :ok

  defp hosted_fill_key(hash), do: @hosted_fill_key_prefix <> String.downcase(hash)

  # Store calls, co-sign/fill and simulation all take time out of the validity
  # window, so the remaining-validity floor is re-checked against a fresh clock
  # right before co-sign (local and hosted) and at the send boundary, after the
  # last store call and immediately before the sync or async send
  # (refs/mpp-rs/src/protocol/methods/tempo/method/transaction_credential.rs:427-441).
  defp check_sponsored_validity(%Transaction{valid_before: valid_before}, config) do
    if fee_payer_enabled?(config),
      do: FeePayerPolicy.check_remaining_validity(valid_before, FeePayerPolicy.ceil_now(config["clock"])),
      else: :ok
  end

  defp check_send_boundary(tx, config) do
    case check_sponsored_validity(tx, config) do
      :ok -> :ok
      {:error, reason} -> {:error, {:pre_broadcast, reason}}
    end
  end

  defp broadcast_reserved_transaction(tx, rpc_url, config, charge, wait?, %{
         store: store,
         budget: budget,
         hash: reserved_hash,
         token: token,
         inclusion: inclusion,
         funding_currency: funding_currency
       }) do
    with :ok <- begin_budget_broadcast(budget),
         :ok <- check_send_boundary(tx, config),
         {:ok, inclusion} <- check_inclusion(inclusion, tx, rpc_url, config, store),
         :ok <- record_hosted_fill(store, reserved_hash, tx, config),
         pending = %{budget: budget, store: store},
         {:ok, tx_hash, payer} <- settle_or_send(inclusion, tx, rpc_url, config, charge, wait?, pending),
         :ok <- claim_settled_hash(store, tx_hash, reserved_hash, config) do
      drop_hosted_fill(store, reserved_hash, tx, config)
      drop_own_broadcast(store, tx, config)

      {:ok,
       Receipt.new(
         method: "tempo",
         reference: tx_hash,
         external_id: charge.external_id,
         funding_currency: funding_currency
       ), payer}
    else
      {:error, :budget_transition_failed} ->
        safe_budget_release(budget)
        safe_dedup_release(store, reserved_hash, token)
        {:error, Errors.new(:internal_payment_error, @internal_payment_error_detail)}

      # Nothing was sent: release what this attempt holds.
      {:error, {stage, reason}} when stage in [:pre_broadcast, :lookup_failed] ->
        safe_budget_release(budget)
        safe_dedup_release(store, reserved_hash, token)
        {:error, reason}

      # The node refused the send, but its broadcast record could not be
      # removed: the reservation stays held until it expires, so the record
      # cannot settle the transaction (draft-tempo-charge-00 "Transaction
      # Verification": no record is kept after a definitive rejection).
      {:error, {:record_kept, reason}} ->
        safe_budget_pending(budget, transaction_hash(tx))
        {:error, reason}

      # Sent but not settled. The sponsor budget stays held, as pending on the
      # sent transaction's hash, until a reconciled receipt or its expiry
      # settles it; the reservation is released, so a retry of the same
      # credential settles the transaction through this server's broadcast
      # record. A signed transaction is included at most once, and it is
      # accepted only while this reservation is held, so a released one cannot
      # be accepted twice (mppx Charge.ts:1066-1101,1166-1184).
      {:error, _reason} = error ->
        safe_budget_pending(budget, transaction_hash(tx))
        safe_dedup_release(store, reserved_hash, token)
        error
    end
  end

  # A transaction that is already included is a replayed credential, whatever
  # its memo, unless this server recorded its own pending broadcast of it for
  # this challenge (draft-tempo-charge-00 "Transaction Verification"). The
  # record is read before the lookup, so one written by this attempt never
  # counts as an earlier broadcast.
  # A record that cannot be read leaves open whose broadcast it was, so it
  # never yields the replay verdict. A receipt found when the simulation was
  # rejected is not looked up again.
  defp check_inclusion({:included, _receipt} = found, _tx, _rpc_url, _config, _store), do: {:ok, found}

  defp check_inclusion(:unchecked, tx, rpc_url, config, store) do
    hash = transaction_hash(tx)
    state = broadcast_state(store, hash, config)

    case {Broadcast.included(hash, rpc_url, broadcast_options(tx, config)), state} do
      {:not_found, state} ->
        {:ok, {:pending, state}}

      {{:ok, receipt}, :own} ->
        {:ok, {:included, receipt}}

      {{:ok, _receipt}, :none} ->
        {:error, {:pre_broadcast, Errors.new(:invalid_challenge, "Transaction hash already used")}}

      # A resend of this server's own broadcast is safe either way: the node
      # answers a duplicate, which settles by the receipt.
      {:error, :own} ->
        {:ok, {:pending, :own}}

      {{:ok, _receipt}, :fault} ->
        {:error, {:pre_broadcast, Errors.new(:internal_payment_error, @internal_payment_error_detail)}}

      {:error, _none_or_fault} ->
        {:error, {:lookup_failed, Errors.new(:internal_payment_error, @internal_payment_error_detail)}}
    end
  end

  defp settle_or_send({:included, receipt}, tx, _rpc_url, config, charge, _wait?, %{budget: budget, store: store}) do
    tx_hash = transaction_hash(tx)
    safe_budget_settle(budget, tx_hash)

    tx
    |> verify_settled_receipt(tx_hash, receipt, charge, config, transaction_memo_policy(true, config))
    |> close_own_broadcast(store, tx, config)
  end

  defp settle_or_send({:pending, state}, tx, rpc_url, config, charge, wait?, %{budget: budget, store: store}) do
    with :ok <- record_own_broadcast(store, tx, config, state) do
      broadcast_with_budget(tx, rpc_url, config, charge, wait?, %{budget: budget, store: store, own?: state == :own})
    end
  end

  # `:own` when this challenge holds the broadcast record, `:none` when it does
  # not, `:fault` when the record could not be read.
  defp broadcast_state(nil, _hash, _config), do: :none

  defp broadcast_state(store, hash, config) do
    case broadcast_owner(config) do
      nil -> :none
      owner -> read_broadcast_record(store, hash, owner)
    end
  end

  defp read_broadcast_record(store, hash, owner) do
    case store_get(store, broadcast_key(hash)) do
      {:ok, ^owner} -> :own
      {:ok, _other} -> :none
      :not_found -> :none
      {:error, _reason} -> :fault
    end
  rescue
    # reach:disable-next-line bare_rescue
    _exception -> :fault
  catch
    :exit, _reason -> :fault
  end

  # The challenge the broadcast is for. A caller that verifies without a
  # challenge has nothing to bind a record to, so none is kept.
  defp broadcast_owner(%{"challenge_id" => challenge_id}) when is_binary(challenge_id), do: challenge_id
  defp broadcast_owner(_config), do: nil

  # Written before the send and kept while its outcome is open, so a retry of
  # the same credential settles the transaction this server submitted. A
  # record another challenge holds means this server already sent the
  # transaction for that challenge, so it does not pay this one.
  defp record_own_broadcast(store, tx, %{"challenge_id" => owner} = config, state)
       when not is_nil(store) and is_binary(owner) and state in [:none, :fault] do
    store
    |> Store.check_and_mark(broadcast_key(transaction_hash(tx)), owner,
      challenge_expires: broadcast_record_expires(config, tx)
    )
    |> case do
      :ok ->
        :ok

      {:error, :already_exists} when state == :none ->
        {:error, {:pre_broadcast, Errors.new(:invalid_challenge, "Transaction hash already used")}}

      {:error, :already_exists} ->
        own_broadcast_fault("a record exists that could not be read")

      {:error, reason} ->
        own_broadcast_fault(inspect(reason))
    end
  rescue
    # reach:disable-next-line bare_rescue
    exception -> own_broadcast_fault(Exception.message(exception))
  catch
    :exit, reason -> own_broadcast_fault(inspect(reason))
  end

  defp record_own_broadcast(_store, _tx, _config, _state), do: :ok

  defp own_broadcast_fault(reason) do
    Logger.warning("MPP.Methods.Tempo: broadcast record store failed: #{reason}")
    {:error, {:pre_broadcast, Errors.new(:internal_payment_error, @internal_payment_error_detail)}}
  end

  # The record ends once the transaction can no longer be included for this
  # challenge: after the later of the challenge expiry and `validBefore`.
  defp broadcast_record_expires(config, %Transaction{valid_before: valid_before}) do
    challenge =
      case DateTime.from_iso8601(config["challenge_expires"] || "") do
        {:ok, expires, _offset} -> expires
        {:error, _reason} -> nil
      end

    validity = if valid_before in 1..@max_unix_seconds, do: DateTime.from_unix!(valid_before)

    case Enum.reject([challenge, validity], &is_nil/1) do
      [] -> nil
      times -> times |> Enum.max(DateTime) |> DateTime.to_iso8601()
    end
  end

  defp drop_own_broadcast(nil, _tx, _config), do: :ok

  # `:kept` when the record could not be removed.
  defp drop_own_broadcast(store, tx, %{"challenge_id" => owner}) when is_binary(owner) do
    case Store.delete(store, broadcast_key(transaction_hash(tx)), owner) do
      :ok -> :ok
      {:error, reason} -> broadcast_record_kept(inspect(reason))
    end
  rescue
    # reach:disable-next-line bare_rescue
    exception -> broadcast_record_kept(Exception.message(exception))
  catch
    :exit, reason -> broadcast_record_kept(inspect(reason))
  end

  defp drop_own_broadcast(_store, _tx, _config), do: :ok

  defp broadcast_record_kept(reason) do
    Logger.warning("MPP.Methods.Tempo: broadcast record removal failed: #{reason}")
    :kept
  end

  defp broadcast_key(hash), do: @broadcast_key_prefix <> String.downcase(hash)

  # A receipt that does not pay this charge is final, so the record ends with
  # it: a retry must not settle the same receipt as this server's own.
  defp close_own_broadcast({:ok, _tx_hash, _payer} = settled, _store, _tx, _config), do: settled

  defp close_own_broadcast({:error, reason} = failed, store, tx, config) do
    case drop_own_broadcast(store, tx, config) do
      :ok -> failed
      :kept -> {:error, {:record_kept, reason}}
    end
  end

  # A definitive rejection ends the record. So does a duplicate answer with no
  # receipt on the attempt that wrote it: the transaction was submitted
  # elsewhere, and a retry must not settle it as this server's own.
  defp forget_own_broadcast(:rejected, tx, config, %{store: store}), do: drop_own_broadcast(store, tx, config)

  defp forget_own_broadcast(:duplicate_unresolved, tx, config, %{store: store, own?: false}),
    do: drop_own_broadcast(store, tx, config)

  defp forget_own_broadcast(_outcome, _tx, _config, _pending), do: :ok

  defp duplicate_memo_policy(%{own?: true}, config), do: transaction_memo_policy(true, config)
  defp duplicate_memo_policy(_pending, _config), do: :required

  defp transaction_memo_policy(own?, config) do
    if is_nil(config["challenge_digest"]) and (own? or fee_payer_enabled?(config)), do: :optional, else: :required
  end

  defp begin_budget_broadcast(nil), do: :ok
  defp begin_budget_broadcast(%{adopted_hash: _hash}), do: :ok

  defp begin_budget_broadcast(%{store: store, handle: handle}) do
    case SponsorBudget.transition(store, handle, :broadcasting) do
      :ok -> :ok
      {:error, _reason} -> {:error, :budget_transition_failed}
    end
  end

  defp broadcast_with_budget(%Transaction{raw: raw_hex} = tx, rpc_url, config, charge, wait?, %{budget: budget} = pending) do
    send = if wait?, do: &Broadcast.send_sync/4, else: &Broadcast.send_async/4

    case send.(raw_hex, transaction_hash(tx), rpc_url, broadcast_options(tx, config)) do
      {:ok, tx_hash} ->
        safe_budget_pending(budget, tx_hash)
        {:ok, tx_hash, transaction_payer(tx, false)}

      {:ok, tx_hash, receipt} ->
        safe_budget_settle(budget, tx_hash)

        tx
        |> verify_settled_receipt(tx_hash, receipt, charge, config, transaction_memo_policy(pending.own?, config))
        |> close_own_broadcast(pending.store, tx, config)

      {:duplicate, tx_hash, receipt} ->
        safe_budget_settle(budget, tx_hash)

        tx
        |> verify_settled_receipt(tx_hash, receipt, charge, config, duplicate_memo_policy(pending, config))
        |> close_own_broadcast(pending.store, tx, config)

      {:error, outcome} ->
        case forget_own_broadcast(outcome, tx, config, pending) do
          :ok -> {:error, broadcast_error(outcome, tx)}
          :kept -> {:error, {:record_kept, broadcast_error(outcome, tx)}}
        end
    end
  end

  defp verify_settled_receipt(tx, tx_hash, receipt, charge, config, memo_policy) do
    with :ok <- Shared.check_receipt_status(receipt),
         :ok <- check_transaction_memo_context(config, memo_policy),
         {:ok, sender_policy} <- transaction_sender_policy(tx, config),
         {:ok, _transfer, _counted} <- find_matching_transfer(receipt, charge, nil, sender_policy, memo_policy) do
      {:ok, tx_hash, transaction_payer(tx, true)}
    end
  end

  defp broadcast_options(tx, config) do
    [
      req_options: config["req_options"] || [],
      timeout_ms: config["confirmation_timeout_ms"] || @default_confirmation_timeout_ms,
      interval_ms: config["receipt_poll_interval_ms"] || @default_receipt_poll_interval_ms,
      valid_before: tx.valid_before,
      clock: config["clock"]
    ]
  end

  # An unresolved send names the transaction so an operator can settle it by
  # its receipt; clients still see the fixed internal-error text, and
  # `MPP.Errors.client_detail/1` logs this detail when it renders the error.
  # Once `validBefore` has passed, one receipt lookup is final (mppx #1199 /
  # #1213 `BroadcastOutcomeUnknownError`).
  defp broadcast_error(outcome, tx) when outcome in [:unresolved, :duplicate_unresolved] do
    tx_hash = transaction_hash(tx)
    valid_before = if is_nil(tx.valid_before), do: "none", else: Integer.to_string(tx.valid_before)

    detail =
      "Broadcast outcome is unknown for transaction #{tx_hash} (validBefore: #{valid_before}). " <>
        "Look up its receipt before retrying."

    Errors.new(:internal_payment_error, detail)
  end

  defp broadcast_error(:hash_mismatch, tx) do
    Logger.warning("MPP.Methods.Tempo: broadcast hash mismatch for signed transaction #{transaction_hash(tx)}")
    Errors.new(:verification_failed, "Broadcast transaction hash does not match the signed transaction")
  end

  defp broadcast_error(:rejected, _tx), do: Errors.new(:internal_payment_error, @internal_payment_error_detail)

  defp safe_budget_release(nil), do: :ok

  # An adopted reservation backs a transaction an earlier attempt already
  # sent, which can still be included, so a failure before this attempt sends
  # anything returns it to pending on that hash instead of freeing it.
  defp safe_budget_release(%{adopted_hash: tx_hash} = budget), do: safe_budget_pending(budget, tx_hash)

  defp safe_budget_release(%{store: store, handle: handle}) do
    case SponsorBudget.release(store, handle) do
      :ok -> :ok
      {:error, reason} -> Logger.warning("MPP.Methods.Tempo: sponsor budget release failed: #{inspect(reason)}")
    end
  end

  defp safe_budget_settle(nil, _tx_hash), do: :ok

  defp safe_budget_settle(%{store: store, handle: handle}, tx_hash) do
    case SponsorBudget.settle(store, handle, tx_hash) do
      :ok -> :ok
      {:error, reason} -> Logger.warning("MPP.Methods.Tempo: sponsor budget settle failed: #{inspect(reason)}")
    end
  end

  defp safe_budget_pending(nil, _tx_hash), do: :ok

  defp safe_budget_pending(%{store: store, handle: handle}, tx_hash) do
    case SponsorBudget.transition(store, handle, {:pending, tx_hash}) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.warning("MPP.Methods.Tempo: sponsor budget pending transition failed: #{inspect(reason)}")
    end
  end

  # The sender simulation runs after the local envelope checks and before the
  # sponsor signs or the hosted fee payer fills, so a reverting or under-gassed
  # transaction never reaches a signer.
  defp maybe_cosign_fee_payer(tx, rpc_url, %{"fee_payer_url" => url} = config) when is_binary(url) do
    chain_id = config["chain_id"] || @moderato_chain_id

    with :ok <- check_fee_payer_placeholder(tx),
         :ok <- check_fee_token_empty(tx),
         :ok <- simulate_sender_calls(tx, rpc_url, config),
         {:ok, cosigned} <- fill_hosted_transaction(tx, url, config),
         {:ok, fee_token_hex} <- fee_token_hex(cosigned),
         :ok <- check_returned_fee_token_allowed(config, fee_token_hex, chain_id) do
      {:ok, cosigned}
    end
  end

  # Co-signs transaction as fee payer when fee_payer is enabled locally.
  defp maybe_cosign_fee_payer(tx, rpc_url, %{"fee_payer" => true} = config) do
    with {:ok, key} <- decode_hex_key(config["fee_payer_private_key"]),
         {:ok, token} <- decode_hex_address(config["fee_token"]),
         :ok <- check_fee_payer_placeholder(tx),
         :ok <- check_fee_token_empty(tx),
         :ok <- check_fee_token_allowed(config, token),
         :ok <- simulate_sender_calls(tx, rpc_url, config) do
      Transaction.cosign_fee_payer(tx, key, token)
    end
  end

  # No local or hosted fee payer is configured.
  defp maybe_cosign_fee_payer(tx, _rpc_url, _config), do: {:ok, tx}

  defp maybe_validate_fee_payer_envelope(tx, config) do
    if fee_payer_enabled?(config) do
      with :ok <- check_fee_payer_placeholder(tx) do
        check_fee_token_empty(tx)
      end
    else
      :ok
    end
  end

  defp check_fee_payer_placeholder(tx) do
    if Transaction.has_fee_payer_placeholder?(tx) do
      :ok
    else
      {:error, "Transaction missing fee_payer_signature placeholder (expected 0x00)"}
    end
  end

  defp check_fee_token_empty(tx) do
    if Transaction.fee_token_empty?(tx) do
      :ok
    else
      {:error, "Transaction must have empty fee_token when feePayer is true"}
    end
  end

  # Decodes a hex private key string to 32-byte binary.
  defp decode_hex_key(hex) when is_binary(hex) do
    case Base.decode16(Hex.strip_0x(hex), case: :mixed) do
      {:ok, <<key::binary-size(32)>>} -> {:ok, key}
      _ -> {:error, "Invalid fee_payer_private_key format"}
    end
  end

  defp decode_hex_key(_), do: {:error, "Missing fee_payer_private_key"}

  # Decodes a hex address string to 20-byte binary.
  defp decode_hex_address(hex) when is_binary(hex) do
    case Base.decode16(Hex.strip_0x(hex), case: :mixed) do
      {:ok, <<addr::binary-size(20)>>} -> {:ok, addr}
      _ -> {:error, "Invalid fee_token address format"}
    end
  end

  defp decode_hex_address(_), do: {:error, "Missing fee_token"}

  # --- Dedup store helpers ---
  # Store is on by default (Store.resolve/1); these no-op only when a route opts
  # out with `store: false` (which resolves to nil).
  #
  # Hash path (type="hash"): check → verify on-chain → atomic commit. The early
  # read is a fast-path reject; the hash is committed via the store's atomic
  # check_and_mark AFTER successful verification, so concurrent requests carrying
  # the same confirmed hash collide at commit time (exactly one wins) while a
  # transient RPC failure still doesn't burn legitimate retries. This matches
  # mpp-rs verify_hash, which claims via atomic Store::put_if_absent only after
  # verifying the receipt (method.rs:789-799). mppx reaches the same single-use +
  # retriable guarantee the other way — reserve-before-verify with release-on-
  # failure (Charge.ts:215-273); our mark-after-verify avoids the compensating
  # release entirely.
  #
  # Transaction path (type="transaction"): canonicalize → atomic reserve on
  # keccak256(canonical client bytes) → optional co-sign/hosted fill →
  # simulate → broadcast the canonical envelope. Reserve before fill so two
  # encodings of one signed tx cannot each hit the hosted fee payer.
  # Matches mppx #818 (Charge.ts deserialize-then-serialize at adcf3b5;
  # ox `Transaction.serialize` of the same envelope).
  #
  # After reserve, a definite pre-broadcast failure (fill, co-sign, missing
  # `rpc_url`, simulate revert or operational simulate error) **releases** the
  # slot so the same signed bytes remain retriable. Release is compare-and-
  # delete on the attempt token written at reserve, so a delayed release after
  # TTL eviction cannot drop a later attempt's reservation or mark. A store
  # `delete/2` that returns `{:error, _}`, raises, or exits is logged at
  # warning and the slot is retained. Once `eth_sendRawTransaction*` is
  # issued, the slot is **retained** — a timeout or transport error may still
  # mean the node included the tx (mppx Charge.ts `broadcastAttempted` /
  # `releaseHashUse`).

  # Checks if a hash has already been used (read-only). Used by hash path before verification.
  defp check_hash_unused(nil, _hash, _config), do: :ok

  defp check_hash_unused(store, hash, config) do
    case store_get(store, store_key(hash)) do
      :not_found -> :ok
      {:ok, holder} -> {:error, hash_used_error(holder, config)}
      {:error, _reason} -> {:error, Errors.new(:internal_payment_error, @internal_payment_error_detail)}
    end
  end

  # Commits a hash as used AFTER successful on-chain verification, via the store's
  # atomic check_and_mark/2. Concurrent same-hash requests collide here, so exactly
  # one wins and the loser gets "already used". Atomicity is guaranteed by
  # validate_store!/1 (a non-atomic store is rejected at init), so there is no
  # non-atomic fallback (GHSA-w8j7-7qc3-5f24). The mark holds the id of the
  # challenge the transfer was counted toward.
  defp commit_hash_used(nil, _hash, _config), do: :ok

  defp commit_hash_used(store, hash, config) do
    key = store_key(hash)
    holder = config["challenge_id"] || System.system_time(:millisecond)

    case Store.check_and_mark(store, key, holder, challenge_expires: CredentialGrace.replay_expires(config)) do
      :ok -> :ok
      {:error, :already_exists} -> {:error, hash_used_error(winning_holder(store, key), config)}
      {:error, _reason} -> {:error, Errors.new(:internal_payment_error, @internal_payment_error_detail)}
    end
  end

  defp winning_holder(store, key) do
    case store_get(store, key) do
      {:ok, holder} -> holder
      _other -> nil
    end
  end

  # A hash credential presented again for the challenge its transfer was counted
  # toward is a replayed credential: `invalid-challenge`, which a client reads as
  # final. A transfer counted toward another challenge does not pay this one:
  # `verification-failed` (draft-tempo-charge-00, Accepted-Transfer Record).
  defp hash_used_error(holder, %{"challenge_id" => challenge_id})
       when is_binary(challenge_id) and holder == challenge_id do
    Errors.new(:invalid_challenge, "Transaction hash already used")
  end

  defp hash_used_error(_holder, _config), do: Errors.new(:verification_failed, "Transaction hash already used")

  # Atomically reserves a hash before broadcast. Used by the transaction path to
  # prevent concurrent duplicate broadcasts of the same signed tx. The stored
  # value is an attempt token used later for compare-and-delete release.
  defp reserve_hash_atomic(nil, _hash, _config), do: {:ok, nil}

  defp reserve_hash_atomic(store, hash, config) do
    token = attempt_token()

    case claim_atomic(store, store_key(hash), token, config) do
      :ok -> {:ok, token}
      {:error, _reason} = error -> error
    end
  end

  defp attempt_token, do: Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)

  defp safe_dedup_release(nil, _hash, _token), do: :ok

  defp safe_dedup_release(store, hash, token) do
    swallow_store_fault("dedup reserve release", fn ->
      case Store.delete(store, store_key(hash), token) do
        :ok -> :ok
        {:error, reason} -> Logger.warning("MPP.Methods.Tempo: dedup reserve release failed: #{inspect(reason)}")
      end
    end)
  end

  # Atomic single-use claim via the store's check_and_mark/2. Shared by the
  # pre-broadcast reserve (transaction path) and the post-verification commit
  # (hash path) — both treat :already_exists as a replay rejection. The mark
  # outlives the challenge however long the endpoint's `expires_in` is.
  defp claim_atomic(store, key, value, config) do
    case Store.check_and_mark(store, key, value, challenge_expires: CredentialGrace.replay_expires(config)) do
      :ok -> :ok
      {:error, :already_exists} -> {:error, Errors.new(:invalid_challenge, "Transaction hash already used")}
      {:error, _reason} -> {:error, Errors.new(:internal_payment_error, @internal_payment_error_detail)}
    end
  end

  # Post-broadcast dedup: if the on-chain tx hash differs from the canonical
  # keccak256 we reserved, claim the on-chain hash too.
  defp claim_settled_hash(nil, _tx_hash, _input_hash, _config), do: :ok

  defp claim_settled_hash(store, tx_hash, input_hash, config) do
    if String.downcase(tx_hash) == String.downcase(input_hash) do
      :ok
    else
      settled_hash_claim(store, tx_hash, config)
    end
  end

  # A sponsored transaction settles under another hash than the client
  # envelope it was reserved by, and a hash credential would present that one,
  # so it is claimed too (mppx Charge.ts:857-864 `finalHash`; mpp-rs
  # transaction_credential.rs:582-600). Already claimed is a replay. A store
  # fault fails closed: the client-hash reservation does not guard this key,
  # and a retry recovers the receipt and claims it again.
  defp settled_hash_claim(store, tx_hash, config) do
    store
    |> Store.check_and_mark(store_key(tx_hash), System.system_time(:millisecond),
      challenge_expires: CredentialGrace.replay_expires(config)
    )
    |> case do
      :ok -> :ok
      {:error, :already_exists} -> {:error, Errors.new(:invalid_challenge, "Transaction hash already used")}
      {:error, reason} -> settled_claim_fault(inspect(reason))
    end
  rescue
    # reach:disable-next-line bare_rescue
    exception -> settled_claim_fault(Exception.message(exception))
  catch
    :exit, reason -> settled_claim_fault(inspect(reason))
  end

  defp settled_claim_fault(reason) do
    Logger.warning("MPP.Methods.Tempo: settled-hash dedup store failed: #{reason}")
    {:error, Errors.new(:internal_payment_error, @internal_payment_error_detail)}
  end

  # Shared exception/exit barrier for store side effects that must not replace
  # the caller's original verification outcome. Pre-broadcast release uses this
  # so a raising/exiting custom store keeps the 402 problem response; post-
  # broadcast put uses it so a settled payment still returns 200.
  # Deliberately broad: a custom MPP.Tempo.Store may raise ANY exception struct
  # (e.g. %Redix.ConnectionError{} on a network partition). Narrowing to a fixed
  # exception list would drop exactly the infra failures this guard exists to
  # absorb. Suppress reach's bare_rescue smell at this one deliberate site.
  defp swallow_store_fault(event, fun) do
    fun.()
  rescue
    # reach:disable-next-line bare_rescue
    exception ->
      Logger.warning("MPP.Methods.Tempo: #{event} failed: #{Exception.message(exception)}")
      :ok
  catch
    :exit, reason ->
      Logger.warning("MPP.Methods.Tempo: #{event} exited: #{inspect(reason)}")
      :ok
  end

  defp store_get(store, key), do: Store.get(store, key)

  defp store_key(hash), do: @store_key_prefix <> String.downcase(hash)

  # Re-encode a deserialized 0x76 envelope so accepted signature encodings
  # map to one byte string: a high-s
  # secp256k1 sender signature is flipped to low-s, then tempo-primitives
  # serializes the named fields. Runs before FeePayerPolicy, reserve, or any
  # RPC (mppx #818 / adcf3b5; ox Transaction.serialize).
  defp canonicalize_transaction(%Transaction{} = tx) do
    tx = normalize_sender_signature(tx)

    case Transaction.serialize(tx) do
      {:ok, "0x" <> hex} ->
        raw = "0x" <> String.downcase(hex)
        {:ok, %{tx | raw: raw}, transaction_hash(raw)}

      {:error, reason} ->
        {:error, "Transaction could not be re-encoded: #{reason}"}
    end
  end

  defp normalize_sender_signature(%Transaction{signature: {:secp256k1, %{r: r, s: s, y_parity: parity}}} = tx) do
    %Signature{s: s, recid: parity} = Signature.normalize(%Signature{r: r, s: s, recid: parity})
    %{tx | signature: {:secp256k1, %{r: r, s: s, y_parity: parity}}}
  end

  defp normalize_sender_signature(tx), do: tx

  # --- Onchain.Tempo.RPC adapter functions ---
  # Delegates to onchain_tempo and wraps string errors in MPP.Errors structs.

  defp transaction_hash(%Transaction{raw: raw}) when is_binary(raw), do: transaction_hash(raw)

  defp transaction_hash(raw) when is_binary(raw) do
    {:ok, binary} = Base.decode16(Hex.strip_0x(raw), case: :mixed)
    "0x" <> Base.encode16(Onchain.Hash.keccak(binary), case: :lower)
  end

  defp parse_hash_credential_source(nil, _expected_chain_id), do: {:ok, nil}

  defp parse_hash_credential_source(source, expected_chain_id) when is_binary(source) do
    with {:ok, %{chain_id: chain_id, address: address}} <- DID.parse_evm_did(source),
         true <- chain_id == expected_chain_id do
      {:ok, address}
    else
      _ -> {:error, Errors.new(:invalid_payload, "Hash credential source is invalid")}
    end
  end

  # Extracts and validates the serialized transaction from a transaction credential payload.
  defp extract_signature(%{"signature" => sig}) when is_binary(sig) and byte_size(sig) > 0 do
    {:ok, sig}
  end

  defp extract_signature(_) do
    {:error, Errors.new(:invalid_payload, "Missing or invalid 'signature' field in credential payload")}
  end

  # Compares the transaction's chain_id against the expected value from config.
  defp verify_chain_id(%Transaction{chain_id: actual}, expected) when actual == expected, do: :ok

  defp verify_chain_id(%Transaction{chain_id: actual}, expected) do
    {:error, "Chain ID mismatch: expected #{expected}, got #{actual}"}
  end

  # A sponsored transaction is simulated as two eth_calls instead (see
  # MPP.Methods.Tempo.SponsoredSimulation): the sender's calls before co-sign,
  # which bound gas at the broadcast limit, and the co-signed transaction with
  # its fee payer signature, so the node bills the sponsor and not the sender.
  defp simulate_sender_calls(tx, rpc_url, config) do
    tx |> SponsoredSimulation.simulate_sender(rpc_url, rpc_options(config)[:req_options]) |> simulation_result()
  end

  # Simulates the FULL co-signed 0x76 transaction via eth_simulateV1 before
  # broadcasting. This is the fee-payer gas-drain DoS guard: a malicious client
  # can underfund gas_limit so the call runs out of gas on-chain — the sponsor's
  # fee-payer wallet is still charged for the gas burned while the client pays
  # nothing. Simulating the co-signed tx (recovered sender, folded AA call, gas
  # included) catches that BEFORE the sponsor commits gas, which the prior bare
  # eth_call on the payment call could not (it omitted gas entirely).
  #
  # onchain_tempo classifies the outcome (incl. folding eth_simulateV1's
  # -38xxx execution errors like "intrinsic gas too low" into {:revert, _}):
  #
  #   * {:ok, :success}     → would succeed; proceed to broadcast
  #   * {:ok, {:revert, _}} → would fail on-chain; reject before broadcast (the guard)
  #   * {:ok, :unsupported} → node lacks eth_simulateV1 (-32601); fall back to
  #                           an `eth_call` of the final envelope, which fails
  #                           closed like the simulation (mpp-rs #475)
  #   * {:error, reason}    → operational RPC failure; fail closed — never
  #                           broadcast a transaction we could not validate
  #
  # Success carries the inclusion state for `check_inclusion/5`.
  defp simulate_cosigned_tx(tx, rpc_url, config, store) do
    if fee_payer_enabled?(config) do
      with :ok <-
             tx
             |> SponsoredSimulation.simulate_sponsored(rpc_url, rpc_options(config)[:req_options])
             |> simulation_result() do
        {:ok, :unchecked}
      end
    else
      case simulate_unsponsored_tx(tx.raw, rpc_url, config) do
        :ok -> {:ok, :unchecked}
        {:error, error} -> explain_rejected_simulation(error, tx, rpc_url, config, store)
      end
    end
  end

  # A settled transaction that is sent again fails simulation too, so the
  # rejection of an unsponsored one is checked against the chain and answered as
  # the replay it is (mppx Charge.ts:627-644; mpp-rs simulate.rs:484-513). As
  # there, a failed lookup counts as not included and nothing is recorded, so
  # the transfer can still pay by its hash. This server's own recorded broadcast
  # settles by the receipt found here (draft-tempo-charge-00 "Transaction
  # Verification").
  defp explain_rejected_simulation(%Errors{detail: @simulation_rejected_detail} = error, tx, rpc_url, config, store) do
    case check_inclusion(:unchecked, tx, rpc_url, config, store) do
      {:ok, {:included, _receipt}} = included -> included
      {:error, {:pre_broadcast, reason}} -> {:error, reason}
      _not_included -> {:error, error}
    end
  end

  defp explain_rejected_simulation(error, _tx, _rpc_url, _config, _store), do: {:error, error}

  defp simulate_unsponsored_tx(raw_hex, rpc_url, config) do
    case RPC.simulate(raw_hex, rpc_url, rpc_options(config)) do
      {:ok, :success} ->
        :ok

      {:ok, {:revert, _detail}} ->
        {:error, Errors.new(:verification_failed, @simulation_rejected_detail)}

      {:ok, :unsupported} ->
        simulate_with_eth_call(raw_hex, rpc_url, config)

      {:error, reason} ->
        already_held_simulation(reason)
    end
  end

  # A retry of a transaction the node already included fails simulation with
  # "expiring nonce transaction already included" (Moderato, probed
  # 2026-11-07). Sending it again is harmless and recovers its receipt.
  defp already_held_simulation(reason) do
    if Broadcast.already_held?(reason),
      do: :ok,
      else: {:error, Errors.new(:internal_payment_error, @internal_payment_error_detail)}
  end

  defp simulation_result(:ok), do: :ok
  defp simulation_result({:error, :rejected}), do: {:error, Errors.new(:verification_failed, @simulation_rejected_detail)}

  defp simulation_result({:error, :unavailable}),
    do: {:error, Errors.new(:internal_payment_error, @internal_payment_error_detail)}

  defp rpc_options(config), do: [req_options: config["req_options"] || []]

  defp fill_hosted_transaction(tx, url, config) do
    case HostedFeePayer.fill(tx, url, hosted_req_options(config)) do
      {:ok, filled} -> {:ok, filled}
      {:error, _reason} -> {:error, Errors.new(:internal_payment_error, @internal_payment_error_detail)}
    end
  end

  defp hosted_req_options(config), do: [req_options: config["fee_payer_req_options"] || []]

  defp rpc_fetch_receipt(hash, rpc_url, opts) do
    case rpc_json_request("eth_getTransactionReceipt", [hash], rpc_url, opts) do
      {:ok, %{} = raw} -> {:ok, Map.put(RPC.parse_receipt(raw), :block_hash, raw["blockHash"])}
      _unavailable -> {:error, Shared.internal_payment_error()}
    end
  end

  # A required memo binds the counted transfer to the challenge. An optional
  # memo may be absent or untagged, but any attribution memo must match.
  # `sender_policy` is the mpp-rs ReceiptSenderPolicy: when machine tokens are
  # enabled, a transfer `from` either canonical swapper is accepted if the
  # transaction sender equals the expected payer.
  defp find_matching_transfer(%{logs: logs}, %Charge{} = charge, source, sender_policy, memo_policy) do
    with {:ok, amount_int} <- Shared.parse_charge_amount(charge.amount),
         {:ok, transfers} <- Onchain.Transfer.parse_logs(logs) do
      # Also check TransferWithMemo events (onchain only parses standard Transfer)
      memo_transfers = Transfer.parse_transfer_with_memo_logs(logs)

      counted =
        Enum.filter(memo_transfers ++ transfers, fn transfer ->
          Onchain.Address.equal?(transfer.token, charge.currency) and
            Onchain.Address.equal?(transfer.to, charge.recipient) and
            transfer.amount == amount_int and
            transfer_sender_allowed?(transfer, source, sender_policy)
        end)

      case select_counted_transfer(counted, charge.method_details || %{}, memo_policy) do
        nil -> {:error, Errors.new(:verification_failed, "No matching Transfer event found in transaction")}
        transfer -> {:ok, transfer, counted}
      end
    end
  end

  # Non-machine-token path: no source means any `from`; a source must match the
  # transfer sender. Machine-token path (mpp-rs `ReceiptSenderPolicy` /
  # mppx `isValidTransferSender`): accept the expected payer or either canonical
  # swapper when the transaction sender is that payer.
  defp transfer_sender_allowed?(transfer, source, nil) do
    is_nil(source) or Onchain.Address.equal?(transfer.from, source)
  end

  defp transfer_sender_allowed?(transfer, source, %{transaction_sender: tx_from, settlement_senders: senders}) do
    expected = source || tx_from

    Onchain.Address.equal?(transfer.from, expected) or
      (Onchain.Address.equal?(tx_from, expected) and settlement_sender?(transfer.from, senders))
  end

  defp settlement_sender?(from, senders) do
    Enum.any?(senders, &Onchain.Address.equal?(from, &1))
  end

  defp hash_sender_policy(hash, rpc_url, config) do
    settlement_sender_policy(config, fn swappers ->
      with {:ok, from} <- rpc_fetch_transaction_from(hash, rpc_url, rpc_options(config)) do
        {:ok, %{transaction_sender: from, settlement_senders: swappers}}
      end
    end)
  end

  defp transaction_sender_policy(tx, config) do
    settlement_sender_policy(config, fn swappers ->
      case Transaction.sender(tx) do
        {:ok, sender} -> {:ok, %{transaction_sender: sender, settlement_senders: swappers}}
        {:error, reason} -> {:error, Errors.new(:verification_failed, reason)}
      end
    end)
  end

  defp settlement_sender_policy(config, fun) do
    if machine_token_enabled?(config) do
      resolve_settlement_sender(config["chain_id"] || @moderato_chain_id, fun)
    else
      {:ok, nil}
    end
  end

  defp resolve_settlement_sender(chain_id, fun) do
    case MachineToken.deployments(chain_id) do
      [] -> {:error, Errors.new(:verification_failed, "Machine tokens are not supported on chain ID #{chain_id}")}
      deployments -> fun.(Enum.map(deployments, & &1.swapper))
    end
  end

  # `eth_call` of the same final-envelope request eth_simulateV1 receives,
  # including the signed gas limit, nonce, fees and fee token (mppx fee-payer.ts
  # `sponsoredSimulationTransaction`). Without `gas` the node would execute under
  # its own allowance and accept an underfunded envelope; with it, Moderato
  # answers -32003 "out of gas" (observed live). A revert (JSON-RPC code 3) is
  # rejected; any other failure fails closed.
  defp simulate_with_eth_call(raw_hex, rpc_url, config) do
    with {:ok, tx} <- Transaction.deserialize(raw_hex),
         {:ok, request} <- Transaction.simulate_request(tx) do
      case rpc_json_request("eth_call", [request, "latest"], rpc_url, rpc_options(config)) do
        {:ok, result} when is_binary(result) -> :ok
        {:error, %{"code" => 3}} -> {:error, Errors.new(:verification_failed, @simulation_rejected_detail)}
        _other -> {:error, Errors.new(:internal_payment_error, @internal_payment_error_detail)}
      end
    else
      _error -> {:error, Errors.new(:internal_payment_error, @internal_payment_error_detail)}
    end
  end

  defp rpc_json_request(method, params, rpc_url, opts) do
    body = Jason.encode!(%{"jsonrpc" => "2.0", "method" => method, "params" => params, "id" => 1})
    request = [url: rpc_url, method: :post, headers: [{"content-type", "application/json"}], body: body]

    case Req.request(request, Keyword.get(opts, :req_options, [])) do
      {:ok, %Req.Response{status: status, body: %{"result" => result}}} when status in 200..299 -> {:ok, result}
      {:ok, %Req.Response{body: %{"error" => error}}} -> {:error, error}
      other -> {:error, other}
    end
  end

  # onchain_tempo's receipt parser drops `from` (RPC.parse_receipt keeps only
  # status/logs). Machine-token hash verification needs the transaction sender
  # to bind swapper-emitted TransferWithMemo logs to the payer — fetch it from
  # eth_getTransactionByHash over the same Req options as the other Tempo RPCs.
  defp rpc_fetch_transaction_from(hash, rpc_url, opts) do
    req_options = Keyword.get(opts, :req_options, [])

    body =
      Jason.encode!(%{
        "jsonrpc" => "2.0",
        "method" => "eth_getTransactionByHash",
        "params" => [hash],
        "id" => 1
      })

    result =
      Req.request(
        [
          url: rpc_url,
          method: :post,
          headers: [{"content-type", "application/json"}],
          body: body
        ],
        req_options
      )

    case result do
      {:ok, %Req.Response{status: status, body: %{"result" => %{"from" => from}}}}
      when status in 200..299 and is_binary(from) ->
        {:ok, from}

      {:ok, %Req.Response{status: status, body: %{"result" => nil}}} when status in 200..299 ->
        {:error, Errors.new(:verification_failed, "Transaction not found on-chain")}

      {:error, _exception} ->
        {:error, Errors.new(:internal_payment_error, @internal_payment_error_detail)}

      {:ok, %Req.Response{}} ->
        {:error, Errors.new(:internal_payment_error, @internal_payment_error_detail)}
    end
  end

  defp select_counted_transfer(counted, config, memo_policy) do
    counted
    |> Enum.reduce_while(nil, fn transfer, bound ->
      case memo_binding(Map.fetch(transfer, :memo), config) do
        :foreign -> {:halt, :foreign}
        :bound -> {:cont, bound || transfer}
        _unbound -> {:cont, bound}
      end
    end)
    |> selected_transfer(counted, memo_policy)
  end

  defp selected_transfer(:foreign, _counted, _memo_policy), do: nil
  defp selected_transfer(nil, counted, :optional), do: List.first(counted)
  defp selected_transfer(selected, _counted, _memo_policy), do: selected

  defp check_call_memo(payment, config, store, hash) do
    with :ok <- check_transaction_memo_context(config, transaction_memo_policy(false, config)) do
      case memo_binding(Map.fetch(payment, :memo), config) do
        :bound -> :ok
        :foreign -> unbound_call_memo()
        :none -> check_unattributed_call(config, store, hash)
      end
    end
  end

  defp check_transaction_memo_context(%{"challenge_id" => id, "realm" => realm}, _policy)
       when is_binary(id) and id != "" and is_binary(realm) and realm != "", do: :ok

  defp check_transaction_memo_context(config, :optional) do
    if is_nil(config["challenge_id"]) and is_nil(config["realm"]), do: :ok, else: unbound_call_memo()
  end

  defp check_transaction_memo_context(_config, :required), do: unbound_call_memo()

  defp check_unattributed_call(%{"challenge_digest" => digest}, _store, _hash) when not is_nil(digest),
    do: unbound_call_memo()

  defp check_unattributed_call(config, store, hash) do
    if fee_payer_enabled?(config) do
      :ok
    else
      case broadcast_state(store, hash, config) do
        :own -> :ok
        :none -> unbound_call_memo()
        :fault -> {:error, Errors.new(:internal_payment_error, @internal_payment_error_detail)}
      end
    end
  end

  defp unbound_call_memo, do: {:error, Errors.new(:verification_failed, "Payment memo is not bound to this challenge")}

  defp memo_binding({:ok, memo}, config) do
    with {:ok, bytes} <- decode_memo(memo),
         {:ok, server, nonce} <- decode_attribution_parts(bytes) do
      attribution_binding(server, nonce, config)
    else
      _not_attribution -> :none
    end
  end

  defp memo_binding(:error, _config), do: :none

  defp attribution_binding(server, nonce, %{"challenge_id" => id, "realm" => realm})
       when is_binary(id) and is_binary(realm) do
    bound? =
      server == binary_part(Onchain.Hash.keccak(realm), 0, @attribution_server_fingerprint_length) and
        nonce == binary_part(Onchain.Hash.keccak(id), 0, @attribution_nonce_length)

    if bound?, do: :bound, else: :foreign
  end

  defp attribution_binding(_server, _nonce, _config), do: :foreign

  defp decode_attribution_parts(<<@attribution_tag, @attribution_version, rest::binary>>) do
    server = binary_part(rest, 0, @attribution_server_fingerprint_length)
    nonce_offset = @attribution_server_fingerprint_length + @attribution_client_fingerprint_length
    nonce = binary_part(rest, nonce_offset, @attribution_nonce_length)

    {:ok, server, nonce}
  end

  defp decode_attribution_parts(_bytes), do: :error

  defp decode_memo(memo) when is_binary(memo) do
    case Base.decode16(Hex.strip_0x(memo), case: :mixed) do
      {:ok, <<_::binary-size(@attribution_memo_length)>> = bytes} -> {:ok, bytes}
      _ -> :error
    end
  end

  defp decode_memo(_memo), do: :error
end
