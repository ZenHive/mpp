defmodule MPP.Errors do
  @moduledoc """
  RFC 9457 Problem Details for MPP payment errors.

  Each error type maps to a problem URI under `https://paymentauth.org/problems/`,
  an HTTP status code, and a human-readable title. Use `to_map/1` to render an
  error as a JSON-compatible map for HTTP response bodies.

  ## Problem Types

  ### Charge / Core

    * `:payment_required` — no payment credential provided (402)
    * `:payment_insufficient` — payment amount too low (402)
    * `:payment_expired` — challenge has expired (402)
    * `:verification_failed` — payment proof is invalid (402)
    * `:method_unsupported` — payment method not accepted (400)
    * `:malformed_credential` — credential cannot be parsed (402)
    * `:invalid_challenge` — challenge ID doesn't match or is unknown (402)
    * `:credential_mismatch` — compatibility alias for `:invalid_challenge` (402)
    * `:invalid_payload` — credential payload doesn't match schema (402)
    * `:internal_payment_error` — unexpected payment-processor failure (500)
    * `:bad_request` — malformed request (400)
    * `:payment_action_required` — payment requires additional action, e.g. 3DS (402)
    * `:sponsor_capacity_exhausted` — fee sponsor capacity is temporarily unavailable (402)
    * `:settlement_failed` — verified payment reached a non-success terminal settlement (402)
    * `:settlement_unavailable` — settlement backend or required origin RPC is unavailable (503)
    * `:settlement_timeout` — settlement did not reach a terminal state before the server deadline (504)
    * `:payment_outcome_unknown` — a credential was sent and the request ended without a verdict (402);
      raised client-side as `MPP.Client.PaymentOutcomeUnknownError`

  ### Session

    * `:insufficient_balance` — insufficient balance in the payment channel (402)
    * `:invalid_signature` — voucher or close request signature is invalid (402)
    * `:signer_mismatch` — recovered signer is not authorized for this channel (402)
    * `:amount_exceeds_deposit` — voucher cumulative amount exceeds the channel deposit (402)
    * `:delta_too_small` — voucher amount increase is below the minimum delta (402)
    * `:channel_not_found` — no channel with this ID exists (410)
    * `:channel_closed` — channel is closed or finalized (410)
  """

  use Descripex, namespace: "/protocol"

  alias MPP.Methods.Tempo.MachineToken

  require Logger

  @base_uri "https://paymentauth.org/problems/"
  @internal_payment_error_uri @base_uri <> "internal-payment-error"
  # The problems that report a balance shortfall and may carry `fundingUrl`.
  @funding_problem_uris [@base_uri <> "verification-failed", @base_uri <> "session/insufficient-balance"]
  @internal_payment_error_detail "An internal payment error occurred."

  @problem_types %{
    payment_required: %{suffix: "payment-required", title: "Payment Required", status: 402},
    payment_insufficient: %{suffix: "payment-insufficient", title: "Payment Insufficient", status: 402},
    payment_expired: %{suffix: "payment-expired", title: "Payment Expired", status: 402},
    verification_failed: %{suffix: "verification-failed", title: "Verification Failed", status: 402},
    method_unsupported: %{suffix: "method-unsupported", title: "Method Unsupported", status: 400},
    malformed_credential: %{suffix: "malformed-credential", title: "Malformed Credential", status: 402},
    invalid_challenge: %{suffix: "invalid-challenge", title: "Invalid Challenge", status: 402},
    credential_mismatch: %{suffix: "invalid-challenge", title: "Invalid Challenge", status: 402},
    invalid_payload: %{suffix: "invalid-payload", title: "Invalid Payload", status: 402},
    # Core draft-01 problem registry; MCP maps this to -32603.
    internal_payment_error: %{
      suffix: "internal-payment-error",
      title: "Internal Payment Error",
      status: 500
    },
    bad_request: %{suffix: "bad-request", title: "Bad Request", status: 400},
    payment_action_required: %{
      suffix: "payment-action-required",
      title: "Payment Action Required",
      status: 402
    },
    sponsor_capacity_exhausted: %{
      uri: "https://zenhive.github.io/mpp/problems/sponsor-capacity-exhausted",
      title: "Sponsor Capacity Exhausted",
      status: 402
    },
    settlement_failed: %{suffix: "settlement-failed", title: "Settlement Failed", status: 402},
    settlement_unavailable: %{
      suffix: "server-error",
      title: "Settlement Backend Unavailable",
      status: 503
    },
    settlement_timeout: %{suffix: "server-error", title: "Settlement Timeout", status: 504},
    payment_outcome_unknown: %{suffix: "payment-outcome-unknown", title: "Payment Outcome Unknown", status: 402},
    # Session error types (Phase 10)
    insufficient_balance: %{
      suffix: "session/insufficient-balance",
      title: "Insufficient Balance",
      status: 402
    },
    invalid_signature: %{
      suffix: "session/invalid-signature",
      title: "Invalid Signature",
      status: 402
    },
    signer_mismatch: %{suffix: "session/signer-mismatch", title: "Signer Mismatch", status: 402},
    amount_exceeds_deposit: %{
      suffix: "session/amount-exceeds-deposit",
      title: "Amount Exceeds Deposit",
      status: 402
    },
    delta_too_small: %{suffix: "session/delta-too-small", title: "Delta Too Small", status: 402},
    channel_not_found: %{
      suffix: "session/channel-not-found",
      title: "Channel Not Found",
      status: 410
    },
    channel_closed: %{suffix: "session/channel-finalized", title: "Channel Closed", status: 410}
  }

  @type problem_type ::
          :payment_required
          | :payment_insufficient
          | :payment_expired
          | :verification_failed
          | :method_unsupported
          | :malformed_credential
          | :invalid_challenge
          | :credential_mismatch
          | :invalid_payload
          | :internal_payment_error
          | :bad_request
          | :payment_action_required
          | :sponsor_capacity_exhausted
          | :settlement_failed
          | :settlement_unavailable
          | :settlement_timeout
          | :payment_outcome_unknown
          | :insufficient_balance
          | :invalid_signature
          | :signer_mismatch
          | :amount_exceeds_deposit
          | :delta_too_small
          | :channel_not_found
          | :channel_closed

  @type t :: %__MODULE__{
          type: String.t(),
          title: String.t(),
          status: pos_integer(),
          detail: String.t(),
          retry_after: pos_integer() | nil,
          funding_url: String.t() | nil,
          hint: String.t() | nil,
          challenge_id: String.t() | nil
        }

  @enforce_keys [:type, :title, :status, :detail]
  defstruct [:type, :title, :status, :detail, :retry_after, :funding_url, :hint, :challenge_id]

  api(:new, "Create an RFC 9457 Problem Detail error for the given problem type.",
    params: [
      type: [kind: :value, description: "Problem type atom (e.g., `:payment_required`, `:verification_failed`)"],
      detail: [kind: :value, description: "Human-readable error detail string"]
    ],
    returns: %{type: :struct, description: "Error struct with `type` URI, `title`, `status`, and `detail`"},
    composes_with: [:to_map, :to_json]
  )

  @spec new(problem_type(), String.t()) :: t()
  def new(type, detail) when is_atom(type) and is_binary(detail) do
    case Map.fetch(@problem_types, type) do
      {:ok, problem} ->
        %__MODULE__{
          type: Map.get(problem, :uri, @base_uri <> Map.get(problem, :suffix, "")),
          title: problem.title,
          status: problem.status,
          detail: detail
        }

      :error ->
        raise ArgumentError, "unknown problem type: #{inspect(type)}"
    end
  end

  api(:to_json, "Render the error as an RFC 9457 Problem Details JSON string.",
    params: [
      error: [kind: :value, description: "Error struct to serialize"]
    ],
    returns: %{type: :string, description: "JSON string with `type`, `title`, `status`, `detail` keys"},
    composes_with: [:new, :to_map]
  )

  @spec to_json(t()) :: String.t()
  def to_json(%__MODULE__{} = error) do
    error
    |> to_map()
    |> Jason.encode!()
  end

  api(:to_map, "Render the error as an RFC 9457 Problem Details map with string keys.",
    params: [
      error: [kind: :value, description: "Error struct to render"]
    ],
    returns: %{type: :map, description: ~s(Map with `"type"`, `"title"`, `"status"`, `"detail"` keys)},
    composes_with: [:new, :to_json]
  )

  @spec to_map(t()) :: map()
  def to_map(%__MODULE__{} = error) do
    %{
      "type" => error.type,
      "title" => error.title,
      "status" => error.status,
      "detail" => client_detail(error)
    }
    |> put_member("fundingUrl", error.funding_url)
    |> put_payment_members(error)
  end

  @spec put_payment_members(map(), t()) :: map()
  defp put_payment_members(map, %__MODULE__{status: 402} = error) do
    map
    |> put_member("hint", error.hint)
    |> put_member("challengeId", error.challenge_id)
  end

  defp put_payment_members(map, _error), do: map

  @spec put_member(map(), String.t(), term()) :: map()
  defp put_member(map, key, value) when is_binary(value), do: Map.put(map, key, value)
  defp put_member(map, _key, _value), do: map

  api(:put_hint, "Attach public recovery guidance to a 402 problem.")

  @doc "Set the client-visible 402 hint. Supply only text safe to disclose to the payer."
  @spec put_hint(t(), String.t()) :: t()
  def put_hint(%__MODULE__{} = error, hint) when is_binary(hint), do: %{error | hint: hint}

  api(:put_challenge_id, "Associate a 402 problem with an advertised Challenge.")

  @doc "Set the public Challenge ID serialized as `challengeId` on a 402 response."
  @spec put_challenge_id(t(), String.t()) :: t()
  def put_challenge_id(%__MODULE__{} = error, id) when is_binary(id), do: %{error | challenge_id: id}

  api(:client_detail, "Return the detail string that may be sent to a remote client.",
    params: [
      error: [kind: :value, description: "Error struct to render"]
    ],
    returns: %{type: :string, description: "Fixed text for internal payment errors, otherwise the error's detail"},
    composes_with: [:to_map]
  )

  @doc """
  Return the detail string that may be sent to a remote client.

  An internal payment error always renders the fixed
  `"An internal payment error occurred."` text; any other detail it carries is
  logged server-side instead. Every other problem type keeps its detail.
  """
  @spec client_detail(t()) :: String.t()
  def client_detail(%__MODULE__{type: @internal_payment_error_uri, detail: @internal_payment_error_detail}),
    do: @internal_payment_error_detail

  def client_detail(%__MODULE__{type: @internal_payment_error_uri, detail: detail}) do
    Logger.error("MPP internal payment error: #{detail}")
    @internal_payment_error_detail
  end

  def client_detail(%__MODULE__{detail: detail}), do: detail

  api(:put_funding_url, "Attach the page where the payer can get the funds a payment lacked.",
    params: [
      error: [kind: :value, description: "An insufficient-balance or verification-failed error"],
      url: [kind: :value, description: "Link built by `MPP.Methods.Tempo.MachineToken.funding_url/3`, or `nil`"]
    ],
    returns: %{type: :struct, description: "Error with `funding_url` set and the link appended to `detail`"},
    composes_with: [:new, :to_map]
  )

  @doc """
  Attach the page where the payer can get the funds a payment lacked.

  The link is serialized as the `fundingUrl` RFC 9457 extension member and
  appended to `detail` as `" Add funds at <url>"` (mppx `PaymentError.fundingUrl`).
  `nil` returns the error unchanged.

  Only a balance shortfall carries a link, and only one written by
  `MPP.Methods.Tempo.MachineToken.funding_url/3`: the error must be an
  insufficient-balance or verification-failed problem and the URL must have
  that function's shape, otherwise this raises `ArgumentError`. The member is
  never derived from an error's `detail` text (mpp-rs #713, #714).
  """
  @spec put_funding_url(t(), String.t() | nil) :: t()
  def put_funding_url(%__MODULE__{} = error, nil), do: error

  def put_funding_url(%__MODULE__{type: type} = error, url) when type in @funding_problem_uris do
    if !MachineToken.funding_url?(url) do
      raise ArgumentError, "MPP.Errors.put_funding_url/2 accepts only a MACH funding link, got: #{inspect(url)}"
    end

    %{error | funding_url: url, detail: "#{error.detail} Add funds at #{url}"}
  end

  def put_funding_url(%__MODULE__{type: type}, _url) do
    raise ArgumentError, "MPP.Errors.put_funding_url/2 does not apply to #{type}"
  end

  api(:put_retry_after, "Attach a positive Retry-After delta in seconds to an error.")

  @doc "Attach a positive `Retry-After` delta-seconds value to an error."
  @spec put_retry_after(t(), integer()) :: t()
  def put_retry_after(%__MODULE__{} = error, seconds) when is_integer(seconds) do
    %{error | retry_after: max(seconds, 1)}
  end

  api(:types, "Return the list of known problem type atoms.")

  @spec types :: [problem_type()]
  def types, do: Map.keys(@problem_types)
end
