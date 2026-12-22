defmodule MPP.Telemetry do
  @moduledoc """
  Server-side payment observability via standard `:telemetry` events.

  Mirrors the reference SDK payment-event-hooks surface
  (`challenge.created`, `payment.failed`, `payment.success`) as Elixir
  telemetry events at challenge, verification, and receipt boundaries.

  Payloads are safe to log — no raw credentials or payment proof appear in
  metadata; only challenge IDs, method/intent names, charge amounts, the
  claimed payer source, high-level error outcomes, and filtered receipt fields.

  ## Events

    * `[:mpp, :challenge]` — challenge issued (402 response / retry)
    * `[:mpp, :verify, :start]` — credential verification began
    * `[:mpp, :verify, :ok]` — verification succeeded
    * `[:mpp, :verify, :fail]` — verification failed
    * `[:mpp, :receipt]` — payment accepted (see below)

  Measurements on `[:mpp, :verify, :ok]` and `[:mpp, :verify, :fail]` include
  `:duration` (native monotonic time from start to outcome).

  ## Receipt event

  `[:mpp, :receipt]` fires once per accepted payment. On `MPP.Plug`, `MPP.Mcp`,
  `MPP.Transports.JsonRpc` and `MPP.Transports.WebSocket` that is after
  verification **and** the single-use replay claim: a verified credential that
  loses the claim, or whose dedup store fails, emits `[:mpp, :verify, :ok]` but
  no receipt event. A direct `MPP.Verifier.verify/2` call has no replay claim
  and emits the event on successful verification. Returning the stored receipt
  of an already accepted Tempo payment (`[:mpp, :verify, :ok]` with
  `recovered: true`) does not emit it again.

  Metadata keys:

    * `:challenge_id`, `:realm`, `:method`, `:intent`, `:amount`, `:currency` —
      the paid challenge
    * `:payer_source` — the credential's claimed `source`, when present; it is
      not a verified payer
    * `:receipt_method`, `:receipt_reference` — receipt method and reference
    * `:external_id`, `:subscription_id`, `:funding_currency` — the receipt
      fields of the same name, when they are non-empty strings
    * `:extensions` — the receipt's method-specific fields with their string
      wire keys, when any remain after filtering. Only string, number and
      boolean values are kept; nested values are dropped, as are keys containing
      `proof`, `signature`, `payload`, `secret`, `token`, `credential` or
      `authorization` in any case. Session receipts carry `"action"`,
      `"acceptedCumulative"`, `"spent"`, `"units"` and, when known, `"txHash"`
  """

  alias MPP.Challenge
  alias MPP.Credential
  alias MPP.Errors
  alias MPP.Intents.Charge
  alias MPP.Receipt

  @sensitive_key_parts ~w(proof signature payload secret token credential authorization)

  @type monotonic_time :: integer()
  @type metadata :: map()

  @doc false
  @spec event_names() :: [[atom()]]
  def event_names do
    [
      [:mpp, :challenge],
      [:mpp, :verify, :start],
      [:mpp, :verify, :ok],
      [:mpp, :verify, :fail],
      [:mpp, :receipt]
    ]
  end

  @doc false
  @spec challenge(Challenge.t(), MPP.Method.intent() | nil, metadata()) :: :ok
  def challenge(%Challenge{} = challenge, charge \\ nil, extra \\ %{}) do
    :telemetry.execute(
      [:mpp, :challenge],
      %{},
      Map.merge(challenge_metadata(challenge, charge), extra)
    )
  end

  @doc false
  @spec verify_start(Credential.t(), MPP.Method.intent() | nil, metadata()) :: monotonic_time()
  def verify_start(%Credential{} = credential, charge \\ nil, extra \\ %{}) do
    :telemetry.execute(
      [:mpp, :verify, :start],
      %{},
      Map.merge(credential_metadata(credential, charge), extra)
    )

    System.monotonic_time()
  end

  @doc false
  @spec verify_ok(Credential.t(), MPP.Method.intent() | nil, monotonic_time(), metadata()) :: :ok
  def verify_ok(%Credential{} = credential, charge, start_time, extra \\ %{}) do
    duration = System.monotonic_time() - start_time

    :telemetry.execute(
      [:mpp, :verify, :ok],
      %{duration: duration},
      Map.merge(credential_metadata(credential, charge), extra)
    )
  end

  @doc false
  @spec verify_fail(
          Credential.t(),
          MPP.Method.intent() | nil,
          monotonic_time(),
          Errors.t() | atom(),
          metadata()
        ) :: :ok
  def verify_fail(%Credential{} = credential, charge, start_time, error, extra \\ %{}) do
    duration = System.monotonic_time() - start_time

    metadata =
      credential
      |> credential_metadata(charge)
      |> Map.merge(error_metadata(error))
      |> Map.merge(extra)

    :telemetry.execute([:mpp, :verify, :fail], %{duration: duration}, metadata)
  end

  @doc false
  @spec receipt(Credential.t(), Receipt.t(), MPP.Method.intent() | nil, metadata()) :: :ok
  def receipt(%Credential{} = credential, %Receipt{} = receipt, charge \\ nil, extra \\ %{}) do
    metadata =
      credential
      |> credential_metadata(charge)
      |> Map.merge(%{
        receipt_method: receipt.method,
        receipt_reference: receipt.reference
      })
      |> maybe_put_string(:external_id, receipt.external_id)
      |> maybe_put_string(:subscription_id, receipt.subscription_id)
      |> maybe_put_string(:funding_currency, receipt.funding_currency)
      |> maybe_put_extensions(receipt.extensions)
      |> Map.merge(extra)

    :telemetry.execute([:mpp, :receipt], %{}, metadata)
  end

  @doc false
  @spec charge_from_challenge(Challenge.t()) :: Charge.t() | nil
  def charge_from_challenge(%Challenge{request: request}) when is_binary(request) do
    with {:ok, json} <- Base.url_decode64(request, padding: false),
         {:ok, map} <- Jason.decode(json),
         {:ok, charge} <- Charge.from_request(map) do
      charge
    else
      _ -> nil
    end
  end

  defp challenge_metadata(%Challenge{} = challenge, %{amount: amount, currency: currency}) do
    %{
      challenge_id: challenge.id,
      realm: challenge.realm,
      method: challenge.method,
      intent: challenge.intent,
      amount: amount,
      currency: currency
    }
  end

  defp challenge_metadata(%Challenge{} = challenge, nil) do
    case charge_from_challenge(challenge) do
      %Charge{} = charge ->
        challenge_metadata(challenge, charge)

      nil ->
        %{
          challenge_id: challenge.id,
          realm: challenge.realm,
          method: challenge.method,
          intent: challenge.intent
        }
    end
  end

  defp credential_metadata(%Credential{} = credential, charge) do
    credential.challenge
    |> challenge_metadata(charge)
    |> maybe_put(:payer_source, credential.source)
  end

  defp error_metadata(%Errors{type: type, status: status}) do
    %{error_type: type, error_status: status}
  end

  defp error_metadata(reason) when is_atom(reason) do
    %{error_reason: reason}
  end

  # A method can copy untrusted payload values into its receipt, so only plain
  # strings and flat scalars reach the event.
  defp maybe_put_string(map, key, value) when is_binary(value) and value != "", do: Map.put(map, key, value)
  defp maybe_put_string(map, _key, _value), do: map

  defp maybe_put_extensions(map, extensions) do
    safe = Map.filter(extensions, fn {key, value} -> safe_extension_key?(key) and scalar?(value) end)
    if safe == %{}, do: map, else: Map.put(map, :extensions, safe)
  end

  defp safe_extension_key?(key) when is_binary(key) do
    not String.contains?(String.downcase(key), @sensitive_key_parts)
  end

  defp safe_extension_key?(_key), do: false

  defp scalar?(value), do: is_binary(value) or is_number(value) or is_boolean(value)

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)
end
