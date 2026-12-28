defmodule MPP.Verifier do
  @moduledoc """
  Transport-neutral payment credential verification.

  Implements the full MPP verification pipeline — Tier-1 HMAC challenge binding
  (server-realm provenance + expiry), Tier-2 pinned-field safety net, and
  method-specific verification — without any HTTP or transport dependency.

  `MPP.Plug` delegates to this module for HTTP transport. `MPP.Mcp` and
  the client SDK (Phase 12) can use it directly for JSON-RPC and other
  transports.

  ## Usage

      opts = [
        secret_key: "a-random-secret-of-at-least-32-bytes",
        realm: "api.example.com",
        method: MyApp.Payments.Stripe,
        charge: charge,
        method_config: %{"stripe_secret_key" => "sk_..."}
      ]

      case MPP.Verifier.verify(credential, opts) do
        {:ok, receipt} -> # payment verified
        {:error, %MPP.Errors{} = error} -> # verification failed
      end

  ## Options

    * `:secret_key` — (required) HMAC-SHA256 key for challenge verification, at
      least 32 bytes; a shorter key raises `ArgumentError`. A non-empty list
      `[current | previous]` accepts a challenge issued under any listed key
      (key rotation); every entry is validated the same way
    * `:realm` — (required) expected server protection space
    * `:method` — (required) module implementing `MPP.Method`
    * `:charge` — (required) `MPP.Intents.Charge.t()` or `MPP.Intents.Session.t()`
      for this endpoint. `:intent` is accepted as an alias.
    * `:method_config` — (optional) server-only config map, default `%{}`. For a
      session intent, `"reusable_challenges" => true` accepts a challenge that
      quoted another amount; see "Reusable session challenges"
    * `:digest` — (optional) a static endpoint digest or `true` to require
      the digest of the current request whenever its body is nonempty
    * `:request_body` — `{:ok, raw_body}`, `:unavailable`, or `:none` for a
      transport without a request body (MCP, JSON-RPC, WebSocket). When the
      credential's challenge carries a digest, the body's SHA-256 must match it.
      An unavailable or omitted body fails verification if the route uses
      `digest: true` or the challenge carries a digest.
    * `:opaque` — (optional) expected endpoint opaque value. It is matched as JSON
      without the members reserved for issued challenges (`_mpp_nonce`,
      `_mppx_nonce`, `_mppx_identity`, `_mppx_expiry_grace`); setting one of them
      here raises `ArgumentError`

  ## Verification tiers

  **Tier 1** — HMAC provenance using the server's configured realm (not the echoed
  realm) plus expiry. Failures return `:invalid_challenge` or `:payment_expired`.

  **Tier 2** — Field-by-field pinning of the credential's echoed challenge against
  this endpoint's configuration (realm, method, intent, request, digest, opaque).
  Failures return `:invalid_challenge` with a detail identifying the mismatched field.

  ## Reusable session challenges

  By default a credential's challenge must carry exactly this endpoint's request.
  With `"reusable_challenges" => true` in the method config of a session
  endpoint, a challenge pays for later requests until it expires: its request is
  matched on `currency`, `recipient`, `unitType` and the method details `chainId`,
  `escrowContract`, `operator` and `sessionProtocol`, but not on the quoted
  amount (mppx `reusableSessionBinding`,
  `refs/mppx/src/tempo/session/server/Session.ts:342-354`). The channel is
  charged this endpoint's own amount. Realm, method, intent, digest, opaque and
  expiry are checked as before, so endpoints that must not share challenges need
  different `:opaque` values.
  """

  use Descripex, namespace: "/protocol"

  alias MPP.BodyDigest
  alias MPP.Challenge
  alias MPP.Challenge.Meta, as: ChallengeMeta
  alias MPP.Credential
  alias MPP.Errors
  alias MPP.Intents.Charge
  alias MPP.Intents.Session
  alias MPP.Intents.Shared, as: Intent
  alias MPP.Intents.Subscription
  alias MPP.JCS
  alias MPP.Methods.Tempo
  alias MPP.Methods.Tempo.CredentialGrace
  alias MPP.Methods.Tempo.PaymentReplay
  alias MPP.Receipt
  alias MPP.Telemetry

  require Logger

  @internal_payment_error_detail "An internal payment error occurred."

  api(:verify, "Verify a payment credential against endpoint configuration. Transport-neutral.",
    params: [
      credential: [kind: :value, description: "Parsed MPP credential with echoed challenge and payment payload"],
      opts: [
        kind: :value,
        description:
          "Keyword list: :secret_key (HMAC key, at least 32 bytes, or a non-empty list of such keys for rotation), :realm, :method (module), :charge (Charge.t()), :method_config (optional map), :digest (static digest or true for per-request binding), :request_body (`{:ok, raw_body}`, `:unavailable` or `:none`)"
      ]
    ],
    returns: %{type: :tagged_tuple, description: "`{:ok, receipt}` on success, `{:error, %Errors{}}` on failure"},
    errors: [
      :invalid_challenge,
      :intent_mismatch,
      :method_mismatch,
      :payment_expired,
      :realm_mismatch,
      :request_mismatch,
      :invalid_payload,
      :internal_payment_error,
      :verification_failed
    ]
  )

  @spec verify(Credential.t(), keyword()) :: {:ok, Receipt.t()} | {:error, Errors.t()}
  def verify(%Credential{} = credential, opts) when is_list(opts), do: verify(credential, opts, fn -> :ok end)

  @doc false
  @spec verify(Credential.t(), keyword(), (-> :ok | {:resource_unavailable, :not_found | :gone})) ::
          {:ok, Receipt.t()} | {:error, Errors.t()} | {:resource_unavailable, :not_found | :gone}
  def verify(%Credential{} = credential, opts, before_payment) when is_list(opts) do
    with {:ok, receipt, _payer} <- verify_with_payer(credential, opts, before_payment), do: {:ok, receipt}
  end

  api(
    :verify_with_payer,
    "Verify a payment credential and return the method-authenticated payer, or nil when unavailable.",
    params: [
      credential: [kind: :value, description: "Parsed MPP credential with echoed challenge and payment payload"],
      opts: [
        kind: :value,
        description:
          "Keyword list: :secret_key (HMAC key, at least 32 bytes, or a non-empty list of such keys for rotation), :realm, :method (module), :charge (Charge.t()), :method_config (optional map), :digest (static digest or true for per-request binding), :request_body (`{:ok, raw_body}`, `:unavailable` or `:none`)"
      ]
    ],
    returns: %{
      type: :tagged_tuple,
      description: "`{:ok, receipt, payer}` on success (payer string or nil), `{:error, %Errors{}}` on failure"
    },
    errors: [
      :invalid_challenge,
      :intent_mismatch,
      :method_mismatch,
      :payment_expired,
      :realm_mismatch,
      :request_mismatch,
      :invalid_payload,
      :internal_payment_error,
      :verification_failed
    ]
  )

  @spec verify_with_payer(Credential.t(), keyword()) :: {:ok, Receipt.t(), String.t() | nil} | {:error, Errors.t()}
  def verify_with_payer(credential, opts), do: verify_with_payer(credential, opts, fn -> :ok end)

  @doc false
  @spec verify_with_payer(Credential.t(), keyword(), (-> :ok | {:resource_unavailable, :not_found | :gone})) ::
          {:ok, Receipt.t(), String.t() | nil} | {:error, Errors.t()} | {:resource_unavailable, :not_found | :gone}
  def verify_with_payer(%Credential{} = credential, opts, before_payment) when is_list(opts) do
    secret_key = opts |> require_opt!(:secret_key) |> Challenge.validate_secret_key!()
    realm = require_opt!(opts, :realm)
    method = require_opt!(opts, :method)
    charge = Keyword.get(opts, :intent) || require_opt!(opts, :charge)
    method_config = Keyword.get(opts, :method_config, %{})
    digest = Keyword.get(opts, :digest)
    opaque = Keyword.get(opts, :opaque)
    ChallengeMeta.validate_configured!(opaque)

    runtime_config =
      method_config
      |> Map.put("challenge_id", credential.challenge.id)
      |> Map.put("challenge_expires", credential.challenge.expires)
      |> Map.put("challenge_digest", credential.challenge.digest)
      |> Map.put("challenge_hash_grace", method == Tempo and ChallengeMeta.hash_grace?(credential.challenge.opaque))
      |> Map.put("challenge_nonce", ChallengeMeta.nonce?(credential.challenge.opaque))
      |> Map.put("realm", realm)
      |> Map.put("credential_source", credential.source)

    grace_ms = tempo_grace_ms(method, charge, credential.payload, runtime_config)
    charge_for_verify = merge_method_config(charge, runtime_config)
    start_time = Telemetry.verify_start(credential, charge, %{realm: realm})

    replay = Keyword.get(opts, :payment_replay)
    # Transports pass their single-use claim so the receipt event follows it.
    claim = Keyword.get(opts, :claim, fn -> :ok end)
    tier1 = verify_tier1(credential.challenge, secret_key, realm, grace_ms)

    result =
      with {:ok, expiry} <- PaymentReplay.check_expiry(replay, tier1),
           :ok <- verify_pinned_fields(credential.challenge, method, realm, charge, opaque, method_config),
           :ok <- verify_digest(credential.challenge, digest, Keyword.get(opts, :request_body)),
           :ok <- check_credential_type(credential, method, charge),
           :ok <- before_payment.() do
        PaymentReplay.settle(replay, expiry, fn -> verify_payment(method, credential.payload, charge_for_verify) end)
      else
        {:resource_unavailable, _reason} = unavailable ->
          unavailable

        {:error, :invalid_challenge} ->
          {:error, Errors.new(:invalid_challenge, "Challenge verification failed")}

        {:error, :payment_expired} ->
          {:error, Errors.new(:payment_expired, "Challenge has expired")}

        {:error, :missing_expires} ->
          {:error, Errors.new(:invalid_challenge, "Challenge missing required expires field")}

        {:error, :invalid_expires} ->
          {:error, Errors.new(:invalid_challenge, "Challenge expires is not a valid ISO 8601 timestamp")}

        {:error, reason}
        when reason in [
               :intent_mismatch,
               :method_mismatch,
               :realm_mismatch,
               :request_mismatch,
               :digest_mismatch,
               :opaque_mismatch,
               :currency_mismatch,
               :recipient_mismatch,
               :chain_id_mismatch
             ] ->
          {:error, Errors.new(:invalid_challenge, pinning_detail(reason, credential.challenge, charge))}

        {:error, %Errors{} = error} ->
          {:error, error}
      end

    case result do
      {:recovered, receipt, payer} ->
        Telemetry.verify_ok(credential, charge, start_time, %{realm: realm, recovered: true})
        with :ok <- claim.(), do: {:ok, receipt, payer}

      {:ok, receipt, payer} ->
        Telemetry.verify_ok(credential, charge, start_time, %{realm: realm})

        with :ok <- claim.() do
          Telemetry.receipt(credential, receipt, charge, %{realm: realm})
          {:ok, receipt, payer}
        end

      {:error, error} ->
        Telemetry.verify_fail(credential, charge, start_time, error, %{realm: realm})
        {:error, error}

      {:resource_unavailable, reason} ->
        Telemetry.verify_fail(credential, charge, start_time, reason, %{realm: realm})
        {:resource_unavailable, reason}
    end
  end

  defp tempo_grace_ms(Tempo, %Charge{}, %{"type" => "hash"}, runtime_config), do: CredentialGrace.window(runtime_config)

  defp tempo_grace_ms(_method, _charge, _payload, _runtime_config), do: 0

  # A bodiless HTTP request can answer a digest-free challenge or one that
  # explicitly binds the empty bytes (mpp-rs `verified_body`).
  defp verify_digest(%Challenge{digest: nil}, true, request_body) when request_body in [:none, {:ok, ""}], do: :ok
  defp verify_digest(_challenge, true, :none), do: {:error, :digest_mismatch}

  defp verify_digest(%Challenge{digest: digest}, true, request_body), do: check_body_digest(digest, request_body)

  defp verify_digest(%Challenge{digest: digest} = challenge, expected, request_body) do
    with :ok <- check_digest_match(challenge, expected) do
      if is_nil(digest) or request_body == :none, do: :ok, else: check_body_digest(digest, request_body)
    end
  end

  defp check_body_digest(digest, {:ok, body}) when is_binary(body) do
    if is_binary(digest) and BodyDigest.verify(digest, body) do
      :ok
    else
      {:error, Errors.new(:invalid_challenge, "Request body does not match the challenge digest")}
    end
  end

  defp check_body_digest(_digest, _unavailable) do
    {:error, Errors.new(:invalid_challenge, "Request body is not available to compare with the challenge digest")}
  end

  defp verify_payment(method, payload, charge) do
    result =
      if function_exported?(method, :verify_with_payer, 2),
        do: method.verify_with_payer(payload, charge),
        else: method.verify(payload, charge)

    case result do
      {:ok, receipt} when is_struct(charge, Session) ->
        {:ok, receipt, MPP.Session.Actions.verified_payer(charge, receipt)}

      {:ok, receipt} ->
        {:ok, receipt, nil}

      {:error, %Errors{}} = error ->
        error

      {:error, reason} ->
        Logger.warning("MPP.Verifier: payment verification failed: #{inspect(reason)}")
        {:error, Errors.new(:internal_payment_error, @internal_payment_error_detail)}

      result ->
        result
    end
  end

  # Tier 1: HMAC provenance (server realm) + expiry.
  defp verify_tier1(challenge, secret_key, server_realm, grace_ms) do
    with :ok <- Challenge.verify_server_binding(challenge, secret_key, server_realm) do
      check_expiration(challenge, grace_ms)
    end
  end

  # Tier 2: pinned field safety net — explicit field-by-field comparison against
  # endpoint configuration. Matches mpp-rs `verify_pinned_fields/2` semantics.
  defp verify_pinned_fields(challenge, method_module, expected_realm, charge, expected_opaque, method_config) do
    with :ok <- check_method_match(challenge, method_module),
         :ok <- check_intent_match(challenge, expected_intent(charge)),
         :ok <- check_realm_match(challenge, expected_realm),
         :ok <- check_opaque_match(challenge, expected_opaque),
         {:ok, request} <- decode_credential_request(challenge),
         :ok <- check_request_currency(request, charge),
         :ok <- check_request_recipient(request, charge),
         :ok <- check_request_chain_id(request, charge) do
      if reusable_challenge?(charge, method_config),
        do: check_reusable_binding(request, Intent.to_request(charge)),
        else: check_request_match(challenge, charge)
    end
  end

  defp pinning_detail(:intent_mismatch, challenge, charge) do
    "Credential intent '#{challenge.intent}' does not match this route's requirements (expected '#{expected_intent(charge)}')"
  end

  defp pinning_detail(:method_mismatch, challenge, _charge) do
    "Credential method '#{challenge.method}' does not match this route's requirements"
  end

  defp pinning_detail(:realm_mismatch, challenge, _charge) do
    "Credential realm '#{challenge.realm}' does not match this route's requirements"
  end

  defp pinning_detail(:request_mismatch, _challenge, _charge) do
    "Request parameters do not match this endpoint"
  end

  defp pinning_detail(:digest_mismatch, _challenge, _charge) do
    "Credential digest does not match this endpoint"
  end

  defp pinning_detail(:opaque_mismatch, _challenge, _charge) do
    "Credential opaque data does not match this route's requirements"
  end

  defp pinning_detail(:currency_mismatch, _challenge, charge) do
    "Credential currency does not match this route's requirements (expected '#{charge.currency}')"
  end

  defp pinning_detail(:recipient_mismatch, _challenge, _charge) do
    "Credential recipient does not match this route's requirements"
  end

  defp pinning_detail(:chain_id_mismatch, _challenge, charge) do
    expected = get_in(charge.method_details || %{}, ["chainId"])

    "Credential chainId does not match this route's requirements (expected '#{expected}')"
  end

  # `payload.type` names a first-class payload type (EVM spec §1.3 / Tempo
  # §5.2 / mpp-rs `PayloadType`). Any typed payload is gated on the method's
  # `credential_types/0` before `method.verify/2`; `type="hash"` additionally
  # requires the structural hash payload (parse lives on Credential). Untyped
  # payloads are not gated.
  defp check_credential_type(%Credential{payload: %{"action" => _action}}, _method, %Session{}), do: :ok

  defp check_credential_type(credential, method, _intent), do: check_credential_type(credential, method)

  defp check_credential_type(%Credential{payload: %{"type" => type} = payload}, method) when is_binary(type) do
    cond do
      type not in method.credential_types() ->
        {:error, Errors.new(:invalid_payload, ~s(type="#{type}" is not accepted by this payment method))}

      type == "hash" ->
        case Credential.parse_hash_payload(payload) do
          {:ok, _hash} -> :ok
          {:error, _reason} -> {:error, Errors.new(:invalid_payload, "hash payload requires 'hash' field")}
        end

      true ->
        :ok
    end
  end

  defp check_credential_type(%Credential{payload: %{"type" => _type}}, _method) do
    {:error, Errors.new(:invalid_payload, "credential payload 'type' must be a string")}
  end

  defp check_credential_type(_credential, _method), do: :ok

  defp check_intent_match(%Challenge{intent: intent}, intent), do: :ok
  defp check_intent_match(_challenge, _expected), do: {:error, :intent_mismatch}

  defp check_method_match(%Challenge{method: method_name}, method_module) do
    if method_module.method_name() == method_name, do: :ok, else: {:error, :method_mismatch}
  end

  defp check_realm_match(%Challenge{realm: realm}, realm), do: :ok
  defp check_realm_match(_challenge, _realm), do: {:error, :realm_mismatch}

  defp check_expiration(%Challenge{expires: nil}, _grace_ms), do: {:error, :missing_expires}

  defp check_expiration(%Challenge{expires: expires}, grace_ms) do
    case DateTime.from_iso8601(expires) do
      {:ok, expires_dt, _offset} ->
        if CredentialGrace.before_deadline?(expires_dt, grace_ms, DateTime.utc_now()) do
          :ok
        else
          {:error, :payment_expired}
        end

      {:error, _} ->
        {:error, :invalid_expires}
    end
  end

  defp expected_intent(%Charge{}), do: "charge"
  defp expected_intent(%Session{}), do: "session"
  defp expected_intent(%Subscription{}), do: "subscription"

  defp check_request_match(%Challenge{request: request}, charge) do
    expected =
      charge
      |> Intent.to_request()
      |> JCS.canonicalize()
      |> Base.url_encode64(padding: false)

    if request == expected, do: :ok, else: {:error, :request_mismatch}
  end

  defp reusable_challenge?(%Session{}, %{"reusable_challenges" => true}), do: true
  defp reusable_challenge?(_charge, _method_config), do: false

  defp check_reusable_binding(request, expected) do
    if reusable_binding(request) == reusable_binding(expected), do: :ok, else: {:error, :request_mismatch}
  end

  defp reusable_binding(request) do
    details = request["methodDetails"] || %{}

    {
      Map.take(request, ~w(currency recipient unitType)),
      Map.take(details, ~w(escrowContract operator sessionProtocol)),
      chain_id_string(details["chainId"])
    }
  end

  defp check_request_currency(%{"currency" => currency}, %{currency: expected}) do
    if currency == expected, do: :ok, else: {:error, :currency_mismatch}
  end

  defp check_request_currency(_request, _charge), do: {:error, :currency_mismatch}

  defp check_request_recipient(%{"recipient" => recipient}, %{recipient: expected}) when is_binary(expected) do
    if recipient == expected, do: :ok, else: {:error, :recipient_mismatch}
  end

  defp check_request_recipient(_request, %{recipient: nil}), do: :ok

  defp check_request_recipient(_request, %{recipient: _}), do: {:error, :recipient_mismatch}

  defp check_request_chain_id(request, %{method_details: %{"chainId" => expected}}) do
    actual = get_in(request, ["methodDetails", "chainId"])
    actual_str = chain_id_string(actual)

    if actual_str == chain_id_string(expected) do
      :ok
    else
      {:error, :chain_id_mismatch}
    end
  end

  defp check_request_chain_id(_request, _charge), do: :ok

  defp chain_id_string(value) when is_integer(value), do: Integer.to_string(value)
  defp chain_id_string(value) when is_binary(value), do: value
  defp chain_id_string(_), do: nil

  # Compared normalized, as mppx does (`BodyDigest_internal.normalize`,
  # refs/mppx/src/server/Mppx.ts): a challenge in flight carrying the bare
  # `sha-256=<base64>` form matches a route digest in the RFC 9530 form.
  defp check_digest_match(%Challenge{digest: digest}, digest), do: :ok

  defp check_digest_match(%Challenge{digest: digest}, expected) when is_binary(digest) and is_binary(expected) do
    if BodyDigest.normalize(digest) == BodyDigest.normalize(expected), do: :ok, else: {:error, :digest_mismatch}
  end

  defp check_digest_match(_challenge, _expected), do: {:error, :digest_mismatch}

  # The issuance nonce differs per challenge, so the route is matched on the rest of
  # the opaque (refs/mpp-rs/src/server/mpp/verify.rs `matched_opaque`).
  defp check_opaque_match(%Challenge{opaque: opaque}, expected) do
    if ChallengeMeta.same_route?(opaque, expected), do: :ok, else: {:error, :opaque_mismatch}
  end

  defp decode_credential_request(%Challenge{request: request}) do
    with {:ok, json} <- Base.url_decode64(request, padding: false),
         {:ok, map} <- Jason.decode(json),
         true <- is_map(map) do
      {:ok, map}
    else
      _ -> {:error, :request_mismatch}
    end
  end

  defp merge_method_config(charge, runtime_config) do
    merged = Map.merge(charge.method_details || %{}, runtime_config)
    %{charge | method_details: merged}
  end

  defp require_opt!(opts, key) do
    case Keyword.fetch(opts, key) do
      {:ok, value} -> value
      :error -> raise ArgumentError, "MPP.Verifier.verify/2 requires the :#{key} option"
    end
  end
end
