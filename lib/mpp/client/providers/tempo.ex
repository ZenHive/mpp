defmodule MPP.Client.Providers.Tempo do
  @moduledoc """
  Built-in Tempo charge provider.

  The provider parses a Tempo charge challenge, verifies that the configured
  RPC is serving the advertised chain, and signs either a TIP-20
  `transferWithMemo` or, when the challenge advertises `machineTokenEnabled`,
  the canonical `[approve, swapTo]` machine-token settlement route. It returns
  a transaction credential for the server to broadcast.

  Configuration is explicit:

    * `:private_key` — required 32-byte private key, raw or hex encoded
    * `:rpc_url` — required Tempo JSON-RPC URL
    * `:expected_chain_id` — optional chain pin, enforced on the charge and
      subscription paths alike: an advertised `chainId` that disagrees with it
      is refused before any RPC or wallet call
    * `:expected_recipients` — optional allowlist of payment recipients.
      When set, both the primary `recipient` and every `methodDetails.splits`
      recipient must be in the list (case-insensitive / checksum-agnostic).
      A list that does not include the challenge's primary recipient is
      rejected before any signing.
    * `:currencies` — optional allowlist of TIP-20 currency addresses the
      provider pays in (case-insensitive). A charge in another currency is
      `{:error, {:currency_not_allowed, currency}}`; an empty list refuses
      every charge. Required with `:max_amount` and `:max_atomic_amount`,
      which are denominated in the challenge currency.
    * `:max_atomic_amount` — optional per-charge cap in base units of the
      challenge currency (a non-negative integer or a string of digits, below
      2^256). A larger charge is `{:error, :amount_exceeds_max_atomic_amount}`.
    * `:max_amount` — optional per-charge cap in display units (`"1.5"`),
      parsed with `:decimals`, which it requires because a challenge does not
      carry the currency's decimals. A value with more fractional digits than
      `:decimals` is a config error, never rounded. A larger charge is
      `{:error, :amount_exceeds_max_amount}`.
    * `:client_id` — optional attribution client identifier
    * `:machine_token_deployment` — `:mach` (default) or `:machine_usd` for
      servers that only accept the legacy route. `machineTokenEnabled` alone
      does not advertise which deployment a server accepts.
    * `:fee_token` — optional fee token for a transaction the payer pays gas
      for. Unset, the provider picks one (see "Fee token" below).
    * `:req_options` — optional Req options for the chain-ID check

  Transaction tuning options accepted by `onchain_tempo` (`:gas_limit`,
  `:nonce`, `:nonce_key`, `:valid_before`, and `:valid_after`) may also be
  supplied. Charge transactions use Tempo's expiring nonce lane by default.
  `validBefore` is an exclusive whole-second bound, so it is capped at the
  second after the challenge `expires` (an expiry of `08:00:10.5Z` or
  `08:00:10Z` caps it at `08:00:11`), which keeps the transaction valid as
  long as the challenge (mppx #1042, mpp-rs #630). A caller-supplied
  `:valid_before` is capped the same way (mpp-rs #470): `0` means "unset" and
  becomes that cap rather than an uncapped envelope.

  Non-zero charges always produce a `type="transaction"` (pull) credential.
  A challenge whose `methodDetails.supportedModes` is present and does not
  list `"pull"` is declined before any RPC or signing (mpp-rs #455 / #470).
  Offers that request split transfers are declined because this provider builds
  a single-recipient payment. Challenge selection checks these constraints and
  the configured chain, recipient, currency and amount limits before choosing
  an offer, and `pay/2` checks them again before any RPC call or signature.
  Zero-amount charges use `type="proof"` and ignore `supportedModes`.
  The payment memo is `methodDetails.memo` when the challenge sets one (a
  `0x`-prefixed 32-byte hex value; anything else is `{:error, :invalid_memo}`),
  and the attribution memo for the challenge otherwise.

  ## Zero-amount proof realm

  A `type="proof"` credential authenticates the payer at the challenge
  `realm`, so the provider signs one only when that realm belongs to the
  server the credential is sent to. Two config keys control this:

    * `:request_url` — the URL the credential will be sent to. Transports
      supply it through the pay context (`MPP.Client.Req` does so
      automatically via `MPP.Client.MultiProvider.pay/3`); a WebSocket caller
      passes its `ws://` / `wss://` URL, which is compared as the matching
      `http://` / `https://` origin. Absent or `nil` means the transport has
      no origin (MCP, bare JSON-RPC).
    * `:trusted_tempo_proof_realms` — optional caller-pinned trust. A map
      `%{"https://api.example.com" => "MPP Payment"}` (or a list of
      `{origin, realm}` tuples) allows that realm from that HTTP origin. Bare
      realm strings in a list (`["MPP Payment"]`) are trusted only on
      transports without an origin. Origins compare scheme, host, and port
      (default ports elided, path ignored); realms compare exactly.

  With a request URL, the proof is signed when the realm equals the URL
  hostname (ASCII case-insensitive, port ignored) or an origin pin lists the
  realm. Without one, the realm must be listed as a bare trusted realm.
  Otherwise `pay/2` returns
  `{:error, {:untrusted_proof_realm, realm, origin_or_nil}}` before any RPC
  call or signature. The same rule applies to the `presenterSignature` added
  to a transaction credential when the challenge advertises
  `presenterBinding`, since it signs the same proof. Other non-zero charges
  are unaffected.

  Under client spending limits (`MPP.Client.Spend`, which pays with
  `spend_checked: true`), a `machineTokenEnabled` charge is paid as a plain
  transfer of the charge currency: the limit counted that currency, and the
  machine-token route would debit MACH. A charge whose `methodDetails` name no
  `chainId` is refused as `{:error, :chain_id_required}`: the limit counts an
  asset on the chain the challenge names.

  ## Fee token

  A sponsored charge (`methodDetails.feePayer`) leaves the fee token to the
  fee payer. Otherwise the payer pays gas, and `:fee_token` names the token.
  Without `:fee_token`, gas is paid in the charge currency. When that currency
  is one of the default fee tokens
  (`MPP.Methods.Tempo.FeePayerPolicy.default_allowed_fee_tokens/1`: OUSD, the
  chain's default currency, pathUSD) and the charge is a plain transfer, the
  provider reads the payer's balance of it: a balance below the charge amount
  plus a gas budget of 50,000 base units (0.05 USD) switches gas to the first
  other default fee token whose balance covers that budget. A balance that
  cannot be read, or no other token with enough balance, keeps the charge
  currency. This follows mppx `payerFeeToken`
  (`src/tempo/internal/fee-token.ts`); the provider does not read the payer's
  on-chain fee-token preference.

  MACH is recipient-restricted and cannot pay fees. A charge the payer funds
  with MACH (the `:mach` machine-token route, or a charge whose currency is
  MACH) pays gas in a default fee token instead: the first whose balance
  covers the gas budget, else the largest balance (the budget is an estimate,
  so a smaller balance may still pay). pathUSD is used instead when its own
  balance cannot be read, or when no token is funded; if pathUSD then reads as
  zero, the first token whose balance could not be read is used. This follows
  mppx `resolveFeeToken` (`src/tempo/internal/fee-token.ts`) and mpp-rs
  `resolve_fee_token` (`src/protocol/methods/tempo/fee_token.rs`) for a
  machine-token charge.
  The `:machine_usd` route keeps the charge currency.

  ## Pre-signing simulation

  Before signing a non-zero charge the provider simulates the calls from the
  payer with one `eth_call`. A revert the transaction would also hit on chain
  stops the payment with nothing signed:

    * `{:error, {:spending_limit_exceeded, %{account: address}}}` — the
      signing access key has less spending limit left than the payment needs
    * `{:error, {:insufficient_balance, %{reason: text, available: units, required: units, token: address}}}`
      — the account holds too little of `token`

  Any other failed simulation (another revert, a node error, a node that
  cannot be reached) is `{:error, {:simulation_failed, reason}}`, where
  `reason` is the JSON-RPC error object, the HTTP status, or the transport
  error. Only a simulation that succeeds is signed. A challenge that expires
  while the payment is simulated and built is `{:error, :payment_expired}`.

  ## MACH shortfall

  On Tempo mainnet, a charge that advertises `machineTokenEnabled` and is paid
  with the default `:mach` deployment first reads the account's MACH balance.
  When it is below the charge amount, `pay/2` signs nothing and returns
  `{:error, {:insufficient_balance, %{reason: text, funding_url: url, shortfall: units}}}`,
  where `funding_url` is the Tempo Wallet page that sells the missing MACH
  (`MPP.Methods.Tempo.MachineToken.funding_url/3`). A balance that cannot be
  read does not stop the payment.
  """

  use MPP.Client.PaymentProvider

  alias MPP.Challenge
  alias MPP.Client.PaymentProvider
  alias MPP.Client.Providers.Shared
  alias MPP.Client.Providers.Tempo.ProofRealm
  alias MPP.Client.Providers.Tempo.Simulation
  alias MPP.Credential
  alias MPP.DID
  alias MPP.Intents.Charge
  alias MPP.Intents.Subscription
  alias MPP.Methods.Shared, as: MethodShared
  alias MPP.Methods.Tempo.FeePayerPolicy
  alias MPP.Methods.Tempo.KeyAuthorization
  alias MPP.Methods.Tempo.MachineToken
  alias MPP.Methods.Tempo.Proof
  alias Onchain.Address
  alias Onchain.ERC20
  alias Onchain.Recover
  alias Onchain.RPC
  alias Onchain.Signer
  alias Onchain.Signer.Secp256k1
  alias Onchain.Tempo.TIP20
  alias Onchain.Tempo.Transaction
  alias Onchain.Tempo.Transaction.Builder

  @attribution_version 1
  @tag_bytes 4
  @memo_bytes 32
  @server_fingerprint_bytes 10
  @client_fingerprint_bytes 10
  @challenge_nonce_bytes 7
  @memo_bytes 32
  @bits_per_byte 8
  @signature_component_bits 256
  @uint256_limit 2 ** 256
  @recovery_id_offset 27
  @expiring_nonce_key :binary.decode_unsigned(:binary.copy(<<0xFF>>, @memo_bytes))
  @expiring_validity_seconds 25
  @transaction_option_keys ~w(gas_limit nonce nonce_key valid_before valid_after)a
  # mppx `defaultFeeBudget` (refs/mppx/src/tempo/internal/fee-token.ts:55): gas
  # budget, in base units of a 6-decimal stablecoin, assumed for a transaction
  # that is not built yet. Equals the default fee-payer policy's total fee cap.
  @default_fee_budget 50_000

  @doc "Returns true for Tempo charge and subscription challenges."
  @impl PaymentProvider
  @spec supports?(String.t(), String.t(), map()) :: boolean()
  def supports?("tempo", "charge", _config), do: true
  def supports?("tempo", "subscription", _config), do: true
  def supports?(_method, _intent, _config), do: false

  @doc "The method and intent pairs this provider pays."
  @impl PaymentProvider
  @spec supported_kinds() :: [{String.t(), String.t()}]
  def supported_kinds, do: [{"tempo", "charge"}, {"tempo", "subscription"}]

  @doc "Checks charge terms and provider policy during offer selection, without RPC or signing."
  @impl PaymentProvider
  @spec supports_challenge?(Challenge.t(), map()) :: boolean()
  def supports_challenge?(%Challenge{method: "tempo", intent: "charge"} = challenge, config) do
    check_charge(challenge, config, :payment) == :ok
  end

  def supports_challenge?(%Challenge{method: "tempo", intent: "subscription"}, _config), do: true
  def supports_challenge?(%Challenge{}, _config), do: false

  @doc "Recognizes an issued credential for reconciliation, including after its challenge expired."
  @impl PaymentProvider
  @spec supports_credential?(Credential.t(), map()) :: boolean()
  def supports_credential?(%Credential{challenge: %Challenge{method: "tempo", intent: "charge"} = challenge}, config) do
    check_charge(challenge, config, :reconciliation) == :ok
  end

  def supports_credential?(%Credential{challenge: challenge}, config), do: supports_challenge?(challenge, config)

  @doc "Says why offer selection skips a challenge, or nil when this provider pays it."
  @impl PaymentProvider
  @spec rejection_reason(Challenge.t(), map()) :: String.t() | nil
  def rejection_reason(%Challenge{method: "tempo", intent: "charge"} = challenge, config) do
    case check_charge(challenge, config, :payment) do
      :ok -> nil
      {:error, reason} -> describe_rejection(reason, challenge, config)
    end
  end

  def rejection_reason(%Challenge{method: method, intent: intent}, config) do
    if !supports?(method, intent, config), do: "the Tempo provider does not pay #{method}.#{intent}"
  end

  # Currency and cap wording follows mpp-rs `policy_rejection`
  # (refs/mpp-rs/src/client/tempo/provider.rs:865-903).
  defp describe_rejection({:currency_not_allowed, currency}, _challenge, config) do
    allowed = if config.currencies == [], do: "none", else: Enum.join(config.currencies, ", ")
    "currency #{currency} is not one of the client's currencies: #{allowed}"
  end

  defp describe_rejection(:amount_exceeds_max_atomic_amount, challenge, config),
    do: "amount #{charge_amount(challenge)} exceeds the client's max atomic amount #{config.max_atomic_amount}"

  defp describe_rejection(:amount_exceeds_max_amount, challenge, config) do
    "amount #{charge_amount(challenge)} (base units) exceeds the client's max amount " <>
      "#{config.max_amount} (#{config.decimals} decimals)"
  end

  defp describe_rejection({:chain_id_mismatch, expected, advertised}, _challenge, _config),
    do: "chain ID mismatch: expected #{expected}, got #{advertised}"

  defp describe_rejection({:unexpected_primary_recipient, recipient}, _challenge, _config),
    do: "unexpected primary recipient: #{inspect(recipient)}"

  defp describe_rejection({:unexpected_split_recipient, recipient}, _challenge, _config),
    do: "unexpected split recipient: #{inspect(recipient)}"

  defp describe_rejection({problem, key}, _challenge, _config) when problem in [:missing_config, :invalid_config],
    do: "the Tempo provider has no valid #{inspect(key)} configured"

  defp describe_rejection(reason, challenge, _config) when reason in [:invalid_chain_id, :chain_id_required] do
    {:ok, charge} = Shared.decode_charge_request(challenge)

    case {charge.method_details["chainId"], reason} do
      {nil, :invalid_chain_id} -> "the challenge names no chain and the client pins none"
      {nil, :chain_id_required} -> "the challenge names no chain, which a spending limit requires"
      {chain_id, _reason} -> "the challenge's chain ID #{inspect(chain_id)} is invalid"
    end
  end

  defp describe_rejection(reason, _challenge, _config) do
    case reason do
      :unsupported_splits ->
        "this client does not pay split transfers"

      :unsupported_pull_mode ->
        "the server does not accept a pull payment, the only mode this client sends"

      :unsupported_machine_token_chain ->
        "machine-token payment is not available for this chain and currency"

      :payment_expired ->
        "the challenge has expired"

      expiring when expiring in [:sponsored_challenge_expiring, :sponsored_validity_too_short] ->
        "too little validity is left for a sponsored payment"

      _malformed ->
        "the challenge's charge terms are invalid"
    end
  end

  defp charge_amount(challenge) do
    {:ok, charge} = Shared.decode_charge_request(challenge)
    charge.amount
  end

  defp check_charge(%Challenge{id: id, realm: realm} = challenge, config, purpose)
       when is_binary(id) and is_binary(realm) and is_map(config) do
    with {:ok, charge} <- Shared.decode_charge_request(challenge),
         {:ok, provider} <- parse_config(config),
         {:ok, payment} <- prepare_charge(challenge, charge, provider, config) do
      if purpose == :reconciliation, do: :ok, else: ensure_payable_now(challenge, payment, provider)
    end
  end

  defp check_charge(_challenge, _config, _purpose), do: {:error, :invalid_challenge}

  defp ensure_payable_now(challenge, payment, provider) do
    with :ok <- Shared.validate_expiration(challenge.expires) do
      if payment.amount == 0 or payment.details["feePayer"] != true,
        do: :ok,
        else: ensure_sponsorable(challenge, valid_before(challenge, provider.transaction_options[:valid_before]))
    end
  end

  @doc "Pays a Tempo charge or authorizes a Tempo subscription challenge."
  @impl PaymentProvider
  @spec pay(Challenge.t(), map()) :: {:ok, Credential.t()} | {:error, term()}
  def pay(%Challenge{intent: "subscription"} = challenge, config) when is_map(config) do
    with {:ok, subscription} <- Shared.parse_subscription(challenge, "tempo"),
         {:ok, wallet_rpc_url} <- Shared.required_config(config, :wallet_rpc_url),
         {:ok, details} <- subscription_method_details(subscription),
         {:ok, expected_chain_id} <- optional_chain_id(config[:expected_chain_id]),
         {:ok, chain_id} <- resolve_chain_id(details, expected_chain_id),
         {:ok, access_key, key_type} <- subscription_access_key(details),
         {:ok, params} <-
           KeyAuthorization.wallet_params(subscription,
             access_key: access_key,
             key_type: key_type,
             challenge_id: challenge.id
           ),
         {:ok, authorization} <- authorize_access_key(wallet_rpc_url, params, config[:req_options]),
         :ok <-
           KeyAuthorization.verify(authorization, subscription,
             chain_id: chain_id,
             access_key: access_key,
             key_type: key_type,
             challenge_expires: challenge.expires,
             challenge_id: challenge.id
           ) do
      {:ok,
       %Credential{
         challenge: challenge,
         payload: %{"type" => "keyAuthorization", "signature" => KeyAuthorization.serialize(authorization)},
         source: DID.evm_did(authorization.source, chain_id)
       }}
    end
  end

  def pay(%Challenge{} = challenge, config) when is_map(config) do
    with {:ok, charge} <- Shared.parse_charge(challenge, "tempo"),
         {:ok, provider} <- parse_config(config),
         {:ok, payment} <- prepare_charge(challenge, charge, provider, config),
         :ok <-
           ensure_proof_realm(
             challenge,
             payment.amount,
             payment.details,
             config[:request_url],
             provider.trusted_proof_realms
           ),
         :ok <- pin_rpc_chain(payment.chain_id, provider),
         {:ok, address} <- Signer.address_from_key(provider.private_key) do
      create_credential(challenge, payment, address, provider)
    end
  end

  def pay(%Challenge{}, _config), do: {:error, {:invalid_config, :expected_map}}

  defp prepare_charge(challenge, charge, provider, config) do
    details = debit_charge_currency(charge.method_details || %{}, config)

    with {:ok, amount} <- parse_amount(charge.amount),
         :ok <- ensure_counted_chain(details, config),
         resolved_chain = resolve_chain_id(details, provider.expected_chain_id),
         :ok <- refuse_chain_mismatch(resolved_chain),
         :ok <- ensure_allowed_currency(charge.currency, provider.currencies),
         :ok <- ensure_pull_supported(amount, details),
         :ok <- pin_recipients(charge, details, provider.expected_recipients),
         :ok <- ensure_within_caps(amount, provider),
         :ok <- ensure_single_recipient(details),
         {:ok, chain_id} <- resolved_chain,
         {:ok, calls} <- prepare_calls(challenge, charge, details, amount, chain_id, provider) do
      {:ok, %{amount: amount, charge: charge, details: details, chain_id: chain_id, calls: calls}}
    end
  end

  # mppx `assertChallengePolicy` (refs/mppx/src/tempo/client/Charge.ts:1744-1835)
  # and mpp-rs `check_policy` (refs/mpp-rs/src/client/tempo/provider.rs:630-675):
  # the chain pin, then the currency allowlist, then the raw cap, then the
  # display-unit cap. Only a chain that contradicts the pin is refused first; a
  # missing or malformed one is reported after those checks.
  defp refuse_chain_mismatch({:error, {:chain_id_mismatch, _expected, _advertised}} = error), do: error
  defp refuse_chain_mismatch(_resolved_chain), do: :ok

  defp ensure_allowed_currency(_currency, nil), do: :ok

  defp ensure_allowed_currency(currency, allowed) do
    if is_binary(currency) and String.downcase(currency) in allowed,
      do: :ok,
      else: {:error, {:currency_not_allowed, currency}}
  end

  defp ensure_within_caps(amount, %{max_atomic_amount: max}) when is_integer(max) and amount > max,
    do: {:error, :amount_exceeds_max_atomic_amount}

  defp ensure_within_caps(amount, %{max_amount: max}) when is_integer(max) and amount > max,
    do: {:error, :amount_exceeds_max_amount}

  defp ensure_within_caps(_amount, _provider), do: :ok

  defp ensure_single_recipient(%{"splits" => splits}) when not is_nil(splits), do: {:error, :unsupported_splits}
  defp ensure_single_recipient(_details), do: :ok

  defp prepare_calls(_challenge, _charge, _details, 0, _chain_id, _provider), do: {:ok, []}

  defp prepare_calls(challenge, charge, details, amount, chain_id, provider) do
    with {:ok, memo} <- payment_memo(challenge, details, provider.client_id) do
      payment_calls(charge, details, amount, chain_id, memo, provider.machine_token_deployment)
    end
  end

  # Spending limits counted the charge currency, so the payment debits only
  # that: never MACH (mppx tempo/client/Charge.ts).
  defp debit_charge_currency(details, %{spend_checked: true}), do: Map.delete(details, "machineTokenEnabled")
  defp debit_charge_currency(details, _config), do: details

  # A limit counts an asset on the chain the challenge names; `:chain_id`
  # alone would pay on a chain the limit never saw.
  defp ensure_counted_chain(%{"chainId" => chain_id}, %{spend_checked: true}) when is_integer(chain_id) and chain_id > 0,
    do: :ok

  defp ensure_counted_chain(_details, %{spend_checked: true}), do: {:error, :chain_id_required}
  defp ensure_counted_chain(_details, _config), do: :ok

  @doc false
  @spec broadcast_hash(Credential.t()) :: String.t() | nil
  def broadcast_hash(%Credential{
        challenge: %Challenge{method: "tempo", intent: "charge"},
        payload: %{"type" => type, "hash" => hash}
      })
      when type in ["hash", "zone"] and is_binary(hash) and hash != "", do: hash

  def broadcast_hash(%Credential{}), do: nil

  # A push credential carries the broadcast hash. A pull credential's hash is
  # final only for a sender-signed 0x76 transaction in canonical bytes that no
  # fee payer still has to co-sign (mppx `tempo/client/Charge.ts` `transactionHash`).
  @impl PaymentProvider
  def transaction_hash(%Credential{payload: %{"type" => "hash", "hash" => "0x" <> digits = hash}}, _config)
      when byte_size(digits) == 64 do
    if MPP.Hex.hex_string?(digits), do: hash
  end

  def transaction_hash(%Credential{payload: %{"type" => "transaction", "signature" => "0x76" <> _rest = raw}}, _config) do
    with {:ok, %Transaction{signature: signature} = tx} when not is_nil(signature) <- Transaction.deserialize(raw),
         false <- Transaction.has_fee_payer_placeholder?(tx),
         {:ok, canonical} <- Transaction.serialize(tx),
         true <- String.downcase(canonical) == String.downcase(raw),
         {:ok, bytes} <- Base.decode16(binary_part(raw, 2, byte_size(raw) - 2), case: :mixed) do
      "0x" <> Base.encode16(Onchain.Hash.keccak(bytes), case: :lower)
    else
      _other -> nil
    end
  end

  def transaction_hash(%Credential{}, _config), do: nil

  defp machine_token_deployment(name) when name in [nil, :mach, :machine_usd], do: :ok
  defp machine_token_deployment(_name), do: {:error, {:invalid_config, :machine_token_deployment}}

  defp parse_config(config) do
    with :ok <- machine_token_deployment(config[:machine_token_deployment]),
         {:ok, private_key} <- private_key(config[:private_key]),
         {:ok, rpc_url} <- Shared.required_config(config, :rpc_url),
         {:ok, req_options} <- req_options(config[:req_options]),
         {:ok, expected_chain_id} <- optional_chain_id(config[:expected_chain_id]),
         {:ok, expected_recipients} <- expected_recipients(config[:expected_recipients]),
         {:ok, client_id} <- optional_string(config[:client_id], :client_id),
         {:ok, currencies} <- currencies(config[:currencies]),
         {:ok, max_atomic_amount} <- max_atomic_amount(config[:max_atomic_amount]),
         {:ok, max_amount} <- max_amount(config[:max_amount], config[:decimals]),
         :ok <- require_currencies_for_caps(currencies, max_atomic_amount, max_amount),
         {:ok, trusted_proof_realms} <- trusted_proof_realms(config[:trusted_tempo_proof_realms]) do
      {:ok,
       %{
         private_key: private_key,
         rpc_url: rpc_url,
         expected_chain_id: expected_chain_id,
         expected_recipients: expected_recipients,
         client_id: client_id,
         currencies: currencies,
         max_atomic_amount: max_atomic_amount,
         max_amount: max_amount,
         trusted_proof_realms: trusted_proof_realms,
         fee_token: config[:fee_token],
         machine_token_deployment: config[:machine_token_deployment] || :mach,
         req_options: req_options,
         transaction_options: Map.take(config, @transaction_option_keys)
       }}
    end
  end

  defp create_credential(challenge, %{amount: 0, chain_id: chain_id}, address, provider) do
    with {:ok, signature} <- proof_signature(challenge, chain_id, address, provider.private_key) do
      {:ok,
       %Credential{
         challenge: challenge,
         payload: %{"type" => "proof", "signature" => signature},
         source: DID.evm_did(address, chain_id)
       }}
    end
  end

  defp create_credential(challenge, %{chain_id: chain_id, details: details} = payment, address, provider) do
    with :ok <- ensure_machine_token_funded(details, payment.amount, chain_id, address, provider),
         {:ok, signature} <- build_transaction(payment, challenge, address, provider),
         {:ok, payload} <-
           transaction_payload(signature, challenge, details, chain_id, address, provider.private_key) do
      {:ok,
       %Credential{
         challenge: challenge,
         payload: payload,
         source: DID.evm_did(address, chain_id)
       }}
    end
  end

  # A machine-token charge is paid through the MACH route only, so an account
  # short of MACH cannot pay it. On Tempo mainnet that is reported with the
  # MACH onramp link before anything is signed; elsewhere, and when the
  # balance cannot be read, the payment proceeds.
  defp ensure_machine_token_funded(
         %{"machineTokenEnabled" => true},
         amount,
         chain_id,
         address,
         %{machine_token_deployment: :mach} = provider
       ) do
    rpc_opts = [rpc_url: provider.rpc_url, req_options: provider.req_options]

    case MachineToken.shortfall(chain_id, address, amount, rpc_opts) do
      {:ok, shortfall} -> {:error, {:insufficient_balance, shortfall}}
      :none -> :ok
    end
  end

  defp ensure_machine_token_funded(_details, _amount, _chain_id, _address, _provider), do: :ok

  defp payment_calls(charge, %{"machineTokenEnabled" => true}, amount, chain_id, memo, deployment) do
    with {:ok, _currency} <- Address.validate(charge.currency),
         {:ok, _recipient} <- Address.validate(charge.recipient) do
      machine_token_calls(chain_id, charge.currency, amount, charge.recipient, memo, deployment)
    end
  end

  defp payment_calls(charge, _details, amount, _chain_id, memo, _deployment) do
    with {:ok, token} <- Address.validate(charge.currency),
         {:ok, recipient} <- Address.validate(charge.recipient) do
      {:ok, [%{to: token, value: 0, input: TIP20.transfer_with_memo_calldata(recipient, amount, memo)}]}
    end
  end

  defp machine_token_calls(chain_id, currency, amount, recipient, memo, deployment) do
    case MachineToken.settlement_calls(chain_id, currency, amount, recipient, memo, deployment) do
      {:ok, calls} -> {:ok, calls}
      :error -> {:error, :unsupported_machine_token_chain}
    end
  end

  defp build_transaction(%{calls: calls, details: details, chain_id: chain_id} = payment, challenge, address, provider) do
    valid_before = valid_before(challenge, provider.transaction_options[:valid_before])

    opts =
      provider.transaction_options
      |> Map.put_new(:nonce, 0)
      |> Map.put_new(:nonce_key, @expiring_nonce_key)
      |> Map.put(:valid_before, valid_before)
      |> Map.merge(%{
        private_key: provider.private_key,
        calls: calls,
        chain_id: chain_id,
        rpc_url: provider.rpc_url
      })
      |> Map.to_list()

    simulation = [
      rpc_url: provider.rpc_url,
      req_options: provider.req_options,
      nonce_key: opts[:nonce_key],
      valid_before: valid_before
    ]

    if details["feePayer"] == true do
      # Simulating and building go over RPC, so the floor is checked before and after.
      with :ok <- ensure_sponsorable(challenge, valid_before),
           :ok <- Simulation.check(calls, address, simulation),
           {:ok, _signed} = built <- Builder.build_fee_payer_multicall(opts),
           :ok <- ensure_sponsorable(challenge, valid_before) do
        built
      end
    else
      # Simulating, reading balances and building go over RPC and can outlast the challenge.
      with :ok <- Simulation.check(calls, address, simulation),
           fee_token = provider.fee_token || payer_fee_token(payment, address, provider),
           {:ok, _signed} = built <- Builder.build_signed_multicall(Keyword.put(opts, :fee_token, fee_token)),
           :ok <- Shared.validate_expiration(challenge.expires) do
        built
      end
    end
  end

  # mppx `payerFeeToken` (refs/mppx/src/tempo/internal/fee-token.ts:126-138):
  # gas in the payment currency needs the amount plus gas, so a payer short of
  # both pays gas in the first other default fee token that covers the budget.
  defp payer_fee_token(
         %{details: details, charge: %Charge{currency: currency}, chain_id: chain_id} = payment,
         address,
         provider
       ) do
    rpc_opts = [rpc_url: provider.rpc_url, req_options: provider.req_options]

    cond do
      MachineToken.mach?(chain_id, currency) -> mach_fee_token(chain_id, address, rpc_opts)
      details["machineTokenEnabled"] != true -> currency_fee_token(payment, address, rpc_opts)
      provider.machine_token_deployment == :mach -> mach_fee_token(chain_id, address, rpc_opts)
      # The machineUSD route debits machineUSD, not the currency, and keeps it.
      true -> currency
    end
  end

  # MACH is recipient-restricted and cannot pay fees, so a charge the payer
  # funds with MACH pays gas in a default fee token: the first whose balance
  # covers the gas budget, else the largest balance, because the budget is only
  # an estimate and a smaller balance may still pay. pathUSD, the last default
  # fee token, wins over a balance below the budget only when its own balance
  # could not be read. With nothing funded it is the fallback, unless it read
  # as zero while another token could not be read (mppx `resolveFeeToken` with
  # `minBalanceIsEstimate`, refs/mppx/src/tempo/internal/fee-token.ts:226-266;
  # mpp-rs `resolve_fee_token` with `min_balance_is_estimate`,
  # refs/mpp-rs/src/protocol/methods/tempo/fee_token.rs:95-146).
  defp mach_fee_token(chain_id, address, rpc_opts) do
    fee_tokens = FeePayerPolicy.default_allowed_fee_tokens(chain_id)
    path_usd = List.last(fee_tokens)

    scan =
      Enum.reduce_while(fee_tokens, {nil, 0, []}, fn token, {largest, most, unread} ->
        case fee_token_balance(token, address, rpc_opts) do
          {:ok, balance} when balance >= @default_fee_budget -> {:halt, token}
          {:ok, balance} when balance > most -> {:cont, {token, balance, unread}}
          {:ok, _not_larger} -> {:cont, {largest, most, unread}}
          :error -> {:cont, {largest, most, unread ++ [token]}}
        end
      end)

    case scan do
      {largest, _most, unread} -> if path_usd in unread, do: path_usd, else: largest || List.first(unread, path_usd)
      covering -> covering
    end
  end

  defp currency_fee_token(%{charge: %Charge{currency: currency}, amount: amount, chain_id: chain_id}, address, rpc_opts) do
    fee_tokens = FeePayerPolicy.default_allowed_fee_tokens(chain_id)

    with true <- Enum.any?(fee_tokens, &Address.equal?(&1, currency)),
         {:ok, balance} when balance < amount + @default_fee_budget <- fee_token_balance(currency, address, rpc_opts) do
      fee_tokens
      |> Enum.reject(&Address.equal?(&1, currency))
      |> Enum.find(currency, &covers_fee_budget?(&1, address, rpc_opts))
    else
      _not_a_fee_token_or_enough_or_unreadable -> currency
    end
  end

  defp covers_fee_budget?(token, address, rpc_opts) do
    match?({:ok, balance} when balance >= @default_fee_budget, fee_token_balance(token, address, rpc_opts))
  end

  defp fee_token_balance(token, address, rpc_opts) do
    case ERC20.balance_of(token, address, rpc_opts) do
      {:ok, balance} when is_integer(balance) -> {:ok, balance}
      _unreadable -> :error
    end
  end

  defp transaction_payload(signature, challenge, %{"presenterBinding" => true}, chain_id, address, private_key) do
    with {:ok, presenter_signature} <- proof_signature(challenge, chain_id, address, private_key) do
      {:ok,
       %{
         "type" => "transaction",
         "signature" => signature,
         "presenterSignature" => presenter_signature
       }}
    end
  end

  defp transaction_payload(signature, _challenge, _details, _chain_id, _address, _private_key) do
    {:ok, %{"type" => "transaction", "signature" => signature}}
  end

  # A challenge that sets `methodDetails.memo` is paid with exactly that memo
  # (draft-tempo-charge-00 "Memo Requirements by Credential Type"; mppx
  # tempo/client/Charge.ts:238-260). Otherwise the transfer carries the
  # attribution memo for this challenge.
  defp payment_memo(_challenge, %{"memo" => memo}, _client_id) when not is_nil(memo) do
    with "0x" <> digits when byte_size(digits) == 2 * @memo_bytes <- memo,
         {:ok, bytes} <- Base.decode16(digits, case: :mixed) do
      {:ok, bytes}
    else
      _invalid -> {:error, :invalid_memo}
    end
  end

  defp payment_memo(challenge, _details, client_id) do
    client =
      if is_binary(client_id) and client_id != "",
        do: binary_part(Onchain.Hash.keccak(client_id), 0, @client_fingerprint_bytes),
        else: <<0::size(@client_fingerprint_bytes * @bits_per_byte)>>

    {:ok,
     binary_part(Onchain.Hash.keccak("mpp"), 0, @tag_bytes) <>
       <<@attribution_version>> <>
       fingerprint(challenge.realm) <>
       client <>
       binary_part(Onchain.Hash.keccak(challenge.id), 0, @challenge_nonce_bytes)}
  end

  defp fingerprint(value), do: binary_part(Onchain.Hash.keccak(value), 0, @server_fingerprint_bytes)

  defp proof_signature(challenge, chain_id, address, private_key) do
    digest =
      Proof.hash(%{
        account: address,
        chain_id: chain_id,
        challenge_id: challenge.id,
        realm: challenge.realm
      })

    with {:ok, address_bytes} <- Address.validate(address),
         {:ok, signature} <- Secp256k1.sign_payload(digest, private_key),
         signature = Recover.normalize_low_s(signature),
         {:ok, recovery_id} <- Recover.find_recid_from_digest(digest, signature, address_bytes) do
      raw =
        <<signature.r::unsigned-big-size(@signature_component_bits),
          signature.s::unsigned-big-size(@signature_component_bits), recovery_id + @recovery_id_offset::8>>

      {:ok, "0x" <> Base.encode16(raw, case: :lower)}
    end
  end

  defp resolve_chain_id(details, expected) do
    with {:ok, advertised} <- advertised_chain_id(details["chainId"]) do
      select_chain_id(advertised, expected)
    end
  end

  defp advertised_chain_id(nil), do: {:ok, nil}
  defp advertised_chain_id(chain_id) when is_integer(chain_id) and chain_id >= 0, do: {:ok, chain_id}
  defp advertised_chain_id(_chain_id), do: {:error, :invalid_chain_id}

  defp select_chain_id(nil, nil), do: {:error, :invalid_chain_id}
  defp select_chain_id(nil, expected), do: {:ok, expected}
  defp select_chain_id(advertised, nil), do: {:ok, advertised}
  defp select_chain_id(chain_id, chain_id), do: {:ok, chain_id}
  defp select_chain_id(advertised, expected), do: {:error, {:chain_id_mismatch, expected, advertised}}

  defp pin_rpc_chain(chain_id, provider) do
    opts = [rpc_url: provider.rpc_url, req_options: provider.req_options]

    case RPC.chain_id(opts) do
      {:ok, ^chain_id} -> :ok
      {:ok, actual} -> {:error, {:rpc_chain_id_mismatch, chain_id, actual}}
      {:error, _reason} = error -> error
    end
  end

  defp pin_recipients(_charge, _details, nil), do: :ok

  defp pin_recipients(%Charge{recipient: recipient}, details, allowed) do
    with :ok <- require_allowed_recipient(recipient, allowed, :unexpected_primary_recipient) do
      require_allowed_splits(split_recipients(details), allowed)
    end
  end

  defp require_allowed_splits([], _allowed), do: :ok

  defp require_allowed_splits([recipient | rest], allowed) do
    with :ok <- require_allowed_recipient(recipient, allowed, :unexpected_split_recipient) do
      require_allowed_splits(rest, allowed)
    end
  end

  defp require_allowed_recipient(recipient, allowed, reason) do
    case Address.normalize(recipient) do
      {:ok, normalized} ->
        if normalized in allowed, do: :ok, else: {:error, {reason, recipient}}

      {:error, _reason} ->
        {:error, {reason, recipient}}
    end
  end

  defp split_recipients(%{"splits" => splits}) when is_list(splits) do
    Enum.map(splits, fn
      %{"recipient" => recipient} -> recipient
      _split -> nil
    end)
  end

  defp split_recipients(_details), do: []

  defp subscription_method_details(%Subscription{method_details: details}) when is_map(details), do: {:ok, details}
  defp subscription_method_details(%Subscription{}), do: {:error, :missing_method_details}

  defp subscription_access_key(%{"accessKey" => %{"accessKeyAddress" => address, "keyType" => key_type}}) do
    with {:ok, normalized} <- Address.normalize(address),
         {:ok, type} <- subscription_key_type(key_type) do
      {:ok, normalized, type}
    else
      _ -> {:error, :invalid_access_key}
    end
  end

  defp subscription_access_key(_details), do: {:error, :missing_access_key}

  defp subscription_key_type("secp256k1"), do: {:ok, :secp256k1}
  defp subscription_key_type("p256"), do: {:ok, :p256}
  defp subscription_key_type("webAuthn"), do: {:ok, :web_authn}
  defp subscription_key_type(_type), do: {:error, :invalid_access_key_type}

  defp authorize_access_key(url, params, req_options) do
    body = %{
      "jsonrpc" => "2.0",
      "id" => 1,
      "method" => "wallet_authorizeAccessKey",
      "params" => [params]
    }

    opts = Keyword.merge([json: body], req_options || [])

    case Req.post(url, opts) do
      {:ok, %{status: status, body: %{"result" => %{"keyAuthorization" => authorization}}}}
      when status in 200..299 ->
        KeyAuthorization.from_rpc(authorization)

      {:ok, %{body: %{"error" => %{"message" => message}}}} when is_binary(message) ->
        {:error, {:wallet_authorization_failed, message}}

      {:ok, %{status: status}} ->
        {:error, {:wallet_authorization_failed, status}}

      {:error, reason} ->
        {:error, {:wallet_authorization_failed, reason}}
    end
  end

  defp parse_amount(amount) do
    case MethodShared.parse_charge_amount(amount) do
      {:ok, integer} when integer < @uint256_limit -> {:ok, integer}
      _invalid -> {:error, :invalid_amount}
    end
  end

  defp private_key(nil), do: {:error, {:missing_config, :private_key}}
  defp private_key(<<key::binary-size(32)>>), do: {:ok, key}
  defp private_key("0x" <> hex), do: private_key(hex)

  defp private_key(hex) when is_binary(hex) and byte_size(hex) == 64 do
    case Base.decode16(hex, case: :mixed) do
      {:ok, <<key::binary-size(32)>>} -> {:ok, key}
      :error -> {:error, {:invalid_config, :private_key}}
    end
  end

  defp private_key(_other), do: {:error, {:invalid_config, :private_key}}

  defp optional_chain_id(nil), do: {:ok, nil}
  defp optional_chain_id(value) when is_integer(value) and value >= 0, do: {:ok, value}
  defp optional_chain_id(_other), do: {:error, {:invalid_config, :expected_chain_id}}

  defp expected_recipients(nil), do: {:ok, nil}
  defp expected_recipients(list) when is_list(list), do: normalize_expected_recipients(list, [])
  defp expected_recipients(_other), do: {:error, {:invalid_config, :expected_recipients}}

  defp normalize_expected_recipients([], allowed), do: {:ok, allowed}

  defp normalize_expected_recipients([address | rest], allowed) do
    case Address.normalize(address) do
      {:ok, normalized} -> normalize_expected_recipients(rest, [normalized | allowed])
      {:error, _reason} -> {:error, {:invalid_config, :expected_recipients}}
    end
  end

  defp currencies(nil), do: {:ok, nil}

  defp currencies(list) when is_list(list) do
    if Enum.all?(list, &is_binary/1),
      do: {:ok, Enum.map(list, &String.downcase/1)},
      else: {:error, {:invalid_config, :currencies}}
  end

  defp currencies(_other), do: {:error, {:invalid_config, :currencies}}

  defp max_atomic_amount(nil), do: {:ok, nil}
  defp max_atomic_amount(value) when is_integer(value) and value >= 0 and value < @uint256_limit, do: {:ok, value}

  defp max_atomic_amount(value) when is_binary(value) do
    case parse_amount(value) do
      {:ok, integer} -> {:ok, integer}
      {:error, _reason} -> {:error, {:invalid_config, :max_atomic_amount}}
    end
  end

  defp max_atomic_amount(_other), do: {:error, {:invalid_config, :max_atomic_amount}}

  defp max_amount(nil, _decimals), do: {:ok, nil}

  defp max_amount(value, decimals) when is_binary(value) and is_integer(decimals) and decimals >= 0 do
    # Trailing fractional zeros are exact; digits beyond `decimals` would round
    # the cap, so they are refused.
    trimmed =
      case String.split(value, ".", parts: 2) do
        [integer, fraction] ->
          case String.trim_trailing(fraction, "0") do
            "" -> integer
            fraction -> integer <> "." <> fraction
          end

        [integer] ->
          integer
      end

    with {:ok, units} <- MPP.Amount.parse_units(trimmed, decimals),
         {:ok, integer} <- parse_amount(units) do
      {:ok, integer}
    else
      {:error, _reason} -> {:error, {:invalid_config, :max_amount}}
    end
  end

  defp max_amount(value, nil) when is_binary(value), do: {:error, {:missing_config, :decimals}}
  defp max_amount(value, _decimals) when is_binary(value), do: {:error, {:invalid_config, :decimals}}
  defp max_amount(_value, _decimals), do: {:error, {:invalid_config, :max_amount}}

  # Caps are denominated in the challenge currency, so they need a currency pin.
  defp require_currencies_for_caps(nil, max_atomic_amount, max_amount)
       when not is_nil(max_atomic_amount) or not is_nil(max_amount), do: {:error, {:missing_config, :currencies}}

  defp require_currencies_for_caps(_currencies, _max_atomic_amount, _max_amount), do: :ok

  defp trusted_proof_realms(value) do
    case ProofRealm.normalize_pins(value) do
      {:ok, pins} -> {:ok, pins}
      :error -> {:error, {:invalid_config, :trusted_tempo_proof_realms}}
    end
  end

  # Every credential that carries a proof signature — the zero-amount proof and
  # the presenter signature on a bound transaction — is gated by the realm policy.
  defp ensure_proof_realm(challenge, amount, details, request_url, pins) do
    if amount == 0 or details["presenterBinding"] == true,
      do: ProofRealm.check(challenge.realm, request_url, pins),
      else: :ok
  end

  defp optional_string(nil, _key), do: {:ok, nil}
  defp optional_string(value, _key) when is_binary(value), do: {:ok, value}
  defp optional_string(_value, key), do: {:error, {:invalid_config, key}}

  defp req_options(nil), do: {:ok, []}
  defp req_options(value) when is_list(value), do: {:ok, value}
  defp req_options(_value), do: {:error, {:invalid_config, :req_options}}

  # This client only answers non-zero charges with a signed transaction (pull).
  # Omitted / null `supportedModes` allows every mode (draft-tempo-charge-00).
  defp ensure_pull_supported(0, _details), do: :ok

  defp ensure_pull_supported(_amount, details) do
    case details["supportedModes"] do
      nil ->
        :ok

      modes when is_list(modes) ->
        if "pull" in modes, do: :ok, else: {:error, :unsupported_pull_mode}

      _other ->
        {:error, :unsupported_pull_mode}
    end
  end

  # Cap every `validBefore`, including a caller-supplied value. `validBefore`
  # is an exclusive whole-second bound, so the cap is the second after a
  # (possibly fractional) challenge `expires`. `0` encodes "unset" and would
  # otherwise outlive the challenge (refs/mpp-rs/src/client/tempo/charge/mod.rs
  # `resolve_valid_before_at`; refs/mppx/src/tempo/client/Charge.ts `validBefore`).
  defp valid_before(challenge, requested) do
    default = System.os_time(:second) + @expiring_validity_seconds
    requested = requested || default

    case {valid_before_cap(challenge), requested} do
      {nil, requested} -> requested
      {cap, 0} -> cap
      {cap, requested} -> min(requested, cap)
    end
  end

  # The fee payer refuses a sponsored transaction with less than the
  # remaining-validity floor, so neither the challenge nor `validBefore` may be
  # that close to expiry when signing (refs/mppx/src/tempo/client/Charge.ts:290-307,
  # refs/mpp-rs/src/client/tempo/charge/mod.rs:209-253).
  defp ensure_sponsorable(challenge, valid_before) do
    floor_ms = FeePayerPolicy.min_remaining_validity_seconds() * 1000
    now_ms = System.os_time(:millisecond)

    expires_ms = challenge_expires_ms(challenge)

    cond do
      is_integer(expires_ms) and expires_ms - now_ms < floor_ms -> {:error, :sponsored_challenge_expiring}
      valid_before * 1000 - now_ms < floor_ms -> {:error, :sponsored_validity_too_short}
      true -> :ok
    end
  end

  defp challenge_expires_ms(%Challenge{expires: expires}) when is_binary(expires) do
    case DateTime.from_iso8601(expires) do
      {:ok, datetime, _offset} -> DateTime.to_unix(datetime, :millisecond)
      {:error, _reason} -> nil
    end
  end

  defp challenge_expires_ms(_challenge), do: nil

  defp valid_before_cap(%Challenge{expires: nil}), do: nil

  defp valid_before_cap(%Challenge{expires: expires}) do
    case DateTime.from_iso8601(expires) do
      {:ok, datetime, _offset} -> DateTime.to_unix(datetime) + 1
      {:error, _reason} -> nil
    end
  end
end
