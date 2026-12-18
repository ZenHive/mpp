defmodule MPP.Methods.Stripe do
  @moduledoc """
  Stripe payment method for one-time charges and recurring subscriptions.

  The client creates a Shared Payment Granted Token (SPT) via Stripe, includes
  it in the credential payload, and the server creates a PaymentIntent with
  `confirm: true` to charge it immediately.

  ## Configuration

  Pass Stripe-specific config via `:method_config` in `MPP.Plug` opts:

      plug MPP.Plug,
        secret_key: "a-random-secret-of-at-least-32-bytes",
        realm: "api.example.com",
        method: MPP.Methods.Stripe,
        amount: "5000",
        currency: "usd",
        method_config: %{
          "stripe_secret_key" => "sk_test_...",
          "network_id" => "profile_1Mqx...",
          "payment_method_types" => ["card"]
        }

  ## Config Keys

    * `"stripe_secret_key"` — (required) Stripe secret key for PaymentIntent creation
    * `"network_id"` — (required) Stripe Business Network profile ID
    * `"payment_method_types"` — (optional) accepted payment methods, defaults to `["card"]`
    * `"livemode"` — (optional) boolean indicating whether the profile accepts live payments
    * `"connect"` — (optional) server-side Stripe Connect settlement policy (see below)
    * `"realm"` — (optional, injected by Plug) server realm for analytics metadata

  ## Stripe Connect settlement

  Pass a `"connect"` map in `method_config` to route the resulting PaymentIntent
  to a connected account (destination charge, direct charge, or application-fee
  split). Connect settlement is a **server-only credential** — it is merged into
  the charge at verify time and is **never serialized into the public 402
  challenge**, matching the mppx reference (`src/stripe/server/Charge.ts`, where
  `connect` is documented as "Not included in MPP challenges").

      method_config: %{
        "stripe_secret_key" => "sk_test_...",
        "network_id" => "profile_1Mqx...",
        "connect" => %{
          # Destination charge: platform is merchant of record, funds routed on.
          "transfer_data" => %{"destination" => "acct_seller", "amount" => 4000},
          "application_fee_amount" => 500,
          "on_behalf_of" => "acct_seller",
          "transfer_group" => "order_42",
          # Direct charge: run the PaymentIntent on the connected account itself.
          "stripe_account" => "acct_seller"
        }
      }

  Wire mapping applied to the PaymentIntent (form-encoded), per the mppx reference:

    * `"application_fee_amount"` (integer) → `application_fee_amount`
    * `"on_behalf_of"` (string) → `on_behalf_of`
    * `"transfer_data"` `%{"destination" => ..., "amount" => ...}` →
      `transfer_data[destination]` / `transfer_data[amount]`
    * `"transfer_group"` (string) → `transfer_group`
    * `"stripe_account"` (string) → `Stripe-Account` request header

  Settlement is validated against the charge amount before the PaymentIntent is
  created: account ids must be non-empty, fee/transfer amounts must be
  non-negative integers not exceeding the payment amount.

  ## Credential Payload

  Charge credentials contain:

    * `"spt"` — (required) Stripe Shared Payment Granted Token (e.g., `"spt_1N4..."`)
    * `"externalId"` — (optional) caller-provided correlation ID, echoed in receipt

  Subscription credentials contain a required `"paymentMethod"` and an
  optional existing `"customer"`. Subscription activation follows the
  constrained Stripe Billing profile in `draft-stripe-subscription-00`.
  """

  use MPP.Method
  use Descripex, namespace: "/methods"

  alias MPP.Errors
  alias MPP.Intents.Charge
  alias MPP.Intents.Subscription
  alias MPP.Methods.Shared
  alias MPP.Methods.Stripe.Subscription, as: StripeSubscription
  alias MPP.Receipt
  alias MPP.Subscription.Store

  require Logger

  @stripe_api_url "https://api.stripe.com/v1/payment_intents"
  @internal_payment_error_detail "An internal payment error occurred."

  # PaymentIntent statuses that hold no charge. Any other status that is not
  # `succeeded` (`processing`, `requires_capture`, or one this code does not
  # know) may still charge (mppx stripe/server/Charge.ts `notChargedStatuses`,
  # mpp-rs stripe/error.rs `is_not_charged_status`).
  @not_charged_statuses ~w(canceled requires_confirmation requires_payment_method)
  @refusal_error_types ~w(card_error invalid_request_error)

  # Fixed, payer-safe detail per refusal class, as mppx's `stripeChargeReasons`
  # and mpp-rs's `StripeChargeCode::reason`. Stripe's own message and
  # decline code never reach the client.
  @card_declined_detail "Stripe declined the payment method"
  @amount_too_small_detail "the amount is below the Stripe minimum for this payment method"
  @token_rejected_detail "Stripe rejected the shared payment token"
  @request_rejected_detail "Stripe rejected the payment request"
  @payment_failed_detail "the Stripe payment did not succeed"

  # Stripe API version with `.preview` suffix — required for
  # `shared_payment_granted_token` (SPTs are in private preview). Keep in sync
  # with mppx's `stripePreviewVersion` (refs/mppx/src/stripe/internal/constants.ts).
  @stripe_preview_version "2026-07-29.preview"

  @required_config_keys ~w(stripe_secret_key network_id)

  api(:method_name, "Return the payment method identifier for Stripe.")

  @impl MPP.Method
  @spec method_name() :: String.t()
  def method_name, do: "stripe"

  api(:credential_types, "Return the Stripe charge payload types. Stripe uses SPT tokens, not typed hash payloads.")

  @impl MPP.Method
  @spec credential_types() :: [String.t()]
  def credential_types, do: []

  api(
    :validate_config!,
    "Validate Stripe method_config at init time. Raises on missing `stripe_secret_key` or `network_id`.",
    params: [
      config: [kind: :value, description: "method_config map to validate"]
    ],
    returns: %{type: :atom, description: "`:ok` on success, raises `ArgumentError` on missing keys"}
  )

  @impl MPP.Method
  @spec validate_config!(map()) :: :ok
  def validate_config!(%{"intent" => "subscription"} = config) do
    StripeSubscription.validate_config!(config)
  end

  def validate_config!(config) do
    missing = Enum.filter(@required_config_keys, &is_nil(config[&1]))

    if missing != [] do
      raise ArgumentError,
            "MPP.Methods.Stripe requires these keys in method_config: #{Enum.join(missing, ", ")}"
    end

    if Map.has_key?(config, "livemode") and not is_boolean(config["livemode"]) do
      raise ArgumentError, "MPP.Methods.Stripe requires livemode to be a boolean"
    end

    :ok
  end

  api(:verify, "Verify a Stripe SPT credential by creating a PaymentIntent with `confirm: true`.",
    params: [
      payload: [
        kind: :value,
        description: "Credential payload map containing `\"spt\"` (Stripe Shared Payment Granted Token)"
      ],
      charge: [
        kind: :value,
        description: "Charge intent struct with amount, currency, and method_details (including `stripe_secret_key`)"
      ]
    ],
    returns: %{type: :tagged_tuple, description: "`{:ok, receipt}` on success, `{:error, error}` on failure"},
    errors: [:invalid_payload, :verification_failed, :payment_action_required, :internal_payment_error]
  )

  @impl MPP.Method
  @spec verify(map(), Charge.t() | Subscription.t()) :: {:ok, Receipt.t()} | {:error, Errors.t()}
  def verify(payload, %Subscription{} = subscription) do
    StripeSubscription.verify(payload, subscription)
  end

  def verify(payload, %Charge{} = charge) do
    with {:ok, receipt, _payer} <- verify_with_payer(payload, charge), do: {:ok, receipt}
  end

  api(
    :verify_with_payer,
    "Verify a Stripe payment credential and return `{:ok, receipt, payer}`.",
    params: [
      payload: [kind: :value, description: "Stripe credential payload map"],
      charge_or_subscription: [kind: :value, description: "`%Charge{}` or `%Subscription{}` intent struct"]
    ],
    returns: %{
      type: :tagged_tuple,
      description: "`{:ok, receipt, payer}` on success (payer string or nil), `{:error, %Errors{}}` on failure"
    }
  )

  @impl MPP.Method
  @spec verify_with_payer(map(), Charge.t() | Subscription.t()) ::
          {:ok, Receipt.t(), String.t() | nil} | {:error, Errors.t()}
  def verify_with_payer(payload, %Subscription{} = subscription) do
    with {:ok, receipt} <- StripeSubscription.verify(payload, subscription) do
      store = Store.for_method(subscription.method_details["subscription_store"], "stripe")
      invoice = receipt.reference

      payer =
        case Store.get(store, receipt.subscription_id) do
          {:ok, %{method: "stripe", payments: %{0 => %{reference: ^invoice}}, method_state: %{customer_id: id}}} ->
            customer_id(id)

          _ ->
            nil
        end

      {:ok, receipt, payer}
    end
  end

  def verify_with_payer(payload, %Charge{} = charge) do
    config = charge.method_details || %{}

    with :ok <- check_external_id_binding(payload, charge),
         {:ok, spt} <- extract_spt(payload),
         {:ok, stripe_secret_key} <- Shared.require_config(config, "stripe_secret_key", "Stripe"),
         {:ok, settlement} <- resolve_connect_settlement(config, charge),
         {:ok, pi} <- create_payment_intent(spt, charge, stripe_secret_key, config, settlement) do
      check_status(pi, charge)
    end
  end

  api(
    :challenge_method_details,
    "Return the Stripe network, payment method types and optional livemode for the 402 challenge.",
    params: [
      charge: [
        kind: :value,
        description:
          "Charge struct with method_details containing `network_id` and optional `payment_method_types` and `livemode`"
      ]
    ],
    returns: %{
      type: :map_or_nil,
      description: "Map with `networkId`, `paymentMethodTypes` and optional `livemode`, or `nil` without a network ID"
    }
  )

  @impl MPP.Method
  @spec challenge_method_details(Charge.t() | Subscription.t()) :: map() | nil
  def challenge_method_details(%Subscription{} = subscription) do
    StripeSubscription.challenge_method_details(subscription)
  end

  def challenge_method_details(%Charge{} = charge) do
    config = charge.method_details || %{}

    case config["network_id"] do
      nil ->
        nil

      network_id ->
        types = config["payment_method_types"] || ["card"]
        Map.merge(%{"networkId" => network_id, "paymentMethodTypes" => types}, Map.take(config, ["livemode"]))
    end
  end

  # Extracts the SPT from the credential payload.
  defp extract_spt(%{"spt" => spt}) when is_binary(spt) and byte_size(spt) > 0, do: {:ok, spt}
  defp extract_spt(_), do: {:error, Errors.new(:invalid_payload, "Missing or invalid 'spt' field in credential payload")}

  # Rejects credentials whose externalId disagrees with the route request (mppx #537).
  defp check_external_id_binding(_payload, %Charge{external_id: nil}), do: :ok

  defp check_external_id_binding(payload, %Charge{external_id: request_id}) do
    case payload["externalId"] do
      cred_id when cred_id == request_id -> :ok
      _ -> {:error, Errors.new(:invalid_challenge, "credential externalId does not match this route request")}
    end
  end

  # Resolves the optional Stripe Connect settlement policy from server-only
  # method_config. Returns {:ok, nil} when no `connect` map is configured, or an
  # error when the configured settlement is invalid for this charge amount.
  # Connect settlement is never carried in the public challenge — it is merged
  # into method_details at verify time (see MPP.Plug / MPP.Verifier).
  defp resolve_connect_settlement(config, %Charge{} = charge) do
    case config["connect"] do
      nil -> {:ok, nil}
      settlement when is_map(settlement) -> validate_connect_settlement(settlement, charge.amount)
      _ -> {:error, connect_error("Stripe Connect settlement must be a map.")}
    end
  end

  # Validates Connect settlement fields against the payment amount, mirroring the
  # mppx reference (`validateConnectSettlement` in src/stripe/server/Charge.ts):
  # account ids non-empty; fee/transfer amounts non-negative integers ≤ amount.
  defp validate_connect_settlement(settlement, amount) do
    with {:ok, payment_amount} <- parse_amount(amount),
         :ok <- validate_account(settlement["stripe_account"], "stripe_account"),
         :ok <- validate_account(settlement["on_behalf_of"], "on_behalf_of"),
         :ok <- validate_settlement_amount(settlement["application_fee_amount"], payment_amount, "application_fee_amount"),
         :ok <- validate_transfer_group(settlement["transfer_group"]),
         :ok <- validate_transfer_data(settlement["transfer_data"], payment_amount) do
      {:ok, settlement}
    end
  end

  # mppx enforces `transferGroup: string` via its TS types; the runtime
  # equivalent here keeps a misconfigured non-string value from raising in
  # URI.encode_query at request time.
  defp validate_transfer_group(nil), do: :ok
  defp validate_transfer_group(value) when is_binary(value), do: :ok
  defp validate_transfer_group(_value), do: {:error, connect_error("Stripe Connect transfer_group must be a string.")}

  defp parse_amount(amount) when is_binary(amount) do
    case Integer.parse(amount) do
      {n, ""} when n >= 0 -> {:ok, n}
      _ -> {:error, connect_error("Stripe amount must be a non-negative integer.")}
    end
  end

  defp parse_amount(_), do: {:error, connect_error("Stripe amount must be a non-negative integer.")}

  defp validate_account(nil, _name), do: :ok
  defp validate_account(value, _name) when is_binary(value) and byte_size(value) > 0, do: :ok
  defp validate_account(_value, name), do: {:error, connect_error("Stripe Connect #{name} must be non-empty.")}

  defp validate_settlement_amount(nil, _payment_amount, _name), do: :ok

  defp validate_settlement_amount(value, payment_amount, name) when is_integer(value) and value >= 0 do
    if value <= payment_amount do
      :ok
    else
      {:error, connect_error("Stripe Connect #{name} must be less than or equal to the PaymentIntent amount.")}
    end
  end

  defp validate_settlement_amount(_value, _payment_amount, name) do
    {:error, connect_error("Stripe Connect #{name} must be a non-negative integer.")}
  end

  defp validate_transfer_data(nil, _payment_amount), do: :ok

  defp validate_transfer_data(%{"destination" => dest} = transfer_data, payment_amount)
       when is_binary(dest) and byte_size(dest) > 0 do
    validate_settlement_amount(transfer_data["amount"], payment_amount, "transfer_data.amount")
  end

  defp validate_transfer_data(transfer_data, _payment_amount) when is_map(transfer_data) do
    {:error, connect_error("Stripe Connect transfer_data.destination must be non-empty.")}
  end

  defp validate_transfer_data(_transfer_data, _payment_amount) do
    {:error, connect_error("Stripe Connect transfer_data must be a map.")}
  end

  defp connect_error(detail), do: Errors.new(:verification_failed, detail)

  # Creates a Stripe PaymentIntent with the SPT and returns the response body.
  defp create_payment_intent(spt, charge, stripe_secret_key, config, settlement) do
    body = build_request_body(spt, charge, config, settlement)
    auth = Base.encode64(stripe_secret_key <> ":")

    idempotency_key =
      case config["challenge_id"] do
        nil -> "mpp_#{spt}"
        challenge_id -> "mpp_#{challenge_id}_#{spt}"
      end

    req_options = config["req_options"] || []

    headers =
      [
        {"authorization", "Basic #{auth}"},
        {"idempotency-key", idempotency_key},
        {"content-type", "application/x-www-form-urlencoded"},
        {"stripe-version", @stripe_preview_version}
      ] ++ stripe_account_header(settlement)

    result =
      Req.request(
        [
          url: @stripe_api_url,
          method: :post,
          headers: headers,
          body: URI.encode_query(body, :www_form),
          # A 3xx must never be followed: it is classified like any other
          # response whose outcome is unknown.
          redirect: false,
          # The body is decoded once, after the status and replay checks, so a
          # 409 or a replayed response with an unreadable body is still
          # recognized.
          decode_body: false
        ],
        req_options
      )

    case result do
      {:ok, %Req.Response{} = response} ->
        classify_response(response)

      {:error, exception} ->
        # No response: Stripe may have created and confirmed the PaymentIntent.
        Logger.warning("MPP.Methods.Stripe: PaymentIntent request failed: #{Exception.message(exception)}")
        {:error, Errors.new(:internal_payment_error, @internal_payment_error_detail)}
    end
  end

  # Builds the form-encoded body for PaymentIntent creation.
  defp build_request_body(spt, charge, config, settlement) do
    base = [
      {"amount", charge.amount},
      # Stripe's API documents a lowercase ISO 4217 code. The intent layer keeps
      # the operator's string verbatim (wire parity with mpp-rs/mppx), so the
      # normalization belongs here, at the provider boundary.
      {"currency", String.downcase(charge.currency)},
      {"confirm", "true"},
      {"shared_payment_granted_token", spt},
      {"automatic_payment_methods[enabled]", "true"},
      {"automatic_payment_methods[allow_redirects]", "never"}
    ]

    base ++ build_metadata(config) ++ connect_body_params(settlement)
  end

  # Maps the Connect settlement policy to form-encoded PaymentIntent params, in
  # the same field order as the mppx reference (`createWithSecretKey`).
  defp connect_body_params(nil), do: []

  defp connect_body_params(settlement) do
    []
    |> put_int_param("application_fee_amount", settlement["application_fee_amount"])
    |> put_str_param("on_behalf_of", settlement["on_behalf_of"])
    |> put_transfer_data_params(settlement["transfer_data"])
    |> put_str_param("transfer_group", settlement["transfer_group"])
  end

  defp put_str_param(params, _key, nil), do: params
  defp put_str_param(params, key, value), do: params ++ [{key, value}]

  defp put_int_param(params, _key, nil), do: params
  defp put_int_param(params, key, value), do: params ++ [{key, Integer.to_string(value)}]

  defp put_transfer_data_params(params, nil), do: params

  defp put_transfer_data_params(params, %{"destination" => destination} = transfer_data) do
    put_int_param(
      params ++ [{"transfer_data[destination]", destination}],
      "transfer_data[amount]",
      transfer_data["amount"]
    )
  end

  # Routes a direct charge onto the connected account via the Stripe-Account header.
  defp stripe_account_header(nil), do: []

  defp stripe_account_header(settlement) do
    case settlement["stripe_account"] do
      nil -> []
      account -> [{"stripe-account", account}]
    end
  end

  # Builds analytics metadata key-value pairs for Stripe PaymentIntent.
  defp build_metadata(config) do
    metadata = [
      {"metadata[mpp_version]", "1"},
      {"metadata[mpp_is_mpp]", "true"}
    ]

    metadata =
      case config["challenge_id"] do
        nil -> metadata
        id -> metadata ++ [{"metadata[mpp_challenge_id]", id}]
      end

    case config["realm"] do
      nil -> metadata
      realm -> metadata ++ [{"metadata[mpp_server_id]", realm}]
    end
  end

  # Classifies a PaymentIntent response (mppx #1493/#1571, mpp-rs #869/#890).
  #
  # A 409, or a non-5xx response Stripe marks `Idempotent-Replayed: true`
  # (https://docs.stripe.com/error-low-level#idempotency), means an earlier
  # request with this idempotency key is in flight or finished: the credential
  # was already used, whatever the body says. A 5xx leaves the outcome unknown,
  # even with idempotency markers. Only a 4xx carrying a readable, recognized
  # Stripe error is a definitive refusal; a 3xx, unreadable body, unrecognized
  # error type or a PaymentIntent that may still charge is an internal error,
  # so the client never gets a fresh 402 for a payment that may have gone
  # through.
  defp classify_response(%Req.Response{status: 409}), do: {:error, already_processing_error()}

  defp classify_response(%Req.Response{status: status} = response) when status >= 500 do
    log_charge_failure("PaymentIntent request failed", %{status_code: status, request_id: request_id(response)})
    {:error, Errors.new(:internal_payment_error, @internal_payment_error_detail)}
  end

  defp classify_response(%Req.Response{} = response) do
    if idempotent_replayed?(response) do
      {:error, Errors.new(:invalid_challenge, "Payment has already been processed.")}
    else
      classify_body(response, decode_json(response.body))
    end
  end

  defp classify_body(_response, {:ok, %{"error" => %{"type" => "idempotency_error"}}}),
    do: {:error, already_processing_error()}

  defp classify_body(_response, {:ok, %{"error" => %{"code" => "idempotency_key_in_use"}}}),
    do: {:error, already_processing_error()}

  # An unreadable 2xx body reaches check_status/2 as nil, which has no status.
  defp classify_body(%Req.Response{status: status}, decoded) when status in 200..299 do
    case decoded do
      {:ok, body} -> {:ok, body}
      :error -> {:ok, nil}
    end
  end

  defp classify_body(%Req.Response{status: status} = response, {:ok, %{"error" => %{} = error}})
       when status in 400..499 do
    fields = error_fields(error, status, request_id(response))
    log_charge_failure("PaymentIntent request refused", fields)
    {:error, refusal_error(fields)}
  end

  # A 3xx, or a 4xx without a readable Stripe error: nothing shows the request
  # was refused.
  defp classify_body(%Req.Response{status: status} = response, _decoded) do
    log_charge_failure("PaymentIntent outcome unknown", %{status_code: status, request_id: request_id(response)})
    {:error, Errors.new(:internal_payment_error, @internal_payment_error_detail)}
  end

  defp already_processing_error, do: Errors.new(:invalid_challenge, "Payment is already being processed.")

  defp idempotent_replayed?(response) do
    response
    |> Req.Response.get_header("idempotent-replayed")
    |> Enum.any?(&(&1 |> String.trim() |> String.downcase() == "true"))
  end

  # Decodes a raw JSON body exactly once. A body that decodes to a JSON string
  # (double-encoded JSON) is not unwrapped further.
  defp decode_json(body) when is_binary(body) do
    case Jason.decode(body) do
      {:ok, decoded} -> {:ok, decoded}
      {:error, _} -> :error
    end
  end

  defp decode_json(body) when is_map(body), do: {:ok, body}
  defp decode_json(_body), do: :error

  # Checks the PaymentIntent status and returns a receipt or error.
  defp check_status(%{"status" => "succeeded", "id" => pi_id} = pi, %Charge{} = charge) do
    receipt =
      Receipt.new(
        method: method_name(),
        reference: pi_id,
        external_id: charge.external_id
      )

    {:ok, receipt, customer_id(pi["customer"])}
  end

  defp check_status(%{"status" => "requires_action"}, _charge) do
    {:error, Errors.new(:payment_action_required, "PaymentIntent requires action (e.g., 3DS)")}
  end

  defp check_status(%{"status" => status} = pi, _charge) when status in @not_charged_statuses do
    log_charge_failure("PaymentIntent ended without a charge", %{payment_intent: pi["id"], status: status})
    {:error, Errors.new(:verification_failed, @payment_failed_detail)}
  end

  # `processing`, `requires_capture` or an unknown status: the PaymentIntent may
  # still charge, so the client must not be asked to pay again.
  defp check_status(%{"status" => status} = pi, _charge) do
    log_charge_failure("PaymentIntent outcome unknown", %{payment_intent: pi["id"], status: status})
    {:error, Errors.new(:internal_payment_error, @internal_payment_error_detail)}
  end

  defp check_status(_body, _charge) do
    Logger.warning("MPP.Methods.Stripe: PaymentIntent response is missing status")
    {:error, Errors.new(:internal_payment_error, @internal_payment_error_detail)}
  end

  defp error_fields(error, status, request_id) do
    {payment_intent, payment_intent_status} = payment_intent_fields(error["payment_intent"])

    %{
      status_code: status,
      request_id: request_id,
      type: non_empty_string(error["type"]),
      code: non_empty_string(error["code"]),
      decline_code: non_empty_string(error["decline_code"]),
      param: non_empty_string(error["param"]),
      payment_intent: payment_intent,
      status: payment_intent_status
    }
  end

  # Only an absent PaymentIntent, or one without a status, carries no status.
  # Any other shape is unreadable, so it cannot show that nothing was charged.
  defp payment_intent_fields(nil), do: {nil, nil}

  defp payment_intent_fields(%{} = payment_intent),
    do: {non_empty_string(payment_intent["id"]), embedded_status(payment_intent["status"])}

  defp payment_intent_fields(_payment_intent), do: {nil, :malformed}

  defp embedded_status(nil), do: nil
  defp embedded_status(status) when is_binary(status) and status != "", do: status
  defp embedded_status(_status), do: :malformed

  # Only the error types that report a refusal of this request are a definitive
  # "not charged"; any other or missing type leaves the outcome unknown.
  defp refusal_error(%{type: type, status: status} = fields) do
    if type in @refusal_error_types and (is_nil(status) or status in @not_charged_statuses) do
      Errors.new(:verification_failed, refusal_detail(fields))
    else
      Errors.new(:internal_payment_error, @internal_payment_error_detail)
    end
  end

  defp refusal_detail(%{code: "amount_too_small"}), do: @amount_too_small_detail
  defp refusal_detail(%{type: "card_error"}), do: @card_declined_detail

  # A `metadata[...]` key of that name is the merchant's field, not the token (mpp-rs #890).
  defp refusal_detail(%{param: "metadata[" <> _}), do: @request_rejected_detail

  defp refusal_detail(%{param: param}) when is_binary(param) do
    if String.contains?(param, "shared_payment_granted_token"),
      do: @token_rejected_detail,
      else: @request_rejected_detail
  end

  defp refusal_detail(_fields), do: @request_rejected_detail

  defp non_empty_string(value) when is_binary(value) and value != "", do: value
  defp non_empty_string(_value), do: nil

  defp request_id(response) do
    case Req.Response.get_header(response, "request-id") do
      [id | _] when id != "" -> id
      _ -> nil
    end
  end

  # Stripe's own fields stay in server-side logs for reconciliation and support.
  defp log_charge_failure(message, fields) do
    details =
      fields
      |> Enum.reject(fn {_key, value} -> is_nil(value) end)
      |> Enum.map_join(" ", fn {key, value} -> "#{key}=#{log_value(value)}" end)

    Logger.warning("MPP.Methods.Stripe: #{message} #{details}")
  end

  defp log_value(value) when is_binary(value), do: value
  defp log_value(value), do: inspect(value)

  defp customer_id(%{"id" => id}) when is_binary(id), do: customer_id(id)
  defp customer_id(id) when is_binary(id) and id != "", do: id
  defp customer_id(_), do: nil
end
