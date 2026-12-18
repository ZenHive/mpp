defmodule MPP.Receipt do
  @moduledoc """
  Payment receipt — proof-of-payment returned in the `Payment-Receipt` header.

  A receipt confirms that payment was verified successfully. It is serialized
  as base64url-encoded JSON (no padding) for transport in HTTP headers.

  Receipts only represent success. Payment failures are communicated via
  HTTP 402 responses with RFC 9457 Problem Details (see `MPP.Errors`).

  ## Fields

    * `status` — always `"success"`
    * `method` — payment method name (e.g., `"stripe"`, `"tempo"`)
    * `timestamp` — RFC 3339 datetime string
    * `reference` — method-specific payment reference (PaymentIntent ID, tx hash, etc.)
    * `external_id` — optional, echoed from the credential payload
    * `funding_currency` — optional token used to fund the payment (wire `fundingCurrency`)
    * `subscription_id` — optional server-issued subscription identifier (wire `subscriptionId`)
    * `extensions` — method-specific top-level fields not in the core set (e.g. `originTxHash`)

  Unknown top-level keys are preserved through decode → encode (mpp-rs #383
  serde-flattened `extensions`, `refs/mpp-rs/src/protocol/core/challenge.rs:818-820`;
  mppx `z.looseObject`, `refs/mppx/src/Receipt.ts:38`). Core fields keep
  precedence: extensions can never shadow them.
  """

  use Descripex, namespace: "/protocol"

  alias MPP.Challenge
  alias MPP.Codec

  @core_wire_keys ~w(status method timestamp reference externalId subscriptionId fundingCurrency)

  @type t :: %__MODULE__{
          status: String.t(),
          method: String.t(),
          timestamp: String.t(),
          reference: String.t(),
          external_id: String.t() | nil,
          subscription_id: String.t() | nil,
          funding_currency: String.t() | nil,
          extensions: %{optional(String.t()) => term()}
        }

  @enforce_keys [:method, :reference]
  defstruct status: "success",
            method: nil,
            timestamp: nil,
            reference: nil,
            external_id: nil,
            subscription_id: nil,
            funding_currency: nil,
            extensions: %{}

  api(:new, "Create a new receipt with defaults for `status` and `timestamp`.",
    params: [
      opts: [
        kind: :value,
        description:
          "Keyword list with `:method` (required), `:reference` (required), `:external_id`, `:subscription_id`, `:funding_currency`, `:extensions` (optional), `:timestamp` (optional, defaults to now)"
      ]
    ],
    returns: %{type: :struct, description: "Receipt struct with status `\"success\"` and RFC 3339 timestamp"}
  )

  @spec new(keyword()) :: t()
  def new(opts) when is_list(opts) do
    timestamp = Keyword.get(opts, :timestamp) || DateTime.to_iso8601(DateTime.utc_now())

    struct!(__MODULE__, Keyword.put(opts, :timestamp, timestamp))
  end

  api(:encode, "Encode a receipt to a base64url JSON string (no padding) for the `Payment-Receipt` header.",
    params: [
      receipt: [kind: :value, description: "Receipt struct to encode"]
    ],
    returns: %{type: :string, description: "Base64url-encoded JSON string"},
    composes_with: [:decode]
  )

  @spec encode(t()) :: String.t()
  def encode(%__MODULE__{} = receipt) do
    receipt
    |> to_map()
    |> Jason.encode!()
    |> Base.url_encode64(padding: false)
  end

  api(:decode, "Decode a base64url JSON string into a receipt.",
    params: [
      encoded: [kind: :value, description: "Base64url-encoded JSON receipt string"]
    ],
    returns: %{type: :tagged_tuple, description: "`{:ok, receipt}` on success, `{:error, reason}` on failure"},
    errors: [:invalid_base64, :invalid_json, :missing_required_fields, :invalid_field_type, :invalid_method],
    composes_with: [:encode]
  )

  @spec decode(String.t()) :: {:ok, t()} | {:error, atom()}
  def decode(encoded) when is_binary(encoded) do
    with {:ok, map} <- Codec.decode_base64_json(encoded) do
      from_map(map)
    end
  end

  # Serializes receipt struct to a map with string keys matching the spec.
  # Extensions are merged first so core keys always win (mpp-rs flatten + named
  # fields; a stuffed `extensions["status"]` cannot override `status`).
  defp to_map(%__MODULE__{} = receipt) do
    core = %{
      "status" => receipt.status,
      "method" => receipt.method,
      "timestamp" => receipt.timestamp,
      "reference" => receipt.reference
    }

    receipt.extensions
    |> Map.drop(@core_wire_keys)
    |> Map.merge(core)
    |> maybe_put("externalId", receipt.external_id)
    |> maybe_put("subscriptionId", receipt.subscription_id)
    |> maybe_put("fundingCurrency", receipt.funding_currency)
  end

  # Deserializes a string-keyed map into a receipt struct.
  defp from_map(%{"method" => method, "reference" => reference, "timestamp" => timestamp} = map)
       when is_binary(timestamp) and is_binary(method) and is_binary(reference) do
    with true <- Challenge.valid_method_name?(method) || {:error, :invalid_method},
         {:ok, external_id} <- optional_string(map, "externalId"),
         {:ok, subscription_id} <- optional_string(map, "subscriptionId"),
         {:ok, funding_currency} <- optional_string(map, "fundingCurrency") do
      {:ok,
       %__MODULE__{
         status: Map.get(map, "status", "success"),
         method: method,
         timestamp: timestamp,
         reference: reference,
         external_id: external_id,
         subscription_id: subscription_id,
         funding_currency: funding_currency,
         extensions: Map.drop(map, @core_wire_keys)
       }}
    end
  end

  # `method` and `reference` are strings (mppx `z.string()`,
  # refs/mppx/src/Receipt.ts; mpp-rs `Receipt`, refs/mpp-rs/src/protocol/core/receipt.rs).
  defp from_map(%{"method" => _, "reference" => _, "timestamp" => timestamp}) when is_binary(timestamp),
    do: {:error, :invalid_field_type}

  defp from_map(_), do: {:error, :missing_required_fields}

  # An optional member is absent or a string. An explicit `null` is rejected,
  # as mppx's `z.optional(z.string())` (refs/mppx/src/Receipt.ts) and mpp-rs
  # `deserialize_present_string` (refs/mpp-rs/src/protocol/core/receipt.rs) do.
  defp optional_string(map, key) do
    case Map.fetch(map, key) do
      :error -> {:ok, nil}
      {:ok, value} when is_binary(value) -> {:ok, value}
      {:ok, _value} -> {:error, :invalid_field_type}
    end
  end

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)
end
