defmodule MPP.Plug do
  @moduledoc """
  Plug middleware implementing the MPP 402 payment handshake.

  Mount this plug in any Phoenix or Plug router to gate endpoints behind
  payment. Each route gets its own pricing via plug opts — no global config.

  ## Single-Method Usage

      plug MPP.Plug,
        secret_key: "a-random-secret-of-at-least-32-bytes",
        realm: "api.example.com",
        method: MyApp.Payments.Stripe,
        amount: "1000",
        currency: "usd"

  ## Multi-Method Usage

  Accept multiple payment methods per endpoint. Each method can have its own
  pricing and config. The 402 response includes one `WWW-Authenticate` header
  per currency offer; the agent picks whichever it can pay with.

      plug MPP.Plug,
        secret_key: "a-random-secret-of-at-least-32-bytes",
        realm: "api.example.com",
        methods: [
          [method: MyApp.Payments.Stripe, amount: "1000", currency: "usd",
           method_config: %{"stripe_secret_key" => "sk_..."}],
          [method: MyApp.Payments.Tempo, amount: "950", currency: "usd"]
        ]

  ## Flow

  1. Request without a Payment credential in the selected field → 402 with `WWW-Authenticate` challenge(s)
  2. Client pays off-band, retries with `Authorization: Payment <credential>`
     (or `Payment-Authorization` when `:requires_auth` is set)
  3. If `:resource_check` reports a missing resource on retry → 404 or 410 without a challenge
  4. Valid payment for an available resource → request passes through with receipt in assigns; successful responses get `Payment-Receipt`
  5. Invalid credential → 402 with fresh challenge(s) + RFC 9457 error body

  After verification and the replay claim, `conn.assigns.mpp_payment`
  holds an `MPP.PaymentSuccessContext`. Its `intent` contains the matched
  public route terms and its `receipt` equals `conn.assigns.mpp_receipt`.
  x402 uses the same payment assign with `requirements` and `settlement`.

  On native success, `conn.assigns.mpp_payer` holds the verified paying address
  (Tempo or EVM), Stripe customer ID, or authenticated session funding address.
  The assign is absent on failure and when the method cannot attest a payer.
  A credential's `source` alone never establishes the payer. This value stays
  server-side and is omitted from `Payment-Receipt`.

  A settled Tempo hash or transaction credential can recover its receipt once
  per challenge on the same HTTP method and URL. Recovery requires an issuance
  nonce and a GET, HEAD or digest-bound request. The recovery window ends five
  minutes after the challenge expires. A custom Tempo store without atomic
  `update/3` uses its ordinary TTL for both the receipt and its consumption
  mark. Set that TTL to at least the challenge lifetime plus five minutes.

  For JSON-RPC over HTTP (root-level `_meta`, not `Authorization` headers),
  mount `MPP.Transports.JsonRpc.Plug` instead.

  ## Shared Options

    * `:secret_key` — (required) HMAC-SHA256 key for challenge binding, at least
      32 bytes. To rotate it, pass a list `[current | previous]`: challenges are
      issued with the first key and accepted under any listed key, so a
      challenge issued (and possibly already paid) before the rotation still
      verifies. Every listed key must meet the length requirement. Remove a
      previous key once its challenges have expired (`:expires_in`)
    * `:realm` — (required) server protection space
    * `:resource_check` — optional function such as `&MyApp.Resources.check/1`.
      It receives the current `Plug.Conn` after the native challenge, request
      binding and credential type pass validation, before the payment method's
      `verify/2`. On x402 retries it runs after local route and payload checks,
      before the nonce claim and facilitator calls. Return `:ok` to proceed,
      `:not_found` for 404, or `:gone` for 410. Both missing-resource responses
      halt without a challenge or credential consumption. Unpaid requests
      receive the usual 402 challenge without running the callback.
    * `:expires_in` — (optional) challenge TTL in seconds (integer, defaults to 300)
    * `:digest` — set to `true` to bind each challenge to the raw request body
      with `MPP.BodyDigest.compute/1`. An empty body gets no digest. A digest
      string pins a static value for the route. A paid retry must match the
      challenge's digest. Defaults to disabled.
      The body is read once and kept in `conn.private.raw_body`; mount
      `MPP.BodyReader` as the `Plug.Parsers` `:body_reader` so parsers see it
    * `:opaque` — (optional) base64url-encoded server correlation data. A JSON
      object (or no `:opaque`) gets a `_mpp_nonce` member per issued challenge;
      the members reserved for issued challenges (`_mpp_nonce`, `_mppx_nonce`,
      `_mppx_identity`, `_mppx_expiry_grace`) are rejected here
    * `:challenge_nonce` — (optional, default `true`) add a fresh random
      `_mpp_nonce` to the `opaque` of every issued challenge, so no two
      challenges share an id (mppx `challengeNonce`, mpp-rs `with_nonce`).
      Verification ignores the nonce when it matches a credential to this route.
      An `:opaque` that is not a JSON object is issued as configured, without a
      nonce. Methods may refuse credential types for a challenge without one:
      Tempo refuses `type="hash"` and `type="proof"`. `false` is for a rollout
      in which instances on a release without nonce support still verify this
      route's credentials
    * `:scope` — (optional) a string naming this route, for example
      `"GET /premium"`. It is carried in `opaque` as `_mppx_scope` (mppx
      `scope`), so a credential is accepted only where a challenge with the
      same scope is issued. With `:x402` it also scopes the x402 route binding
      (`MPP.X402.Plug`)
    * `:store` — (optional) shared `MPP.Tempo.Store` replay-protection store.
      Unset, non-Tempo methods and x402 use the application-started
      `MPP.Tempo.ConCacheStore`; on a runtime that looks multi-instance (see
      `MPP.Tempo.Store`) a paid request then raises `ArgumentError` until a
      store is named here
    * `:intent` — (optional) `"charge"` (default), `"session"`, or `"subscription"`
    * `:session_store` — (optional, session intent) `MPP.Session.Store` reference;
      defaults to the application-started `MPP.Session.ETSStore`, which is
      refused on a runtime that looks multi-instance unless named here
    * `:requires_auth` — (optional) when `true`, challenges advertise
      `header="Payment-Authorization"` and credentials are read from that
      field only, leaving `Authorization` free for ordinary authentication
      (mppx / mpp-rs `requiresAuth`)
    * `:require_https` — (optional, default `false`) HTTPS-only mode. When
      `true`, a request that did not arrive over HTTPS is answered `400`
      (`bad-request` problem, no challenge) before any credential is read:
      the first `X-Forwarded-Proto` value decides when the header is present,
      otherwise the request passes with an `https` scheme or a loopback host
      (`localhost`, `127.0.0.0/8`, `::1`). Behind a TLS-terminating proxy,
      have it set `X-Forwarded-Proto`. See `MPP.HTTPS` (mppx `requireHttps`,
      mpp-rs `require_https`; set here only, never from an environment
      variable). `MPP.Transports.JsonRpc.Plug` applies it too; the
      transport-neutral `MPP.Mcp.call/3` and `MPP.Transports.JsonRpc.call/3`
      see no request and leave the check (`MPP.HTTPS.allows_request?/1`) to
      the host
    * `:x402` — (optional) x402 v2 exact interoperability. A keyword list or
      map with `:facilitator` and `:accepts` (exact EVM requirements). When
      set, 402 responses also carry `PAYMENT-REQUIRED`, and a
      `PAYMENT-SIGNATURE` is verified and settled through the facilitator.
      Native Payment-auth remains available on the same endpoint. A settled
      x402 request passes through with `:x402_settlement` assigned (the
      facilitator's settlement response) instead of `:mpp_receipt`, and the
      `PAYMENT-RESPONSE` header is attached on a successful response.
      The route's `:digest`, `:opaque` and `:scope` also scope the x402 route binding;
      binding options (`:resource`, `:extensions`, `:digest`, `:opaque`,
      `:route_binding`) are described in `MPP.X402.Plug`.

  ## Single-Method Options

    * `:method` — (required) module implementing `MPP.Method`
    * `:amount` — (required) price in base units (string)
    * `:currency` — currency code (string, preserved verbatim on the wire)
    * `:currencies` — ordered non-empty list of currency strings for Tempo/EVM
      charges, mutually exclusive with `:currency`. Amounts are base units for
      each currency. Tempo charges without either option offer OUSD then USDC.e
      on mainnet, or OUSD then pathUSD on Moderato (the default chain).
    * `:recipient` — (optional) payment recipient identifier
    * `:description` — (optional) human-readable description
    * `:external_id` — (optional) merchant reference ID included in the challenge request
    * `:unit_type` — (optional, session intent) rate unit, e.g. `"request"`
    * `:suggested_deposit` — (optional, session intent) suggested channel deposit
    * `:period_unit` — (required, subscription intent) `"day"`, `"week"`, or `"month"`
    * `:period_count` — (required, subscription intent) positive canonical decimal string
    * `:subscription_expires` — (optional shared subscription expiry, required by Tempo)
    * `:method_config` — (optional) server-only config map for `verify/2`.
      The endpoint's `:expires_in` is merged in as `"expires_in"` unless the
      map already carries one, so methods that reason about challenge age
      (XRPL) see the issuer's TTL without a second setting.

  ## Multi-Method Options

    * `:methods` — (required) list of keyword lists, each with per-method opts:
      `:method`, `:amount`, `:currency` (or `:currencies` for Tempo/EVM charges), and optionally `:recipient`,
      `:description`, `:external_id`, `:method_config`
  """

  @behaviour Plug

  alias MPP.AcceptPayment
  alias MPP.Challenge
  alias MPP.Challenge.Meta, as: ChallengeMeta
  alias MPP.Errors
  alias MPP.Headers
  alias MPP.Intents.Charge
  alias MPP.Intents.Session
  alias MPP.Intents.Shared, as: Intent
  alias MPP.Intents.Subscription
  alias MPP.JCS
  alias MPP.Methods.Tempo
  alias MPP.Methods.Tempo.PaymentReplay
  alias MPP.PaymentSuccessContext
  alias MPP.Replay
  alias MPP.Session.Store, as: SessionStore
  alias MPP.Telemetry
  alias MPP.Tempo.ConCacheStore
  alias MPP.Tempo.Store
  alias MPP.Verifier
  alias MPP.X402.Plug, as: X402Plug

  @default_expires_in_seconds 300

  @typedoc "Route callback evaluated before payment consumption on a credential retry."
  @type resource_check :: (Plug.Conn.t() -> :ok | :not_found | :gone)

  defmodule MethodEntry do
    @moduledoc """
    Per-offer configuration within a payment endpoint.

    Holds the pre-computed charge, base64url request string, and server-only
    config for a single payment offer.
    """

    @type t :: %__MODULE__{
            method: module(),
            charge: Charge.t() | Session.t() | Subscription.t(),
            request: String.t(),
            method_config: map()
          }

    @enforce_keys [:method, :charge, :request]
    defstruct [:method, :charge, :request, method_config: %{}]
  end

  defmodule Config do
    @moduledoc """
    Validated configuration for `MPP.Plug`.

    Built once at init time from plug opts. Holds shared endpoint settings
    and a list of `MethodEntry` structs — one per accepted payment offer.
    """

    @type t :: %__MODULE__{
            secret_key: Challenge.secret_keys(),
            realm: String.t(),
            resource_check: MPP.Plug.resource_check() | nil,
            method_entries: [MethodEntry.t()],
            expires_in: pos_integer(),
            digest: true | String.t() | nil,
            opaque: String.t() | nil,
            challenge_nonce: boolean(),
            store: module() | {module(), keyword()} | nil,
            implicit_store: boolean(),
            intent: String.t(),
            session_store: SessionStore.store_ref() | nil,
            requires_auth: boolean(),
            require_https: boolean(),
            x402: X402Plug.t() | nil
          }

    @enforce_keys [:secret_key, :realm, :method_entries]
    defstruct [
      :secret_key,
      :realm,
      :resource_check,
      :method_entries,
      :expires_in,
      :digest,
      :opaque,
      :store,
      implicit_store: false,
      challenge_nonce: true,
      intent: "charge",
      session_store: nil,
      requires_auth: false,
      require_https: false,
      x402: nil
    ]
  end

  @doc """
  Builds validated plug configuration from options at init time.

  Normalizes single- or multi-method opts into a `%Config{}` with one
  `MethodEntry` per accepted payment offer. Raises on missing required
  options or ambiguous method request bindings.
  """
  @impl Plug
  @spec init(keyword()) :: Config.t()
  def init(opts) when is_list(opts) do
    opts |> init_config() |> validate_header_realm!()
  end

  @doc false
  # The transport-neutral part of `init/1`. The MCP, JSON-RPC and WebSocket
  # transports carry a challenge as JSON, so the header-only value checks do not
  # apply to them (mppx `Mppx.create`, refs/mppx/src/server/Mppx.ts).
  @spec init_config(keyword()) :: Config.t()
  def init_config(opts) when is_list(opts), do: opts |> build_config() |> validate_bound_values!()

  defp build_config(opts) do
    intent = validate_intent!(Keyword.get(opts, :intent, "charge"))
    configured_session_store = Keyword.get(opts, :session_store)
    session_store = resolve_session_store(intent, configured_session_store)
    method_lists = Enum.flat_map(normalize_methods(opts), &expand_currencies(&1, intent))
    expires_in = validate_expires_in!(Keyword.get(opts, :expires_in, @default_expires_in_seconds))
    # Only a configured session store is written into method_config: the
    # in-node default is selected at request time, where the multi-instance
    # check can see the node that serves the request.
    entries = Enum.map(method_lists, &build_method_entry(&1, intent, configured_session_store, expires_in))
    validate_method_name_format!(entries)
    validate_unique_requests!(entries, intent)

    configured_store = opts |> Keyword.get(:store) |> validate_store!()
    route_opaque = route_opaque!(opts)
    digest = Keyword.get(opts, :digest) || nil

    %Config{
      secret_key: opts |> require_opt!(:secret_key) |> Challenge.validate_secret_key!(),
      realm: require_opt!(opts, :realm),
      resource_check: validate_resource_check!(Keyword.get(opts, :resource_check)),
      method_entries: entries,
      expires_in: expires_in,
      digest: digest,
      opaque: route_opaque,
      challenge_nonce: validate_challenge_nonce!(Keyword.get(opts, :challenge_nonce, true)),
      store: Store.resolve(configured_store),
      implicit_store: is_nil(configured_store),
      intent: intent,
      session_store: session_store,
      requires_auth: validate_requires_auth!(Keyword.get(opts, :requires_auth, false)),
      require_https: MPP.HTTPS.validate_option!(Keyword.get(opts, :require_https, false), "MPP.Plug"),
      x402:
        X402Plug.configure(Keyword.get(opts, :x402),
          digest: digest,
          opaque: route_opaque,
          scope: Keyword.get(opts, :scope)
        )
    }
  end

  defp validate_intent!(intent) when intent in ["charge", "session", "subscription"], do: intent

  defp validate_intent!(_intent) do
    raise ArgumentError, ~s(MPP.Plug: :intent must be "charge", "session", or "subscription")
  end

  defp resolve_session_store("session", nil), do: SessionStore.default_store()
  defp resolve_session_store("session", store), do: store
  defp resolve_session_store(_intent, _store), do: nil

  defp validate_expires_in!(seconds) when is_integer(seconds) and seconds > 0, do: seconds

  defp validate_expires_in!(_seconds) do
    raise ArgumentError, "MPP.Plug: :expires_in must be a positive integer"
  end

  # The opaque every challenge of this route carries: the configured one, bound to
  # the route's `:scope` when set.
  defp route_opaque!(opts) do
    opaque = Keyword.get(opts, :opaque)
    ChallengeMeta.validate_configured!(opaque)
    ChallengeMeta.with_scope!(opaque, Keyword.get(opts, :scope))
  end

  defp validate_challenge_nonce!(value) when is_boolean(value), do: value

  defp validate_challenge_nonce!(_value) do
    raise ArgumentError, "MPP.Plug: :challenge_nonce must be true or false"
  end

  defp validate_resource_check!(check) when is_nil(check) or is_function(check, 1), do: check

  defp validate_resource_check!(_check) do
    raise ArgumentError, "MPP.Plug: :resource_check must be a function of arity 1"
  end

  defp validate_requires_auth!(value) when is_boolean(value), do: value

  defp validate_requires_auth!(_value) do
    raise ArgumentError, "MPP.Plug: :requires_auth must be true or false"
  end

  # `nil`/absent resolves to the default store (replay protection on by default);
  # `false` is an explicit opt-out. A configured store MUST implement the atomic
  # check_and_mark/2 — a non-atomic get/put store is rejected here rather than
  # silently degrading to a racy fallback (GHSA-w8j7-7qc3-5f24). Resolution to the default /
  # opt-out is applied by MPP.Tempo.Store.resolve/1 in init/1.
  defp validate_store!(nil), do: nil
  defp validate_store!(false), do: false

  defp validate_store!({ConCacheStore, opts} = store) do
    if !Keyword.keyword?(opts) do
      raise ArgumentError,
            "MPP.Plug :store opts for {MPP.Tempo.ConCacheStore, opts} must be a keyword list; got: #{inspect(opts)}"
    end

    store
  end

  defp validate_store!({store, _opts}) do
    raise ArgumentError,
          "MPP.Plug :store tuple form is only supported for {MPP.Tempo.ConCacheStore, opts}; got: #{inspect(store)}"
  end

  defp validate_store!(store) do
    if !Store.dedup_capable?(store) do
      raise ArgumentError,
            "MPP.Plug :store must implement MPP.Tempo.Store (get/1, put/2, check_and_mark/2 — " <>
              "atomic single-use is required; use `store: false` to disable dedup)"
    end

    store
  end

  # Normalizes single-method and multi-method opts into a list of keyword lists.
  defp normalize_methods(opts) do
    has_method = Keyword.has_key?(opts, :method)
    has_methods = Keyword.has_key?(opts, :methods)

    cond do
      has_method and has_methods ->
        raise ArgumentError, "MPP.Plug: provide either :method or :methods, not both"

      has_methods ->
        Keyword.fetch!(opts, :methods)

      has_method ->
        [
          Keyword.take(opts, [
            :method,
            :amount,
            :currency,
            :currencies,
            :recipient,
            :description,
            :external_id,
            :unit_type,
            :suggested_deposit,
            :period_unit,
            :period_count,
            :subscription_expires,
            :method_config
          ])
        ]

      true ->
        raise ArgumentError, "MPP.Plug requires either :method or :methods option"
    end
  end

  # Builds a MethodEntry from per-method keyword opts.
  defp build_method_entry(method_opts, intent, session_store, expires_in) do
    method = require_opt!(method_opts, :method)
    method_config = Keyword.get(method_opts, :method_config, %{})
    method_config = put_session_store(method_config, session_store)
    method_config = put_subscription_intent(method_config, intent)
    # The challenge TTL is a fact about the endpoint every method may need
    # (e.g. the XRPL transaction-age check derives issuance from it); an
    # explicit method_config value still wins.
    method_config = Map.put_new(method_config, "expires_in", expires_in)
    method.validate_config!(method_config)

    {:ok, charge} = build_pricing_intent(intent, method_opts)

    # Pass method_config via charge.method_details so challenge_method_details
    # can read config (e.g., network_id) and return public-facing fields only
    charge_with_config = %{charge | method_details: method_config}

    # The TTL challenges are actually issued with (`Config.expires_in`), which
    # the method_config "expires_in" above may override; methods that bound
    # issuance on it opt in through the optional callback.
    if function_exported?(method, :validate_challenge_ttl!, 2) do
      method.validate_challenge_ttl!(charge_with_config, expires_in)
    end

    charge =
      case method.challenge_method_details(charge_with_config) do
        nil -> charge
        details when is_map(details) -> %{charge | method_details: details}
      end

    request =
      charge
      |> Intent.to_request()
      |> JCS.canonicalize()
      |> Base.url_encode64(padding: false)

    %MethodEntry{
      method: method,
      charge: charge,
      request: request,
      method_config: method_config
    }
  end

  defp put_session_store(method_config, nil), do: method_config

  defp put_session_store(method_config, session_store) do
    Map.put_new(method_config, "session_store", session_store)
  end

  defp put_subscription_intent(method_config, "subscription") do
    Map.put_new(method_config, "intent", "subscription")
  end

  defp put_subscription_intent(method_config, _intent), do: method_config

  defp build_pricing_intent("charge", method_opts) do
    Charge.new(
      amount: require_opt!(method_opts, :amount),
      currency: require_opt!(method_opts, :currency),
      recipient: Keyword.get(method_opts, :recipient),
      description: Keyword.get(method_opts, :description),
      external_id: Keyword.get(method_opts, :external_id)
    )
  end

  defp build_pricing_intent("session", method_opts) do
    Session.new(
      amount: require_opt!(method_opts, :amount),
      currency: require_opt!(method_opts, :currency),
      recipient: Keyword.get(method_opts, :recipient),
      unit_type: Keyword.get(method_opts, :unit_type),
      suggested_deposit: Keyword.get(method_opts, :suggested_deposit)
    )
  end

  defp build_pricing_intent("subscription", method_opts) do
    Subscription.new(
      amount: require_opt!(method_opts, :amount),
      currency: require_opt!(method_opts, :currency),
      recipient: Keyword.get(method_opts, :recipient),
      period_unit: require_opt!(method_opts, :period_unit),
      period_count: require_opt!(method_opts, :period_count),
      subscription_expires: Keyword.get(method_opts, :subscription_expires),
      description: Keyword.get(method_opts, :description),
      external_id: Keyword.get(method_opts, :external_id)
    )
  end

  # The realm is bound into the challenge id and written into the header as a
  # quoted-string, which carries only HTAB and printable ASCII. Any other realm
  # would fail every 402, so it fails here (mpp-rs `validate_realm`,
  # refs/mpp-rs/src/protocol/core/auth_params.rs).
  defp validate_header_realm!(%Config{realm: realm} = config) do
    if !Challenge.header_text?(realm) do
      raise ArgumentError,
            "MPP.Plug :realm must be printable ASCII, since a challenge header " <>
              "cannot carry other characters: #{inspect(realm)}"
    end

    config
  end

  # Types of the values every challenge binds, on every transport. `digest` and
  # a string `opaque` have ASCII encodings of their own (a digest field value,
  # base64url JSON), so a value outside printable ASCII is one no receiver
  # accepts, in a header or in JSON.
  defp validate_bound_values!(%Config{} = config) do
    if !is_binary(config.realm) do
      raise ArgumentError, "MPP.Plug :realm must be a string, got: #{inspect(config.realm)}"
    end

    if !(config.digest in [nil, true] or is_binary(config.digest)) do
      raise ArgumentError, "MPP.Plug :digest must be a string or a boolean, got: #{inspect(config.digest)}"
    end

    if !(is_nil(config.opaque) or is_binary(config.opaque) or is_map(config.opaque)) do
      raise ArgumentError, "MPP.Plug :opaque must be a string or a map, got: #{inspect(config.opaque)}"
    end

    for {name, value} <- [digest: config.digest, opaque: config.opaque],
        is_binary(value) and not Challenge.header_text?(value) do
      raise ArgumentError, "MPP.Plug :#{name} must be printable ASCII: #{inspect(value)}"
    end

    config
  end

  # Validates that every method name is `1*LOWERALPHA`, the core draft's
  # method-identifier grammar (see `MPP.Challenge.valid_method_name?/1`).
  # Challenge parsing (this library's own client paths included) rejects any
  # other shape as `:invalid_method`, so a non-conformant name must fail at boot
  # rather than emit unparseable challenges.
  defp validate_method_name_format!(entries) do
    bad =
      entries
      |> Enum.map(& &1.method.method_name())
      |> Enum.reject(&Challenge.valid_method_name?/1)

    if bad != [] do
      raise ArgumentError,
            "MPP.Plug: method names must contain only lowercase ASCII letters " <>
              "(grammar `1*LOWERALPHA`): #{inspect(Enum.uniq(bad))}"
    end
  end

  # Identical public bindings cannot select between different server configs.
  defp validate_unique_requests!(entries, intent) do
    bindings =
      Enum.map(entries, fn entry ->
        if intent == "charge", do: {entry.method.method_name(), entry.request}, else: entry.method.method_name()
      end)

    if length(bindings) != length(Enum.uniq(bindings)) do
      raise ArgumentError, "MPP.Plug: duplicate method request bindings"
    end
  end

  defp expand_currencies(opts, intent) do
    method = require_opt!(opts, :method)
    plural? = Keyword.has_key?(opts, :currencies)
    singular? = Keyword.has_key?(opts, :currency)
    expand_currencies(method, plural?, singular?, opts, intent)
  end

  defp expand_currencies(_method, true, true, _opts, _intent) do
    raise ArgumentError, "MPP.Plug: provide either :currency or :currencies, not both"
  end

  defp expand_currencies(method, true, false, opts, "charge") when method in [Tempo, MPP.Methods.EVM] do
    expand_currency_list(opts, Keyword.fetch!(opts, :currencies))
  end

  defp expand_currencies(_method, true, false, _opts, _intent) do
    raise ArgumentError, "MPP.Plug: :currencies is supported only for Tempo and EVM charges"
  end

  defp expand_currencies(Tempo, false, false, opts, "charge") do
    chain_id = Map.get(Keyword.get(opts, :method_config, %{}), "chain_id", 42_431)
    expand_currency_list(opts, Tempo.default_currencies(chain_id))
  end

  defp expand_currencies(_method, false, _singular?, opts, _intent), do: [opts]

  defp expand_currency_list(opts, currencies) when is_list(currencies) and currencies != [] do
    if !Enum.all?(currencies, &(is_binary(&1) and &1 != "")) do
      raise ArgumentError, "MPP.Plug: :currencies must contain non-empty currency strings"
    end

    currencies
    |> Enum.uniq_by(&currency_identity/1)
    |> Enum.map(&Keyword.put(Keyword.delete(opts, :currencies), :currency, &1))
  end

  defp expand_currency_list(_opts, _currencies) do
    raise ArgumentError, "MPP.Plug: :currencies must be a non-empty list"
  end

  # mppx drops repeated addresses case-insensitively and keeps the first spelling.
  defp currency_identity("0x" <> hex = currency) do
    if byte_size(hex) == 40 and MPP.Hex.hex_string?(hex), do: String.downcase(currency), else: currency
  end

  defp currency_identity(currency), do: currency

  # x402 settlement claims its authorization nonce in the plug-level store.
  # The store is checked only for a request that carries an x402 payment, so
  # unpaid requests still get their challenge and native payments are untouched.
  defp x402_store(_conn, %Config{x402: nil}), do: nil
  defp x402_store(_conn, %Config{store: nil}), do: nil

  defp x402_store(conn, %Config{store: store} = config) do
    case Plug.Conn.get_req_header(conn, "payment-signature") do
      [] -> store
      _present -> Replay.checked_store(config, store, "x402")
    end
  end

  @doc """
  Runs the MPP 402 payment handshake for the current request.

  Returns `402` with fresh challenges when no valid credential is present;
  halts with an RFC 9457 problem body on verification failure; otherwise
  passes the connection through with `:mpp_receipt` assigned. The
  `Payment-Receipt` response header is attached when a successful response is sent.
  """
  @impl Plug
  @spec call(Plug.Conn.t(), Config.t()) :: Plug.Conn.t()
  def call(conn, %Config{} = config) do
    case refuse_insecure(conn, config) do
      {:refused, conn} -> conn
      :ok -> handshake(conn, config)
    end
  end

  @doc false
  # In HTTPS-only mode neither a challenge nor a credential crosses plain HTTP
  # (refs/mppx/src/server/Mppx.ts `Https.allowsRequest`, refs/mpp-rs/src/server/axum.rs).
  @spec refuse_insecure(Plug.Conn.t(), Config.t()) :: :ok | {:refused, Plug.Conn.t()}
  def refuse_insecure(conn, %Config{require_https: true}) do
    if MPP.HTTPS.allows_request?(conn), do: :ok, else: {:refused, send_error(conn, MPP.HTTPS.refusal())}
  end

  def refuse_insecure(_conn, %Config{}), do: :ok

  defp handshake(conn, config) do
    # The credential count is settled before either payment path runs (mppx
    # extracts the credential first, refs/mppx/src/server/Mppx.ts).
    case extract_credential(conn, config) do
      {:error, reason} when reason in [:multiple_credentials, :too_many_credential_values] ->
        respond_error(conn, config, credential_error(reason))

      credential ->
        conn = keep_x402_body(conn, config)

        case X402Plug.maybe_settle(conn, config.x402, x402_store(conn, config), config.resource_check) do
          :continue -> native_handshake(conn, config, credential)
          {:ok, conn} -> conn
          {:resource_unavailable, status} -> resource_unavailable(conn, status)
          {:error, %Errors{} = error} -> respond_error(conn, config, error)
        end
    end
  end

  # An x402 payment on a route with a digest is bound to the request body too;
  # read it so `MPP.X402.Plug` finds it in `conn.private.raw_body`.
  defp keep_x402_body(conn, %Config{x402: %X402Plug{digest: true}}), do: maybe_fetch_x402_body(conn)

  defp keep_x402_body(conn, %Config{x402: %X402Plug{digest: digest}}) when is_binary(digest),
    do: maybe_fetch_x402_body(conn)

  defp keep_x402_body(conn, _config), do: conn

  defp maybe_fetch_x402_body(conn) do
    case Plug.Conn.get_req_header(conn, "payment-signature") do
      [] -> conn
      _signature -> conn |> MPP.BodyReader.fetch() |> fetched_conn()
    end
  end

  defp fetched_conn({:ok, _body, conn}), do: conn
  defp fetched_conn({:error, conn}), do: body_unavailable(conn)

  # A failed read can consume bytes. A fresh challenge must not bind the remainder.
  defp body_unavailable(conn), do: Plug.Conn.put_private(conn, :mpp_raw_body_unavailable, true)

  defp native_handshake(conn, config, credential) do
    case credential do
      nil ->
        respond_error(conn, config, Errors.new(:payment_required, "No payment credential provided"))

      {:error, reason} ->
        respond_error(conn, config, credential_error(reason))

      {:ok, credential} ->
        case find_method_entry(config, credential.challenge) do
          {:error, error} ->
            charge = Telemetry.charge_from_challenge(credential.challenge)
            start_time = Telemetry.verify_start(credential, charge, %{realm: config.realm})
            Telemetry.verify_fail(credential, charge, start_time, error, %{realm: config.realm})

            respond_error(conn, config, error)

          {:ok, entry} ->
            verify_credential(conn, config, credential, entry)
        end
    end
  end

  # Finds the request's one Payment credential and parses it when it is in the
  # field this endpoint selects: `Authorization`, or `Payment-Authorization`
  # under `:requires_auth`. A credential in the other field counts as absent.
  defp extract_credential(conn, %Config{requires_auth: requires_auth}) do
    authorization = Plug.Conn.get_req_header(conn, "authorization")
    payment_authorization = Plug.Conn.get_req_header(conn, "payment-authorization")
    selected = if requires_auth, do: "Payment-Authorization", else: "Authorization"

    case Headers.select_payment_credential(authorization, payment_authorization, selected) do
      {:ok, nil} -> absent_credential(authorization, requires_auth)
      {:ok, credential} -> Headers.parse_credential(credential)
      {:error, _reason} = error -> error
    end
  end

  defp credential_error(:invalid_scheme), do: Errors.new(:payment_required, "No payment credential provided")

  defp credential_error(:wrong_credential_header),
    do: Errors.new(:payment_required, "Payment credential must be sent in Payment-Authorization")

  # 400 without a challenge (mppx `MultipleCredentialsError`, mpp-rs
  # `select_payment_credential`).
  defp credential_error(:multiple_credentials),
    do: Errors.new(:bad_request, "Request carries more than one Payment credential")

  defp credential_error(:too_many_credential_values),
    do: Errors.new(:bad_request, "Too many Authorization or Payment-Authorization field values")

  defp credential_error(reason), do: Errors.new(:malformed_credential, "#{reason}")

  defp absent_credential(authorization, true) do
    case Headers.select_payment_credential(authorization, [], "Authorization") do
      {:ok, credential} when is_binary(credential) -> {:error, :wrong_credential_header}
      _none -> nil
    end
  end

  defp absent_credential(_authorization, _requires_auth), do: nil

  # Static routes can reject a different pinned digest before reading. Dynamic
  # routes need the bytes even for a credential without a digest, to establish
  # that the retry is bodiless. Authenticate the challenge before this read.
  defp request_body(conn, %Config{digest: true} = config, %Challenge{} = challenge) do
    fetch_authenticated_body(conn, config, challenge)
  end

  defp request_body(conn, %Config{digest: route} = config, %Challenge{digest: digest} = challenge)
       when is_binary(route) and is_binary(digest) do
    if MPP.BodyDigest.normalize(route) == MPP.BodyDigest.normalize(digest) do
      fetch_authenticated_body(conn, config, challenge)
    else
      {conn, :unavailable}
    end
  end

  defp request_body(conn, _config, _challenge), do: {conn, :unavailable}

  defp fetch_authenticated_body(conn, config, challenge) do
    with :ok <- Challenge.verify_server_binding(challenge, config.secret_key, config.realm),
         {:ok, body, conn} <- MPP.BodyReader.fetch(conn) do
      {conn, {:ok, body}}
    else
      {:error, %Plug.Conn{} = conn} -> {body_unavailable(conn), :unavailable}
      {:error, :invalid_challenge} -> {conn, :unavailable}
    end
  end

  @doc false
  @spec find_method_entry(Config.t(), Challenge.t()) :: {:ok, MethodEntry.t()} | {:error, Errors.t()}
  def find_method_entry(config, challenge) do
    case Enum.filter(config.method_entries, &(&1.method.method_name() == challenge.method)) do
      [] ->
        {:error, Errors.new(:method_unsupported, "Unknown payment method: #{challenge.method}")}

      # Preserve single-entry/session validation, including its pinned-field errors.
      [entry] ->
        {:ok, entry}

      entries ->
        case Enum.filter(entries, &(&1.request == challenge.request)) do
          [entry] -> {:ok, entry}
          _ -> {:error, Errors.new(:invalid_challenge, "Challenge request does not select a unique payment offer")}
        end
    end
  end

  # Delegates verification to the transport-neutral MPP.Verifier, then handles
  # the Plug-specific result (conn assigns, headers, error responses).
  defp verify_credential(conn, config, credential, entry) do
    store = Replay.store_for(config, entry)
    charge = entry.charge

    opts = [
      secret_key: config.secret_key,
      realm: config.realm,
      method: entry.method,
      charge: charge,
      method_config: entry.method_config,
      digest: config.digest,
      opaque: config.opaque,
      payment_replay: PaymentReplay.prepare(entry, credential, conn),
      claim: fn -> Replay.mark_used(store, credential) end
    ]

    case Replay.check_unused(store, credential) do
      {:error, %Errors{} = error} ->
        start_time = Telemetry.verify_start(credential, charge, %{realm: config.realm})
        Telemetry.verify_fail(credential, charge, start_time, error, %{realm: config.realm})
        respond_error(conn, config, error)

      :ok ->
        # Read the body only for an unused credential of this server.
        {conn, request_body} = request_body(conn, config, credential.challenge)

        before_payment = fn -> check_resource(conn, config.resource_check) end

        case Verifier.verify_with_payer(credential, [request_body: request_body] ++ opts, before_payment) do
          {:ok, receipt, payer} ->
            payment = PaymentSuccessContext.native(:http, config.realm, entry, credential, receipt, payer)

            conn
            |> Plug.Conn.assign(:mpp_payment, payment)
            |> Plug.Conn.assign(:mpp_receipt, receipt)
            |> assign_payer(payer)
            |> register_receipt_headers(receipt)

          {:resource_unavailable, status} ->
            resource_unavailable(conn, status)

          {:error, %Errors{} = error} ->
            respond_error(conn, config, error)
        end
    end
  end

  @doc false
  @spec check_resource(Plug.Conn.t(), resource_check() | nil) :: :ok | {:resource_unavailable, :not_found | :gone}
  def check_resource(_conn, nil), do: :ok

  def check_resource(conn, check) do
    case check.(conn) do
      :ok -> :ok
      status when status in [:not_found, :gone] -> {:resource_unavailable, status}
      _other -> raise ArgumentError, "MPP.Plug: :resource_check must return :ok, :not_found or :gone"
    end
  end

  defp resource_unavailable(conn, status) do
    conn
    |> Plug.Conn.delete_resp_header("www-authenticate")
    |> Plug.Conn.delete_resp_header("payment-required")
    |> Plug.Conn.put_resp_header("cache-control", "no-store")
    |> Plug.Conn.send_resp(status, "")
    |> Plug.Conn.halt()
  end

  defp assign_payer(conn, nil), do: conn
  defp assign_payer(conn, payer), do: Plug.Conn.assign(conn, :mpp_payer, payer)

  defp register_receipt_headers(conn, receipt) do
    receipt_header = Headers.format_receipt(receipt)

    Plug.Conn.register_before_send(conn, fn conn ->
      if conn.status in 200..299 do
        conn
        |> Plug.Conn.put_resp_header("payment-receipt", receipt_header)
        |> put_private_cache_control()
      else
        conn
      end
    end)
  end

  @doc false
  @spec put_private_cache_control(Plug.Conn.t()) :: Plug.Conn.t()
  def put_private_cache_control(conn) do
    # Plug.Conn seeds every response with `max-age=0, private, must-revalidate`.
    # Treat that default as unset so a 2xx with no app Cache-Control still ships
    # `private` (0.16.0 / spec §11.10).
    value =
      case Plug.Conn.get_resp_header(conn, "cache-control") do
        [] -> "private"
        ["max-age=0, private, must-revalidate"] -> "private"
        values -> merge_private(values)
      end

    conn
    |> Plug.Conn.delete_resp_header("cache-control")
    |> Plug.Conn.put_resp_header("cache-control", value)
  end

  defp merge_private(values) do
    value = Enum.join(values, ", ")

    if value |> String.split(",") |> Enum.any?(&(String.downcase(String.trim(&1)) == "private")) do
      value
    else
      value <> ", private"
    end
  end

  # Sends an error response with RFC 9457 error body.
  # Only 402 responses include WWW-Authenticate challenge headers.
  defp respond_error(conn, config, %Errors{status: 402} = error) do
    case challenge_config(conn, config) do
      {:ok, conn, config} ->
        entries = filter_method_entries_by_accept_payment(conn, config.method_entries)

        challenges =
          Enum.map(entries, fn entry ->
            challenge = generate_challenge(config, entry)
            Telemetry.challenge(challenge, entry.charge, %{realm: config.realm})
            challenge
          end)

        challenge_headers = Enum.map(challenges, &{"www-authenticate", Headers.format_challenge(&1)})
        error = payment_problem(error, challenges, entries)

        conn
        |> Plug.Conn.prepend_resp_headers(challenge_headers)
        |> X402Plug.put_challenge(config.x402)
        |> send_error(error)

      {:error, conn} ->
        send_error(conn, Errors.new(:bad_request, "Request body is not available to compute the challenge digest"))
    end
  end

  defp respond_error(conn, _config, error), do: send_error(conn, error)

  @spec payment_problem(Errors.t(), [Challenge.t()], [MethodEntry.t()]) :: Errors.t()
  defp payment_problem(error, [], _entries), do: error

  defp payment_problem(error, [first | _], entries) do
    # All offers on a route share the credential header selected by requires_auth.
    hint = error.hint || payment_hint(error, entries, Challenge.credential_header(first))
    %{error | challenge_id: first.id, hint: hint}
  end

  @spec payment_hint(Errors.t(), [MethodEntry.t()], String.t()) :: String.t() | nil
  defp payment_hint(%Errors{type: "https://paymentauth.org/problems/" <> kind} = error, entries, header) do
    case kind do
      "payment-required" ->
        offers = Enum.map_join(entries, " or ", &offer/1)

        "#{offers}. Use your wallet to review one WWW-Authenticate Challenge and create a Credential. " <>
          "Retry the same request with #{header}: Payment <credential>. See https://mpp.dev/tools/wallet.md"

      "malformed-credential" ->
        "If you already paid, check the payment status first. Otherwise, use your wallet to rebuild " <>
          "the Credential from WWW-Authenticate and retry with #{header}: Payment <credential>."

      kind when kind in ["payment-expired", "invalid-challenge"] ->
        "Do not reuse this Credential. Check whether the payment settled before using a fresh Challenge from WWW-Authenticate."

      "invalid-payload" ->
        "Match the Credential payload to the method and intent in WWW-Authenticate. Check whether the payment settled before retrying."

      kind when kind in ["verification-failed", "payment-insufficient"] ->
        verification_hint(error.retry_after)

      "payment-action-required" ->
        "Complete the requested action with your payment provider. Check the payment status before retrying."

      _ ->
        nil
    end
  end

  defp payment_hint(_error, _entries, _header), do: nil

  @spec verification_hint(pos_integer() | nil) :: String.t()
  defp verification_hint(nil), do: "Check the payment status, amount and recipient with your wallet before paying again."

  defp verification_hint(seconds) do
    unit = if seconds == 1, do: "second", else: "seconds"
    "Check the payment status with your wallet. Wait at least #{seconds} #{unit} before retrying. Do not pay twice."
  end

  # Quote only bounded payment terms from the advertised intent, never method_config or free text.
  @spec offer(MethodEntry.t()) :: String.t()
  defp offer(%MethodEntry{method: module, charge: charge}) do
    method = module.method_name()
    name = "#{method}/#{intent_name(charge)}"

    cond do
      byte_size(method) > 32 -> "Payment"
      byte_size(charge.amount) > 78 -> name
      not Regex.match?(~r/\A(?:[a-zA-Z]{3}|0x[0-9a-fA-F]{40})\z/, charge.currency) -> name
      true -> offer_terms(name, offer_price(method, charge), charge)
    end
  end

  @typep pricing_intent :: Charge.t() | Session.t() | Subscription.t()

  @spec offer_terms(String.t(), String.t(), pricing_intent()) :: String.t()
  defp offer_terms(name, price, %Charge{}), do: "#{name}: #{price}"

  defp offer_terms(name, price, %Session{unit_type: unit}) do
    unit = if is_binary(unit) and unit =~ ~r/\A[a-zA-Z0-9_-]{1,32}\z/, do: unit, else: "unit"
    "#{name}: #{price} per #{unit}"
  end

  defp offer_terms(name, price, %Subscription{period_count: count, period_unit: unit}) do
    cond do
      count == "1" -> "#{name}: #{price} every #{unit}"
      count =~ ~r/\A[1-9][0-9]{0,19}\z/ -> "#{name}: #{price} every #{count} #{unit}s"
      true -> name
    end
  end

  @spec offer_price(String.t(), pricing_intent()) :: String.t()
  defp offer_price(method, %{amount: amount, currency: currency, method_details: details}) do
    currency_key = String.downcase(currency, :ascii)
    chain = if is_map(details), do: details["chainId"]

    cond do
      method == "stripe" and currency_key == "usd" ->
        "#{format_units(amount, 2)} USD"

      method == "tempo" and chain in [4217, 42_431] ->
        case tempo_symbol(currency_key, chain) do
          nil -> "#{amount} base units of #{currency}"
          symbol -> "#{format_units(amount, 6)} #{symbol}" <> if(chain == 42_431, do: " (testnet)", else: "")
        end

      true ->
        "#{amount} base units of #{currency}"
    end
  end

  @spec tempo_symbol(String.t(), integer()) :: String.t() | nil
  defp tempo_symbol("0x20c0000000000000000000006a37da5c996874be", _chain), do: "OUSD"
  defp tempo_symbol("0x20c0000000000000000000000000000000000000", _chain), do: "pathUSD"
  defp tempo_symbol("0x20c000000000000000000000b9537d11c60e8b50", 4217), do: "USDC.e"
  defp tempo_symbol("0x20c0000000000000000000009e8d7eb59b783726", 42_431), do: "USDC.e"
  defp tempo_symbol(_currency, _chain), do: nil

  @spec format_units(String.t(), pos_integer()) :: String.t()
  defp format_units(amount, decimals) do
    digits = amount |> String.trim_leading("0") |> String.pad_leading(decimals + 1, "0")
    {whole, fraction} = String.split_at(digits, -decimals)

    case String.trim_trailing(fraction, "0") do
      "" -> whole
      fraction -> whole <> "." <> fraction
    end
  end

  # Resolve the digest once for all offers advertised in this response.
  defp challenge_config(conn, %Config{digest: true} = config), do: resolve_challenge_digest(conn, config)

  defp challenge_config(conn, %Config{x402: %X402Plug{digest: true}} = config), do: resolve_challenge_digest(conn, config)

  defp challenge_config(conn, config), do: {:ok, conn, config}

  defp resolve_challenge_digest(conn, %Config{digest: native, x402: x402} = config) do
    with {:ok, digest, conn} <- MPP.BodyReader.fetch_digest(conn) do
      x402 = if match?(%X402Plug{digest: true}, x402), do: %{x402 | digest: digest}, else: x402
      {:ok, conn, %{config | digest: if(native == true, do: digest, else: native), x402: x402}}
    end
  end

  defp send_error(conn, error) do
    conn =
      case error.retry_after do
        seconds when is_integer(seconds) -> Plug.Conn.put_resp_header(conn, "retry-after", Integer.to_string(seconds))
        nil -> conn
      end

    conn
    |> Plug.Conn.put_resp_header("cache-control", "no-store")
    |> Plug.Conn.put_resp_content_type("application/problem+json")
    |> Plug.Conn.send_resp(error.status, Errors.to_json(error))
    |> Plug.Conn.halt()
  end

  defp filter_method_entries_by_accept_payment(conn, method_entries) do
    header =
      case Plug.Conn.get_req_header(conn, "accept-payment") do
        [] -> nil
        [value | _] -> value
      end

    AcceptPayment.apply_header(method_entries, header, fn entry ->
      {entry.method.method_name(), intent_name(entry.charge)}
    end)
  end

  defp intent_name(%Charge{}), do: "charge"
  defp intent_name(%Session{}), do: "session"
  defp intent_name(%Subscription{}), do: "subscription"

  # Generates a fresh challenge for a specific method entry. Public (but
  # undocumented) so the MCP server adapter (`MPP.Mcp`) can reuse the exact same
  # challenge-generation logic instead of duplicating it. With no HTTP body,
  # a per-request digest is absent. HTTP issuance resolves it in challenge_config/2.
  @doc false
  @spec generate_challenge(Config.t(), MethodEntry.t()) :: Challenge.t()
  def generate_challenge(config, entry) do
    params =
      [
        realm: config.realm,
        method: entry.method.method_name(),
        intent: config.intent,
        request: entry.request,
        nonce: config.challenge_nonce
      ]
      |> maybe_add(:expires, compute_expires(config.expires_in))
      |> maybe_add(:digest, if(is_binary(config.digest), do: config.digest))
      |> maybe_add(:opaque, issued_opaque(config, entry))
      |> maybe_add(:header, advertised_header(config))

    Challenge.create(params, config.secret_key)
  end

  defp issued_opaque(%Config{intent: "charge", opaque: opaque}, %MethodEntry{
         method: Tempo,
         method_config: %{"credential_grace_ms" => ms}
       })
       when ms > 0, do: ChallengeMeta.with_hash_grace(opaque)

  defp issued_opaque(config, _entry), do: config.opaque

  # Computes an RFC 3339 expiration timestamp from a TTL in seconds.
  defp compute_expires(seconds) when is_integer(seconds) do
    DateTime.utc_now()
    |> DateTime.shift(second: seconds)
    |> DateTime.to_iso8601()
  end

  # Appends a keyword pair only if the value is non-nil.
  defp maybe_add(params, _key, nil), do: params
  defp maybe_add(params, key, value), do: Keyword.put(params, key, value)

  defp advertised_header(%Config{requires_auth: true}), do: Challenge.payment_authorization_header()
  defp advertised_header(%Config{}), do: nil

  # Fetches a required option or raises with a clear message.
  defp require_opt!(opts, key) do
    case Keyword.fetch(opts, key) do
      {:ok, value} -> value
      :error -> raise ArgumentError, "MPP.Plug requires the :#{key} option"
    end
  end
end
