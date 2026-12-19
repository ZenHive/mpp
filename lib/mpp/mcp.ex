defmodule MPP.Mcp do
  @moduledoc """
  MCP (Model Context Protocol) payment transport helpers.

  Provides constants and helper functions for embedding MPP payment flows
  in JSON-RPC messages. Where `MPP.Plug` handles HTTP 402 challenges via
  headers, this module handles the equivalent over MCP's `_meta` convention.

  ## Constants

  Constants defined by the MPP transport spec for MCP
  (`draft-payment-transport-mcp-00` § Error Code Mapping):

    * `payment_required_code/0` — JSON-RPC error code `-32042`
    * `verification_failed_code/0` — JSON-RPC error code `-32043`
    * `invalid_params_code/0` — JSON-RPC error code `-32602`
    * `internal_error_code/0` — JSON-RPC error code `-32603`
    * `error_code/1` — map an `MPP.Errors` problem to the spec JSON-RPC code
    * `credential_meta_key/0` — `"org.paymentauth/credential"`
    * `payment_required_meta_key/0` — `"org.paymentauth/payment-required"`
    * `receipt_meta_key/0` — `"org.paymentauth/receipt"`

  ## Server Transport Adapter

  A full server-side transport: run JSON-RPC requests through payment
  verification (including the default credential replay dedup shared with
  `MPP.Plug`) before invoking your handler:

    * `init/1` — build transport config from the same options as `MPP.Plug`
    * `call/3` — verify the request's credential, invoke the handler, attach
      the receipt on `result._meta` (or envelope `_meta` when the result is not
      an object), or return a `-32042`/`-32602`/`-32603`/`-32043` error with challenges

  A two-argument handler receives the original request and a server-side
  context. `context.payer` is the payer verified by the payment method.
  The key is absent when the method cannot attest a payer. Credential
  `source` is a client claim and is never copied into this context.
  One-argument handlers still receive only the request.

  With `digest: true`, MCP challenges omit the digest because the decoded
  message has no separate request body.

  ## Server Helpers

  Build JSON-RPC error responses and extract/attach payment data:

    * `capabilities/1` — advertise configured payment methods and intents
    * `extract_credential/1` — pull credential from `params._meta`
    * `payment_required_error/1` — build `-32042` error with challenges
    * `verification_failed_error/2` — use when you have an `MPP.Errors` problem;
      the code comes from `error_code/1` and the message from the problem title
    * `attach_receipt/3` — add receipt + challengeId to `result._meta`

  Problem codes: `payment_required` and `sponsor_capacity_exhausted` → `-32042`;
  `malformed_credential` and `invalid_payload` → `-32602`;
  `internal_payment_error` → `-32603`; all other problems → `-32043`.

  ## Client Helpers

  Detect payment-required errors and manage credentials:

    * `payment_required?/1` — check if error is `-32042`
    * `rechallenge?/1` — check if error is `-32043` with a non-empty challenge list
    * `extract_challenges/1` — parse challenges from error data
    * `attach_credential/2` — insert credential into `params._meta`
  """

  use Descripex, namespace: "/mcp"

  alias MPP.Challenge
  alias MPP.Credential
  alias MPP.Errors
  alias MPP.JCS
  alias MPP.Plug.Config
  alias MPP.Receipt
  alias MPP.Transports.JsonRpc
  alias MPP.Transports.JsonRpc.Adapter

  # JSON-RPC error code: payment required (no credential provided)
  @payment_required_code -32_042

  # JSON-RPC error code: credential verification failed
  @verification_failed_code -32_043

  # JSON-RPC error code: malformed credential / invalid payload (JSON-RPC Invalid Params)
  @invalid_params_code -32_602

  # JSON-RPC error code: internal payment processor failure (JSON-RPC Internal Error)
  @internal_error_code -32_603

  @payment_required_types Enum.map([:payment_required, :sponsor_capacity_exhausted], &Errors.new(&1, "").type)
  @invalid_params_types Enum.map([:malformed_credential, :invalid_payload], &Errors.new(&1, "").type)
  @internal_error_type Errors.new(:internal_payment_error, "").type
  @invalid_challenge_type Errors.new(:invalid_challenge, "").type
  @payment_expired_type Errors.new(:payment_expired, "").type

  # Metadata key for credentials in params._meta
  @credential_meta_key "org.paymentauth/credential"

  # Metadata key for payment-required data in result._meta
  @payment_required_meta_key "org.paymentauth/payment-required"

  # Metadata key for receipts in result._meta
  @receipt_meta_key "org.paymentauth/receipt"

  # -------------------------------------------------------------------
  # Constants
  # -------------------------------------------------------------------

  api(:payment_required_code, "JSON-RPC error code for payment required (`-32042`).",
    returns: %{type: :integer, description: "Error code `-32042`"}
  )

  @spec payment_required_code :: integer()
  def payment_required_code, do: @payment_required_code

  api(:verification_failed_code, "JSON-RPC error code for verification failed (`-32043`).",
    returns: %{type: :integer, description: "Error code `-32043`"}
  )

  @spec verification_failed_code :: integer()
  def verification_failed_code, do: @verification_failed_code

  api(:invalid_params_code, "JSON-RPC error code for malformed credentials (`-32602`).",
    returns: %{type: :integer, description: "Error code `-32602`"}
  )

  @spec invalid_params_code :: integer()
  def invalid_params_code, do: @invalid_params_code

  api(:internal_error_code, "JSON-RPC error code for internal payment errors (`-32603`).",
    returns: %{type: :integer, description: "Error code `-32603`"}
  )

  @spec internal_error_code :: integer()
  def internal_error_code, do: @internal_error_code

  api(
    :error_code,
    "Map an MPP problem to the MCP JSON-RPC error code (draft-payment-transport-mcp-00 § 10.1).",
    params: [
      error: [
        kind: :value,
        description: "`MPP.Errors.t()` or `nil` (`nil` maps to `-32042`, matching mppx `errorCode`)"
      ]
    ],
    returns: %{
      type: :integer,
      description: "`-32042`, `-32602`, `-32603`, or `-32043`"
    },
    composes_with: [:payment_required_code, :invalid_params_code, :internal_error_code, :verification_failed_code]
  )

  @doc """
  Map an MPP problem to the JSON-RPC code in draft-payment-transport-mcp-00 § 10.1.

  Matches mppx `Mcp.errorCode` (`refs/mppx/src/Mcp.ts`): `payment-required` →
  `-32042`, `malformed-credential` / `invalid-payload` → `-32602`,
  `internal-payment-error` → `-32603`, everything else → `-32043`. `nil` is
  `-32042`. `sponsor-capacity-exhausted` is an MPP-only problem and stays on
  `-32042` so clients retry rather than treating sponsor exhaustion as a
  verification failure.
  """
  @spec error_code(Errors.t() | nil) :: integer()
  def error_code(nil), do: @payment_required_code

  def error_code(%Errors{type: type}) do
    cond do
      type in @payment_required_types -> @payment_required_code
      type in @invalid_params_types -> @invalid_params_code
      type == @internal_error_type -> @internal_error_code
      true -> @verification_failed_code
    end
  end

  api(:credential_meta_key, "Metadata key for credentials in `params._meta`.",
    returns: %{type: :string, description: ~s(Key `"org.paymentauth/credential"`)}
  )

  @spec credential_meta_key :: String.t()
  def credential_meta_key, do: @credential_meta_key

  api(:payment_required_meta_key, "Metadata key for payment-required results in `result._meta`.",
    returns: %{type: :string, description: ~s(Key `"org.paymentauth/payment-required"`)}
  )

  @spec payment_required_meta_key :: String.t()
  def payment_required_meta_key, do: @payment_required_meta_key

  api(:receipt_meta_key, "Metadata key for receipts in `result._meta`.",
    returns: %{type: :string, description: ~s(Key `"org.paymentauth/receipt"`)}
  )

  @spec receipt_meta_key :: String.t()
  def receipt_meta_key, do: @receipt_meta_key

  # -------------------------------------------------------------------
  # Server Helpers
  # -------------------------------------------------------------------

  api(
    :capabilities,
    "Build the payment capability map for an MCP `initialize` response.",
    params: [config: [kind: :value, description: "Validated MCP transport config from init/1"]],
    returns: %{
      type: :map,
      description: "MCP experimental payment capabilities grouped by configured method"
    },
    composes_with: [:init]
  )

  @spec capabilities(Config.t()) :: map()
  def capabilities(%Config{} = config) do
    methods =
      Map.new(config.method_entries, fn entry ->
        method = entry.method

        {method.method_name(),
         %{
           "intents" => [config.intent],
           "credentialTypes" => capability_types(entry)
         }}
      end)

    # MCP InitializeResult.capabilities fragment (draft-payment-transport-mcp-00).
    # mppx's server transport does not yet advertise this; `credentialTypes` is
    # extra vs the spec example; EVM uses its configured challenge types.
    %{"experimental" => %{"payment" => %{"methods" => methods}}}
  end

  defp capability_types(%{method: MPP.Methods.EVM, charge: charge}) do
    Map.get(charge.method_details || %{}, "credentialTypes", ~w(authorization hash))
  end

  defp capability_types(%{method: method}), do: method.credential_types()

  api(
    :init,
    "Build server-side MCP transport configuration from the same endpoint options accepted by `MPP.Plug`.",
    params: [
      opts: [
        kind: :value,
        description: "Keyword options including :secret_key, :realm, and one or more payment methods"
      ]
    ],
    returns: %{type: :struct, description: "`MPP.Plug.Config` reused by the MCP server adapter"},
    composes_with: [:call]
  )

  @spec init(keyword()) :: Config.t()
  def init(opts) when is_list(opts), do: MPP.Plug.init_config(opts)

  api(
    :call,
    "Run a JSON-RPC request through MPP server-side payment verification before invoking a handler.",
    params: [
      request: [
        kind: :value,
        description: "JSON-RPC request map; credential may be on params._meta or root `_meta`"
      ],
      config: [kind: :value, description: "MCP transport config from init/1"],
      handler: [
        kind: :value,
        description:
          "Receives the request and optional context with :payer when attested. Returns a JSON-RPC response or result (object, string, list, number, boolean, or nil)"
      ]
    ],
    returns: %{
      type: :map,
      description:
        "JSON-RPC response with payment-required/verification error, or successful result._meta receipt (envelope `_meta` when the result is not an object)"
    },
    composes_with: [:extract_credential, :payment_required_error, :attach_receipt]
  )

  @spec call(map(), Config.t(), JsonRpc.handler()) :: map()
  def call(%{} = request, %Config{} = config, handler) when is_function(handler, 1) or is_function(handler, 2) do
    Adapter.call(request, config, handler, :nested)
  end

  api(
    :extract_credential,
    "Extract a payment credential from JSON-RPC request params `_meta`.",
    params: [
      params: [
        kind: :value,
        description: "JSON-RPC request params map with optional `_meta` containing a credential"
      ]
    ],
    returns: %{
      type: :tagged_tuple,
      description: "`{:ok, credential}` or `{:error, :no_credential | :invalid_credential | :invalid_challenge}`"
    },
    errors: [:no_credential, :invalid_credential, :invalid_challenge],
    composes_with: [:attach_credential, :attach_receipt]
  )

  @spec extract_credential(map()) ::
          {:ok, Credential.t()} | {:error, :no_credential | :invalid_credential | :invalid_challenge}
  def extract_credential(%{"_meta" => %{@credential_meta_key => cred_map}}) when is_map(cred_map) do
    credential_from_map(cred_map)
  end

  @spec extract_credential(map()) :: {:error, :invalid_credential}
  def extract_credential(%{"_meta" => %{@credential_meta_key => _}}), do: {:error, :invalid_credential}

  @spec extract_credential(map()) :: {:error, :no_credential}
  def extract_credential(%{}), do: {:error, :no_credential}

  api(:decode_attached_credential, "Decode a caller-attached MCP credential map into a credential struct.",
    params: [credential: [kind: :value, description: "Caller-attached credential map from MCP params._meta"]],
    returns: %{type: :tagged_tuple, description: "`{:ok, credential}` on success, `{:error, reason}` on failure"}
  )

  @doc false
  @spec decode_attached_credential(term()) :: {:ok, Credential.t()} | {:error, atom()}
  def decode_attached_credential(%{"challenge" => %{"request" => request} = challenge} = credential) do
    opaque =
      case {challenge["opaque"], challenge["meta"]} do
        {nil, nil} -> nil
        {nil, meta} -> encode_json_parameter(meta)
        {opaque, _meta} -> opaque
      end

    challenge = Map.merge(challenge, %{"request" => encode_request(request), "opaque" => opaque})
    Credential.from_attached_map(%{credential | "challenge" => challenge})
  end

  def decode_attached_credential(_credential), do: {:error, :invalid_credential}

  api(
    :payment_required_error,
    "Build a JSON-RPC error map for payment required (`-32042`) with one or more challenges.",
    params: [
      challenges: [
        kind: :value,
        description: "A single `MPP.Challenge` struct or a list of challenges"
      ]
    ],
    returns: %{
      type: :map,
      description:
        "JSON-RPC error map with `code`, `message`, and `data` containing `httpStatus`, `challenges`, and `problem`"
    },
    composes_with: [:extract_challenges, :verification_failed_error]
  )

  @spec payment_required_error(Challenge.t() | [Challenge.t()]) :: map()
  def payment_required_error(%Challenge{} = challenge) do
    payment_required_error([challenge])
  end

  @spec payment_required_error([Challenge.t()]) :: map()
  def payment_required_error(challenges) when is_list(challenges) do
    %{
      "code" => error_code(nil),
      "message" => "Payment Required",
      "data" => %{
        "httpStatus" => 402,
        "challenges" => Enum.map(challenges, &challenge_to_map/1),
        "problem" => nil
      }
    }
  end

  api(
    :verification_failed_error,
    "Build a JSON-RPC error map with problem details, using `error_code/1` and the problem title.",
    params: [
      challenges: [
        kind: :value,
        description: "A single `MPP.Challenge` struct or a list of challenges"
      ],
      problem: [
        kind: :value,
        description: "An `MPP.Errors.t()` struct with RFC 9457 problem details"
      ]
    ],
    returns: %{
      type: :map,
      description: "JSON-RPC error map with `code`, `message`, and `data` including problem details"
    },
    composes_with: [:payment_required_error, :extract_challenges]
  )

  @spec verification_failed_error(Challenge.t() | [Challenge.t()], Errors.t()) :: map()
  def verification_failed_error(%Challenge{} = challenge, %Errors{} = problem) do
    verification_failed_error([challenge], problem)
  end

  @spec verification_failed_error([Challenge.t()], Errors.t()) :: map()
  def verification_failed_error(challenges, %Errors{} = problem) when is_list(challenges) do
    %{
      "code" => error_code(problem),
      "message" => problem.title,
      "data" => %{
        "httpStatus" => problem.status,
        "challenges" => Enum.map(challenges, &challenge_to_map/1),
        "problem" => Errors.to_map(problem)
      }
    }
  end

  api(
    :attach_receipt,
    "Attach a payment receipt to a JSON-RPC result map via `_meta`.",
    params: [
      result: [kind: :value, description: "JSON-RPC result map"],
      receipt: [kind: :value, description: "An `MPP.Receipt.t()` struct"],
      challenge_id: [kind: :value, description: "The challenge ID this receipt fulfills"]
    ],
    returns: %{
      type: :map,
      description: "Result map with `_meta` containing the receipt and `challengeId`"
    },
    composes_with: [:extract_credential, :payment_required_error]
  )

  @spec attach_receipt(map(), Receipt.t(), String.t()) :: map()
  def attach_receipt(result, %Receipt{} = receipt, challenge_id) when is_map(result) and is_binary(challenge_id) do
    mcp_receipt = receipt_to_mcp_map(receipt, challenge_id)
    existing_meta = Map.get(result, "_meta", %{})
    Map.put(result, "_meta", Map.put(existing_meta, @receipt_meta_key, mcp_receipt))
  end

  # -------------------------------------------------------------------
  # Client Helpers
  # -------------------------------------------------------------------

  api(
    :payment_required?,
    "Check whether a JSON-RPC error map (or full JSON-RPC response) indicates payment is required.",
    params: [
      error: [kind: :value, description: "JSON-RPC error map with `code` field, or a full response envelope"]
    ],
    returns: %{type: :boolean, description: "`true` if error code is `-32042`"}
  )

  @spec payment_required?(map()) :: boolean()
  def payment_required?(%{"code" => @payment_required_code}), do: true

  # Full JSON-RPC envelopes unwrap to their error/result member, so a response
  # from `call/3` can be fed back in directly (mppx's `paymentRequiredData`
  # accepts the full message the same way).
  @spec payment_required?(map()) :: boolean()
  def payment_required?(%{"error" => error}) when is_map(error), do: payment_required?(error)

  @spec payment_required?(map()) :: boolean()
  def payment_required?(%{"result" => result}) when is_map(result), do: payment_required?(result)

  @spec payment_required?(map()) :: boolean()
  def payment_required?(%{"_meta" => %{@payment_required_meta_key => data}}) when is_map(data) do
    match?({:ok, [_ | _]}, extract_challenges_from_data(data))
  end

  @spec payment_required?(map()) :: false
  def payment_required?(%{}), do: false

  api(
    :rechallenge?,
    "Check whether a JSON-RPC error is `-32043` and carries a non-empty challenge list.",
    params: [
      error: [kind: :value, description: "JSON-RPC error map with `code` field, or a full response envelope"]
    ],
    returns: %{
      type: :boolean,
      description: "`true` if the error code is `-32043` and `data.challenges` parses to at least one challenge"
    },
    composes_with: [:payment_required?, :extract_challenges, :verification_failed_code]
  )

  @spec rechallenge?(map()) :: boolean()
  def rechallenge?(%{"code" => @verification_failed_code} = error) do
    match?({:ok, [_ | _]}, extract_challenges(error))
  end

  @spec rechallenge?(map()) :: boolean()
  def rechallenge?(%{"error" => error}) when is_map(error), do: rechallenge?(error)

  @spec rechallenge?(map()) :: false
  def rechallenge?(%{}), do: false

  api(
    :invalid_challenge?,
    "Check whether a JSON-RPC error carries an `invalid-challenge` problem, the answer to a replayed credential.",
    params: [
      error: [
        kind: :value,
        description: "JSON-RPC error map with `data.problem`, a tool result, or a full response envelope"
      ]
    ],
    returns: %{
      type: :boolean,
      description:
        "`true` if the problem in `data.problem`, or in a result's payment-required metadata, is `invalid-challenge`"
    },
    composes_with: [:rechallenge?, :verification_failed_error]
  )

  @doc """
  Whether a JSON-RPC error carries an `invalid-challenge` problem.

  A server answers a credential whose payment was already used this way. A
  client that sent a credential treats the answer as final instead of paying
  the challenges it carries (mppx `mcp/client/McpClient.ts` `isInvalidChallenge`).
  """
  @spec invalid_challenge?(map()) :: boolean()
  def invalid_challenge?(%{} = response), do: problem?(response, @invalid_challenge_type)

  api(:payment_expired?, "Check for a payment-expired problem in an MCP error or tool result.",
    params: [response: [kind: :value, description: "JSON-RPC response, error object, or tool result"]],
    returns: %{type: :boolean, description: "Whether the payment problem is payment-expired"}
  )

  @spec payment_expired?(map()) :: boolean()
  def payment_expired?(%{} = response), do: problem?(response, @payment_expired_type)

  defp problem?(%{"data" => %{"problem" => %{"type" => type}}}, type), do: true
  defp problem?(%{"error" => error}, type) when is_map(error), do: problem?(error, type)
  defp problem?(%{"result" => result}, type) when is_map(result), do: problem?(result, type)
  defp problem?(%{"_meta" => %{@payment_required_meta_key => %{"problem" => %{"type" => type}}}}, type), do: true
  defp problem?(%{}, _type), do: false

  api(
    :extract_challenges,
    "Extract and parse payment challenges from a JSON-RPC error map or full JSON-RPC response.",
    params: [
      error: [kind: :value, description: "JSON-RPC error map with `data.challenges`, or a full response envelope"]
    ],
    returns: %{
      type: :tagged_tuple,
      description: "`{:ok, [challenge]}` or `{:error, :no_challenges | :invalid_challenge}`"
    },
    errors: [:no_challenges, :invalid_challenge],
    composes_with: [:payment_required?, :payment_required_error]
  )

  @spec extract_challenges(map()) :: {:ok, [Challenge.t()]} | {:error, :no_challenges | :invalid_challenge}
  def extract_challenges(%{"data" => %{"challenges" => challenges}}) when is_list(challenges) and challenges != [] do
    extract_challenges_from_list(challenges)
  end

  @spec extract_challenges(map()) :: {:error, :no_challenges}
  def extract_challenges(%{"data" => %{"challenges" => []}}), do: {:error, :no_challenges}

  @spec extract_challenges(map()) :: {:error, :invalid_challenge}
  def extract_challenges(%{"data" => %{"challenges" => _}}), do: {:error, :invalid_challenge}

  @spec extract_challenges(map()) :: {:ok, [Challenge.t()]} | {:error, :no_challenges | :invalid_challenge}
  def extract_challenges(%{"error" => error}) when is_map(error), do: extract_challenges(error)

  @spec extract_challenges(map()) :: {:ok, [Challenge.t()]} | {:error, :no_challenges | :invalid_challenge}
  def extract_challenges(%{"result" => result}) when is_map(result), do: extract_challenges(result)

  @spec extract_challenges(map()) :: {:ok, [Challenge.t()]} | {:error, :no_challenges | :invalid_challenge}
  def extract_challenges(%{"_meta" => %{@payment_required_meta_key => data}}) when is_map(data) do
    extract_challenges_from_data(data)
  end

  @spec extract_challenges(map()) :: {:error, :no_challenges}
  def extract_challenges(%{}), do: {:error, :no_challenges}

  api(
    :attach_credential,
    "Attach a payment credential to JSON-RPC request params via `_meta`.",
    params: [
      params: [kind: :value, description: "JSON-RPC request params map"],
      credential: [kind: :value, description: "An `MPP.Credential.t()` struct"]
    ],
    returns: %{
      type: :map,
      description: "Params map with `_meta` containing the credential"
    },
    composes_with: [:extract_credential, :extract_challenges]
  )

  @spec attach_credential(map(), Credential.t()) :: map()
  def attach_credential(params, %Credential{} = credential) when is_map(params) do
    cred_map = credential_to_map(credential)
    existing_meta = Map.get(params, "_meta", %{})
    Map.put(params, "_meta", Map.put(existing_meta, @credential_meta_key, cred_map))
  end

  # -------------------------------------------------------------------
  # Private Helpers
  # -------------------------------------------------------------------

  # Converts a Challenge struct to a string-keyed map for MCP wire format.
  # Decodes `request` from base64url to a native JSON object per the MCP transport spec:
  # "Servers MUST NOT base64url-encode the request when using JSON-RPC transport."
  defp challenge_to_map(%Challenge{} = challenge) do
    Challenge.refuse_legacy!(challenge)

    %{
      "id" => challenge.id,
      "realm" => challenge.realm,
      "method" => challenge.method,
      "intent" => challenge.intent,
      "request" => decode_request(challenge.request)
    }
    |> maybe_put("description", challenge.description)
    |> maybe_put("digest", challenge.digest)
    |> maybe_put("expires", challenge.expires)
    |> maybe_put("opaque", challenge.opaque)
  end

  # Converts a string-keyed MCP challenge map to a Challenge struct.
  # Encodes `request` from native JSON object back to base64url for internal use.
  defp challenge_from_map(
         %{"id" => id, "realm" => realm, "method" => method, "intent" => intent, "request" => request} = map
       )
       when is_binary(id) and is_binary(realm) and is_binary(method) and is_binary(intent) do
    encoded = encode_request(request)

    with :ok <- if(encoded == :invalid, do: {:error, :invalid_challenge}, else: :ok),
         :ok <- validate_optional_strings(map) do
      challenge = %Challenge{
        id: id,
        realm: realm,
        method: method,
        intent: intent,
        request: encoded,
        description: Map.get(map, "description"),
        digest: Map.get(map, "digest"),
        expires: Map.get(map, "expires"),
        opaque: Map.get(map, "opaque")
      }

      # Parse-time field-shape rejection (Task 72). MCP's transport error
      # vocabulary is coarse (JSON-RPC-shaped), so a malformed field collapses to
      # the existing `:invalid_challenge` rather than surfacing the distinct atom
      # the header/credential parse paths return.
      case Challenge.validate_fields(challenge) do
        :ok -> {:ok, challenge}
        {:error, _reason} -> {:error, :invalid_challenge}
      end
    end
  end

  defp challenge_from_map(_), do: {:error, :invalid_challenge}

  # Validates that optional challenge fields, when present, are strings.
  # Rejects malformed values (e.g., "expires": %{}) that would crash HMAC verification.
  @optional_string_fields ~w(description digest expires opaque)
  defp validate_optional_strings(map) do
    Enum.find_value(@optional_string_fields, :ok, fn field ->
      case Map.fetch(map, field) do
        :error -> nil
        {:ok, value} when is_binary(value) -> nil
        _bad -> {:error, :invalid_challenge}
      end
    end)
  end

  # Converts a Credential struct to a string-keyed map for _meta embedding.
  defp credential_to_map(%Credential{} = credential) do
    map = %{
      "challenge" => challenge_to_map(credential.challenge),
      "payload" => credential.payload
    }

    maybe_put(map, "source", credential.source)
  end

  # Converts a string-keyed credential map from _meta into a Credential struct.
  defp credential_from_map(%{"source" => source}) when not is_binary(source), do: {:error, :invalid_credential}

  defp credential_from_map(%{"challenge" => challenge_map, "payload" => payload} = map)
       when is_map(challenge_map) and is_map(payload) do
    with {:ok, challenge} <- challenge_from_map(challenge_map) do
      {:ok,
       %Credential{
         challenge: challenge,
         payload: payload,
         source: Map.get(map, "source")
       }}
    end
  end

  defp credential_from_map(_), do: {:error, :invalid_credential}

  defp extract_challenges_from_data(%{"challenges" => challenges}) when is_list(challenges) and challenges != [] do
    extract_challenges_from_list(challenges)
  end

  defp extract_challenges_from_data(%{"challenges" => []}), do: {:error, :no_challenges}
  defp extract_challenges_from_data(%{"challenges" => _}), do: {:error, :invalid_challenge}
  defp extract_challenges_from_data(%{}), do: {:error, :no_challenges}

  # One malformed entry must not discard the rest (mpp-rs #447). Error only
  # when nothing in the list parses.
  defp extract_challenges_from_list(challenges) do
    results = Enum.map(challenges, &challenge_from_map/1)

    case for {:ok, challenge} <- results, do: challenge do
      [] -> Enum.find(results, {:error, :invalid_challenge}, &match?({:error, _}, &1))
      parsed -> {:ok, parsed}
    end
  end

  # Converts a Receipt struct + challenge_id to an MCP receipt map (adds challengeId).
  defp receipt_to_mcp_map(%Receipt{} = receipt, challenge_id) do
    core = %{
      "status" => receipt.status,
      "method" => receipt.method,
      "timestamp" => receipt.timestamp,
      "reference" => receipt.reference,
      "challengeId" => challenge_id
    }

    receipt.extensions
    |> Map.drop([
      "status",
      "method",
      "timestamp",
      "reference",
      "externalId",
      "subscriptionId",
      "fundingCurrency",
      "challengeId"
    ])
    |> Map.merge(core)
    |> maybe_put("externalId", receipt.external_id)
    |> maybe_put("subscriptionId", receipt.subscription_id)
    |> maybe_put("fundingCurrency", receipt.funding_currency)
  end

  # Decodes base64url-encoded request to a native JSON map for MCP wire format.
  # Challenge.request is always base64url-encoded JSON (enforced at creation).
  # Both decode failures indicate data corruption — raise instead of silently
  # passing a raw string where the MCP spec requires a JSON object.
  defp decode_request(request) when is_binary(request) do
    {:ok, json} = Base.url_decode64(request, padding: false)
    Jason.decode!(json)
  end

  # RFC 8785 JCS ensures cross-SDK HMAC interop (matching mppx/mpp-rs canonicalization).
  # Rejects maps containing floats — MPP amounts are strings in base units, floats are
  # a protocol violation. Returns :invalid (same as non-map/non-binary clause below).
  defp encode_request(request) when is_map(request), do: encode_json_parameter(request)
  defp encode_request(request) when is_binary(request), do: request
  defp encode_request(_request), do: :invalid

  defp encode_json_parameter(value) do
    if jcs_compatible?(value) do
      value |> JCS.canonicalize() |> Base.url_encode64(padding: false)
    else
      :invalid
    end
  end

  # Checks that a term contains only JCS-supported types (no floats).
  # Mirrors JCS.canonicalize/1 clause coverage: map, list, binary, integer, boolean, nil.
  # Keys must be strings: `JCS.canonicalize/1` raises on non-string map keys
  # (RFC 8785 contract), so a non-binary key must fail this pre-check and
  # surface as `:invalid` / `{:error, :invalid_challenge}` instead of raising.
  defp jcs_compatible?(term) when is_struct(term), do: false
  defp jcs_compatible?(term) when is_map(term), do: Enum.all?(term, fn {k, v} -> is_binary(k) and jcs_compatible?(v) end)
  defp jcs_compatible?(term) when is_list(term), do: Enum.all?(term, &jcs_compatible?/1)
  defp jcs_compatible?(term) when is_binary(term), do: true
  defp jcs_compatible?(term) when is_integer(term), do: true
  defp jcs_compatible?(term) when is_boolean(term), do: true
  defp jcs_compatible?(nil), do: true
  defp jcs_compatible?(_), do: false

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)
end
