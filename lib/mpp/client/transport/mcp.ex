defmodule MPP.Client.Transport.MCP do
  @moduledoc """
  JSON-RPC implementation of `MPP.Client.Transport` for MCP.

  Operates on JSON-RPC request/response maps. Automatic pay-and-retry lives in
  `MPP.Client.MCP`; this transport only detects, parses, and attaches.

  ## Wire format

    * Payment-required response: JSON-RPC error code `-32042`
      (`MPP.Mcp.payment_required_code/0`), or `result._meta` carrying
      `org.paymentauth/payment-required`
    * Re-challenge: JSON-RPC error code `-32043` with a non-empty
      `error.data.challenges` list (`MPP.Mcp.rechallenge?/1`)
    * Challenges: `error.data.challenges` (or the payment-required result
      metadata equivalent), parsed by `MPP.Mcp.extract_challenges/1`
    * Credential attachment: `params._meta["org.paymentauth/credential"]`
      via `MPP.Mcp.attach_credential/2`

  Detection and parsing accept a full JSON-RPC envelope, a bare error object,
  or a result/`_meta` fragment — the same shapes `MPP.Mcp` client helpers
  already unwrap.
  """

  use MPP.Client.Transport
  use Descripex, namespace: "/client"

  alias MPP.Challenge
  alias MPP.Client.Transport
  alias MPP.Credential
  alias MPP.Mcp

  api(:payment_required?, "Return true if the JSON-RPC message signals payment required.",
    params: [
      response: [kind: :value, description: "JSON-RPC response envelope, error object, or result fragment"]
    ],
    returns: %{type: :boolean, description: "true when the error code is -32042 or payment-required metadata is present"}
  )

  @impl Transport
  @spec payment_required?(term()) :: boolean()
  def payment_required?(response) when is_map(response), do: Mcp.payment_required?(response)

  @spec payment_required?(term()) :: false
  def payment_required?(_response), do: false

  api(:rechallenge?, "Return true if the JSON-RPC message is `-32043` with a non-empty challenge list.",
    params: [
      response: [kind: :value, description: "JSON-RPC response envelope or error object"]
    ],
    returns: %{
      type: :boolean,
      description: "true when the error code is -32043 and challenges parse to a non-empty list"
    }
  )

  @spec rechallenge?(term()) :: boolean()
  def rechallenge?(response) when is_map(response), do: Mcp.rechallenge?(response)

  @spec rechallenge?(term()) :: false
  def rechallenge?(_response), do: false

  api(:invalid_challenge?, "Return true if the JSON-RPC message carries an `invalid-challenge` problem.",
    params: [
      response: [kind: :value, description: "JSON-RPC response envelope or error object"]
    ],
    returns: %{type: :boolean, description: "true when `error.data.problem.type` is the invalid-challenge problem type"}
  )

  @spec invalid_challenge?(term()) :: boolean()
  def invalid_challenge?(response) when is_map(response), do: Mcp.invalid_challenge?(response)
  def invalid_challenge?(_response), do: false

  api(:payment_expired?, "Return true if the JSON-RPC message carries a payment-expired problem.",
    params: [response: [kind: :value, description: "JSON-RPC response, error object, or tool result"]],
    returns: %{type: :boolean, description: "Whether the payment problem is payment-expired"}
  )

  @spec payment_expired?(term()) :: boolean()
  def payment_expired?(response) when is_map(response), do: Mcp.payment_expired?(response)
  def payment_expired?(_response), do: false

  api(:get_challenges, "Parse Payment challenges from a JSON-RPC payment-required message.",
    params: [
      response: [kind: :value, description: "JSON-RPC response envelope, error object, or result fragment"]
    ],
    returns: %{
      type: :tagged_tuple,
      description: "`{:ok, [challenge]}` on success, `{:error, reason}` otherwise"
    },
    errors: [:malformed_envelope, :no_challenges, :invalid_challenge]
  )

  @impl Transport
  @spec get_challenges(term()) :: {:ok, [Challenge.t()]} | {:error, term()}
  def get_challenges(response) when is_map(response), do: Mcp.extract_challenges(response)

  @spec get_challenges(term()) :: {:error, :malformed_envelope}
  def get_challenges(_response), do: {:error, :malformed_envelope}

  api(:set_credential, "Attach a credential at `params._meta[\"org.paymentauth/credential\"]`.",
    params: [
      request: [kind: :value, description: "JSON-RPC request envelope or MCP tool-params map"],
      credential: [kind: :value, description: "MPP.Credential struct"]
    ],
    returns: %{type: :map, description: "Request with the credential in `_meta`"}
  )

  @impl Transport
  @spec set_credential(map(), Credential.t()) :: map()
  def set_credential(%{} = request, %Credential{} = credential) do
    if json_rpc_request?(request) do
      params =
        case Map.get(request, "params") do
          %{} = map -> map
          _other -> %{}
        end

      Map.put(request, "params", Mcp.attach_credential(params, credential))
    else
      Mcp.attach_credential(request, credential)
    end
  end

  # JSON-RPC envelopes carry `jsonrpc` / `params` / `method`. MCP tool-call
  # params use `name` for the tool and never look like an envelope.
  api(:credential?, "Return true if the request already carries a credential in `_meta`.",
    params: [
      request: [kind: :value, description: "JSON-RPC request envelope or MCP tool-params map"]
    ],
    returns: %{type: :boolean, description: "true when `_meta[\"org.paymentauth/credential\"]` is set and not null"}
  )

  @spec credential?(term()) :: boolean()
  def credential?(%{} = request), do: not is_nil(attached_credential(request))
  def credential?(_request), do: false

  @doc false
  @spec get_credential(map()) :: {:ok, Credential.t()} | {:error, atom()}
  def get_credential(%{} = request) do
    request |> attached_credential() |> Mcp.decode_attached_credential()
  end

  defp attached_credential(request) do
    params = if json_rpc_request?(request), do: Map.get(request, "params"), else: request

    case params do
      %{"_meta" => %{} = meta} -> Map.get(meta, Mcp.credential_meta_key())
      _other -> nil
    end
  end

  defp json_rpc_request?(request) do
    Map.has_key?(request, "jsonrpc") or Map.has_key?(request, "params") or
      (is_binary(Map.get(request, "method")) and not Map.has_key?(request, "name"))
  end
end
