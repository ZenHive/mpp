defmodule MPP.PaymentSuccessContext do
  @moduledoc """
  Server-side payment accepted for a protected handler.

  Every payment has a `receipt` and a `transport`. For native payments,
  `intent` is the matched route's public charge, session or subscription,
  including public method details. Use it for pricing. The parsed
  `credential` includes the client's echoed challenge and potentially
  sensitive payload. Do not log or return it. `method` is the verifying
  module and `realm` is the configured server realm.

  `payer` is the identity attested by the verifier, or `nil`. Never use
  `credential.source` as proof of identity.

  For `:x402`, `requirements` holds the matched server requirements with
  string keys and `settlement` holds the facilitator response. The receipt
  references the settlement transaction. Native fields and payer are nil.
  """

  alias MPP.Intents.Charge
  alias MPP.Intents.Session
  alias MPP.Intents.Subscription

  @type t :: %__MODULE__{
          receipt: MPP.Receipt.t(),
          transport: :http | :mcp | :json_rpc | :websocket | :x402,
          credential: MPP.Credential.t() | nil,
          intent: Charge.t() | Session.t() | Subscription.t() | nil,
          method: module() | nil,
          realm: String.t() | nil,
          payer: String.t() | nil,
          requirements: map() | nil,
          settlement: map() | nil
        }

  @enforce_keys [:receipt, :transport]
  defstruct @enforce_keys ++ [:credential, :intent, :method, :realm, :payer, :requirements, :settlement]

  @doc false
  @spec native(atom(), String.t(), MPP.Plug.MethodEntry.t(), MPP.Credential.t(), MPP.Receipt.t(), String.t() | nil) :: t()
  def native(transport, realm, entry, credential, receipt, payer) do
    %__MODULE__{
      receipt: receipt,
      transport: transport,
      credential: credential,
      intent: entry.charge,
      method: entry.method,
      realm: realm,
      payer: payer
    }
  end
end
