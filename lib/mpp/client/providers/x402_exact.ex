defmodule MPP.Client.Providers.X402Exact do
  @moduledoc """
  Client provider for x402 v2 exact EVM EIP-3009 payments.

  Signs synthetic `PAYMENT-REQUIRED` challenges via `MPP.X402.Exact` (Task 40
  `sign_transfer/2` + x402 nonce rules). Native Payment-auth EVM challenges are
  refused through `supports_challenge?/2`.
  """

  use MPP.Client.PaymentProvider

  alias MPP.Challenge
  alias MPP.Client.PaymentProvider
  alias MPP.Credential
  alias MPP.X402
  alias MPP.X402.Exact

  @doc "Return true for EVM charge offers; `supports_challenge?/2` further restricts to x402."
  @impl PaymentProvider
  @spec supports?(String.t(), String.t(), map()) :: boolean()
  def supports?(method, intent, _config) do
    method == X402.payment_method() and intent == X402.exact_intent()
  end

  @doc "The method and intent pairs this provider pays."
  @impl PaymentProvider
  @spec supported_kinds() :: [{String.t(), String.t()}]
  def supported_kinds, do: [{X402.payment_method(), X402.exact_intent()}]

  @doc "Return true only for synthetic x402 exact challenges this config can sign."
  @impl PaymentProvider
  @spec supports_challenge?(Challenge.t(), map()) :: boolean()
  def supports_challenge?(%Challenge{} = challenge, config) when is_map(config) do
    Exact.can_handle?(challenge, config)
  end

  @doc "Says why this config cannot sign a challenge, or nil when it can."
  @impl PaymentProvider
  @spec rejection_reason(Challenge.t(), map()) :: String.t() | nil
  def rejection_reason(%Challenge{} = challenge, config) when is_map(config) do
    if !supports_challenge?(challenge, config) do
      # `sign/2` starts with the check that just failed, so nothing is signed.
      {:error, reason} = Exact.sign(challenge, config)
      describe(reason, challenge, config)
    end
  end

  defp describe(:not_x402_challenge, challenge, _config),
    do: "#{challenge.method}.#{challenge.intent} is not an x402 exact offer"

  defp describe(:network_not_allowed, challenge, config),
    do: "network #{offered(challenge, "network")} is not one of the client's networks: #{list(config[:networks])}"

  defp describe(:currency_not_allowed, challenge, config) do
    allowed = list(config[:currencies] || config[:assets])
    "currency #{offered(challenge, "asset")} is not one of the client's currencies: #{allowed}"
  end

  defp describe(:amount_exceeds_max, challenge, config) do
    "amount #{offered(challenge, "amount")} exceeds the client's max atomic amount #{config.max_atomic_amount}"
  end

  defp describe(reason, _challenge, _config), do: "the x402 offer cannot be signed: #{reason}"

  defp offered(challenge, field) do
    {:ok, request} = X402.exact_request(challenge)
    request[field]
  end

  defp list(allowed), do: inspect(allowed, charlists: :as_lists)

  @doc "Sign an x402 exact PAYMENT-SIGNATURE payload."
  @impl PaymentProvider
  @spec pay(Challenge.t(), map()) :: {:ok, Credential.t()} | {:error, term()}
  def pay(%Challenge{legacy_unicode_escape: true}, _config), do: {:error, :legacy_unicode_escape}

  def pay(%Challenge{} = challenge, config) when is_map(config) do
    with {:ok, payload} <- Exact.sign(challenge, config) do
      {:ok, %Credential{challenge: challenge, payload: payload, source: nil}}
    end
  end
end
