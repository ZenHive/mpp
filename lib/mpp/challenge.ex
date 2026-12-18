defmodule MPP.Challenge do
  @moduledoc """
  Payment challenge — the 402 response that tells a client what to pay.

  A challenge is returned in the `WWW-Authenticate: Payment` header when a
  request lacks a valid payment credential. The challenge ID is HMAC-SHA256
  bound to all challenge parameters, making it tamper-proof without requiring
  server-side state.

  ## HMAC Binding

  The challenge ID is computed as:

      base64url(HMAC-SHA256(secret_key, realm|method|intent|request|expires|digest|opaque))

  Seven fixed positional slots joined by `|`. Optional fields use empty string
  when absent, preserving slot positions. The `request` and `opaque` fields are
  used as their raw base64url-encoded strings (never re-serialized).

  When the optional `header` auth-param is advertised, an extra slot is
  inserted immediately before `opaque` (draft-01 §HMAC-SHA256 Challenge Binding;
  mppx / mpp-rs layout). Header-less challenges keep the seven-slot input
  byte-for-byte. See `compute_id/2`.

  ## Key Rotation

  Wherever a secret key is accepted, a non-empty list of keys is accepted too:
  `[current | previous]`. `create/2` signs with the first key; `verify/2` and
  `verify_server_binding/3` accept an id that matches under any listed key, so
  challenges issued before a rotation stay valid until they expire (mppx
  `secretKey: [current, ...previous]`; mpp-rs `with_previous_secret_keys`).
  Drop a previous key from the list once its challenges have expired.

  ## Fields

    * `id` — HMAC-SHA256 challenge ID (computed by `create/2`)
    * `realm` — server protection space (e.g., `"api.example.com"`)
    * `method` — payment method name (e.g., `"stripe"`, `"tempo"`)
    * `intent` — intent type (e.g., `"charge"`)
    * `request` — base64url-encoded JSON request payload (pre-encoded)
    * `description` — (optional) human-readable description
    * `digest` — (optional) content digest per RFC 9530
    * `expires` — (optional) RFC 3339 expiration timestamp
    * `header` — (optional) credential HTTP field. `create/2` stores only
      `Payment-Authorization` (any ASCII case, spelling preserved).
      `Authorization` is the default and is never stored. Any other value is
      dropped on create and rejected at parse time.
    * `opaque` — (optional) base64url-encoded JSON server correlation data
  """

  use Descripex, namespace: "/protocol"

  alias MPP.Challenge.Meta
  alias MPP.Codec

  @type t :: %__MODULE__{
          id: String.t() | nil,
          realm: String.t(),
          method: String.t(),
          intent: String.t(),
          request: String.t(),
          description: String.t() | nil,
          digest: String.t() | nil,
          expires: String.t() | nil,
          header: String.t() | nil,
          opaque: String.t() | nil,
          legacy_unicode_escape: boolean()
        }

  @enforce_keys [:realm, :method, :intent, :request]
  defstruct [
    :id,
    :realm,
    :method,
    :intent,
    :request,
    :description,
    :digest,
    :expires,
    :header,
    :opaque,
    # Set by `MPP.Headers.parse_challenge/1` when a quoted value the challenge
    # binds or echoes held a legacy backslash-u escape. Never serialized.
    legacy_unicode_escape: false
  ]

  @typedoc """
  One HMAC secret key, or `[current | previous]` during a key rotation.
  Challenges are issued with the first key and verified against all of them.
  """
  @type secret_keys :: String.t() | [String.t(), ...]

  @hmac_separator "|"
  @authorization_header "Authorization"
  @payment_authorization_header "Payment-Authorization"

  api(:create, "Create a new challenge with an HMAC-SHA256 bound ID.",
    params: [
      params: [
        kind: :value,
        description:
          "Keyword list with `:realm`, `:method`, `:intent`, `:request` (required) and `:description`, `:digest`, `:expires`, `:header`, `:opaque` (optional). `nonce: true` adds a fresh `_mpp_nonce` (16 random bytes, base64url) to an `:opaque` JSON object, so no two issued challenges share an id"
      ],
      secret_key: [
        kind: :value,
        description: "HMAC-SHA256 secret key for challenge binding, or a non-empty list of keys whose first entry signs"
      ]
    ],
    returns: %{type: :struct, description: "Challenge struct with computed `id`"},
    composes_with: [:verify]
  )

  @spec create(keyword(), secret_keys()) :: t()
  def create(params, secret_key) when is_list(params) and (is_binary(secret_key) or is_list(secret_key)) do
    [signing_key | _previous] = secret_key |> validate_secret_key!() |> List.wrap()
    {nonce?, params} = Keyword.pop(params, :nonce, false)

    challenge =
      params
      |> Keyword.delete(:id)
      |> Keyword.update(:header, nil, &bound_header/1)
      |> put_nonce(nonce?)
      |> then(&struct!(__MODULE__, &1))

    %{challenge | id: compute_id(challenge, signing_key)}
  end

  defp put_nonce(params, true), do: Keyword.put(params, :opaque, Meta.with_nonce(params[:opaque]))
  defp put_nonce(params, _nonce?), do: params

  api(:same_payment?, "Check whether a refetched challenge asks for the payment the payer approved.",
    params: [
      approved: [kind: :value, description: "Challenge the payer approved"],
      next: [kind: :value, description: "Fresh challenge to compare with the approval"]
    ],
    returns: %{type: :boolean, description: "true when both challenges have the same payment terms"}
  )

  @doc """
  Compares the payment terms of an approved challenge and a fresh challenge.

  Ignores the challenge ID, expiry, issuance-only opaque metadata and, for Tempo
  sessions, the request's `methodDetails.sessionSnapshot`. The advertised header,
  route scope and application metadata are part of the comparison. Returns false
  for an unreadable request or a challenge that `payable?/1` rejects.
  """
  @spec same_payment?(t(), t()) :: boolean()
  def same_payment?(%__MODULE__{} = approved, %__MODULE__{} = next) do
    with true <- payable?(approved) and payable?(next),
         {:ok, approved_request} <- decode_request(approved.request),
         {:ok, next_request} <- decode_request(next.request) do
      payment_terms(approved, approved_request) == payment_terms(next, next_request)
    else
      _ -> false
    end
  end

  defp payment_terms(challenge, request) do
    {challenge.realm, challenge.method, challenge.intent, challenge.description, challenge.digest,
     advertised_header(challenge.header), payment_request(challenge, request), payment_opaque(challenge.opaque)}
  end

  defp payment_request(%{method: "tempo", intent: "session"}, %{"methodDetails" => %{} = details} = request) do
    stable = Map.delete(details, "sessionSnapshot")
    if map_size(stable) == 0, do: Map.delete(request, "methodDetails"), else: Map.put(request, "methodDetails", stable)
  end

  defp payment_request(_challenge, request), do: request

  defp payment_opaque(opaque) do
    case Meta.route_form(opaque) do
      nil -> nil
      {:json, %{} = stable} -> stable
      _ -> opaque
    end
  end

  api(
    :verify,
    "Verify a challenge's HMAC-bound ID against a secret key, or against every key of a list, using constant-time comparison.",
    params: [
      challenge: [kind: :value, description: "Challenge struct to verify"],
      secret_key: [
        kind: :value,
        description:
          "HMAC-SHA256 secret key used when challenge was created, or a list of keys (current plus previous) of which any may match"
      ]
    ],
    returns: %{type: :tagged, description: "`:ok` if valid, `{:error, :invalid_challenge}` if tampered"},
    errors: [:invalid_challenge],
    composes_with: [:create]
  )

  @spec verify(t(), secret_keys()) :: :ok | {:error, :invalid_challenge}
  def verify(%__MODULE__{id: id} = challenge, secret_key)
      when is_binary(id) and (is_binary(secret_key) or is_list(secret_key)) do
    match_any_key(id, challenge, secret_key)
  end

  def verify(%__MODULE__{id: nil}, _secret_key), do: {:error, :invalid_challenge}

  api(
    :verify_server_binding,
    "Verify challenge HMAC using the server's configured realm (Tier-1 server binding). Recomputes the ID with `server_realm` instead of the echoed realm, matching mpp-rs `verify_hmac_and_expiry`.",
    params: [
      challenge: [kind: :value, description: "Challenge struct with echoed fields"],
      secret_key: [
        kind: :value,
        description: "HMAC-SHA256 secret key, or a list of keys (current plus previous) of which any may match"
      ],
      server_realm: [kind: :value, description: "Server's configured protection space realm"]
    ],
    returns: %{type: :tagged, description: "`:ok` if valid, `{:error, :invalid_challenge}` if tampered"},
    errors: [:invalid_challenge],
    composes_with: [:create, :verify]
  )

  @spec verify_server_binding(t(), secret_keys(), String.t()) :: :ok | {:error, :invalid_challenge}
  def verify_server_binding(%__MODULE__{id: id} = challenge, secret_key, server_realm)
      when is_binary(id) and (is_binary(secret_key) or is_list(secret_key)) and is_binary(server_realm) do
    match_any_key(id, %{challenge | realm: server_realm}, secret_key)
  end

  def verify_server_binding(%__MODULE__{id: nil}, _secret_key, _server_realm), do: {:error, :invalid_challenge}

  # The binding input is built once; only the HMAC is recomputed per key (mppx
  # `verify`, refs/mppx/src/Challenge.ts). Every key is evaluated, with a
  # constant-time comparison each, and the reduction never stops at a match,
  # so the work done does not depend on which key (if any) signed the id.
  defp match_any_key(id, challenge, secret_key) do
    input = binding_input(challenge)

    matched? =
      secret_key
      |> List.wrap()
      |> Enum.reduce(false, fn key, matched? ->
        Plug.Crypto.secure_compare(id, hmac_id(input, key)) or matched?
      end)

    if matched?, do: :ok, else: {:error, :invalid_challenge}
  end

  api(
    :validate_fields,
    "Validate the field shapes of a parsed challenge (id non-empty, method `[a-z]+`, intent non-empty without `|`, request base64url-JSON object, opaque base64url, digest `sha-256=…`, expires RFC 3339, header absent, empty, Authorization or Payment-Authorization). Returns distinct error atoms so a malformed field is rejected at parse time rather than deferring to a downstream mismatch.",
    params: [
      challenge: [
        kind: :value,
        description: "Challenge struct built from a parsed WWW-Authenticate header or echoed credential"
      ]
    ],
    returns: %{type: :tagged, description: "`:ok` if all fields are well-formed, `{:error, reason}` otherwise"},
    errors: [
      :empty_id,
      :invalid_method,
      :invalid_intent,
      :invalid_opaque,
      :invalid_header,
      :invalid_request,
      :invalid_digest,
      :invalid_expires
    ],
    composes_with: [:create, :verify]
  )

  @spec validate_fields(t()) ::
          :ok
          | {:error,
             :empty_id
             | :invalid_method
             | :invalid_intent
             | :invalid_opaque
             | :invalid_header
             | :invalid_request
             | :invalid_digest
             | :invalid_expires}
  def validate_fields(%__MODULE__{} = challenge) do
    with :ok <- validate_id(challenge.id),
         :ok <- validate_method(challenge.method),
         :ok <- validate_intent(challenge.intent),
         :ok <- validate_opaque(challenge.opaque),
         :ok <- validate_header(challenge.header),
         :ok <- validate_request(challenge.request),
         :ok <- validate_digest(challenge.digest) do
      validate_expires(challenge.expires)
    end
  end

  # id MUST be non-empty (mpp-rs "Empty 'id' parameter"; mppx `z.minLength(1)`).
  defp validate_id(id) when is_binary(id) and id != "", do: :ok
  defp validate_id(_id), do: {:error, :empty_id}

  # method MUST match the core draft's `payment-method-id = 1*LOWERALPHA`
  # (refs/mpp-specs/specs/core/draft-httpauth-payment-00.md). Both reference
  # SDKs apply it: mppx `methodPattern = /^[a-z]+$/` (refs/mppx/src/Challenge.ts),
  # mpp-rs `is_valid_method_id` (refs/mpp-rs/src/protocol/core/types.rs).
  defp validate_method(method) when is_binary(method) do
    if valid_method_name?(method), do: :ok, else: {:error, :invalid_method}
  end

  defp validate_method(_method), do: {:error, :invalid_method}

  # Lowercase ASCII letters only.
  # Shared with `MPP.Plug.init/1` so a non-conformant server config fails at boot
  # instead of emitting challenges no reference client (including this library's
  # own parse paths) can parse.
  api(
    :valid_method_name?,
    "Check whether a string is a valid MPP payment-method name: one or more lowercase ASCII letters (core draft `payment-method-id = 1*LOWERALPHA`).",
    params: [
      method: [kind: :value, description: "Candidate payment-method name"]
    ],
    returns: %{type: :boolean, description: "true when the name conforms to the method-identifier grammar"}
  )

  @spec valid_method_name?(String.t()) :: boolean()
  def valid_method_name?(method) when is_binary(method) and method != "" do
    method |> :binary.bin_to_list() |> Enum.all?(&(&1 in ?a..?z))
  end

  def valid_method_name?(method) when is_binary(method), do: false

  api(
    :header_text?,
    "Return whether a value can be written into a challenge header unchanged: only HTAB and printable ASCII (0x20-0x7E).",
    params: [value: [kind: :value, description: "Candidate auth-param value"]],
    returns: %{type: :boolean, description: "true when every byte is HTAB or printable ASCII"}
  )

  @doc """
  Return whether a value can be written into a challenge header unchanged.

  A quoted-pair escapes a single character, so only HTAB and printable ASCII
  survive a round trip through a quoted-string (mpp-rs `escape_quoted_value`,
  refs/mpp-rs/src/protocol/core/auth_params.rs). Every auth-param the challenge
  id binds or the credential echoes must satisfy this; `description` is exempt.
  """
  @spec header_text?(String.t()) :: boolean()
  def header_text?(value) when is_binary(value) do
    value |> :binary.bin_to_list() |> Enum.all?(&(&1 == ?\t or &1 in 0x20..0x7E))
  end

  # request MUST base64url-decode to a valid JSON object (mpp-rs validates JSON via
  # `serde_json::from_slice`; mppx via `PaymentRequest.deserialize` + `z.record`,
  # which requires an object). The raw base64url string stays on the struct so the
  # HMAC binds the wire bytes — this only checks the shape, discarding the decode.
  defp validate_request(request) do
    case decode_request(request) do
      {:ok, _object} -> :ok
      error -> error
    end
  end

  defp decode_request(request) when is_binary(request) do
    case Codec.decode_base64_json(request) do
      {:ok, %{} = object} -> {:ok, object}
      _ -> {:error, :invalid_request}
    end
  end

  defp decode_request(_request), do: {:error, :invalid_request}

  # Any non-empty intent without `|`, so a custom one such as "payment plan"
  # parses (mppx `intent: z.string()`, refs/mppx/src/Challenge.ts:76; mpp-rs
  # #670 `is_valid_intent_name`, refs/mpp-rs/src/protocol/core/headers.rs:281-286).
  # `|` would shift an HMAC slot, and invalid UTF-8 could not be echoed in a
  # JSON credential. A route still pins the intent it expects.
  # `MPP.Discovery.PaymentInfo` applies the same rule to `x-payment-info` offers.
  api(
    :validate_intent,
    "Validate that an intent name is a non-empty valid UTF-8 binary containing no `|` separator.",
    params: [intent: [kind: :value, description: "Intent identifier string to validate"]],
    returns: %{type: :tagged_tuple, description: "`:ok` when valid, `{:error, :invalid_intent}` otherwise"}
  )

  @doc false
  @spec validate_intent(term()) :: :ok | {:error, :invalid_intent}
  def validate_intent(intent) when is_binary(intent) and intent != "" do
    if String.valid?(intent) and not String.contains?(intent, "|"), do: :ok, else: {:error, :invalid_intent}
  end

  def validate_intent(_intent), do: {:error, :invalid_intent}

  defp validate_opaque(nil), do: :ok

  # mpp-rs `base64url_decode` accepts the URL-safe alphabet and standard
  # base64 (`+`, `/`, `=` padding) after normalizing to unpadded base64url.
  defp validate_opaque(opaque) when is_binary(opaque) do
    normalized =
      opaque
      |> String.replace("=", "")
      |> String.replace("+", "-")
      |> String.replace("/", "_")

    case Base.url_decode64(normalized, padding: false) do
      {:ok, _} -> :ok
      :error -> {:error, :invalid_opaque}
    end
  end

  defp validate_opaque(_opaque), do: {:error, :invalid_opaque}

  # Absent, empty, and `Authorization` are the implicit default. Only
  # `Payment-Authorization` may be selected; every other name is rejected
  # (mpp-rs `parse_advertised_credential_header`).
  defp validate_header(nil), do: :ok
  defp validate_header(""), do: :ok

  defp validate_header(header) when is_binary(header) do
    cond do
      payment_authorization_header?(header) -> :ok
      default_credential_header?(header) -> :ok
      true -> {:error, :invalid_header}
    end
  end

  defp validate_header(_header), do: {:error, :invalid_header}

  # Accept bare base64 and the RFC 9530 byte-sequence spelling, as in mpp-rs #496.
  defp validate_digest(nil), do: :ok

  defp validate_digest("sha-256=" <> value) do
    if Regex.match?(~r/\A(?:[A-Za-z0-9+\/_=-]+|:[A-Za-z0-9+\/_=-]+:)\z/, value),
      do: :ok,
      else: {:error, :invalid_digest}
  end

  defp validate_digest(_digest), do: {:error, :invalid_digest}

  # expires, when present, MUST be RFC 3339. Parse-time rejection (mpp-rs #377
  # `is_iso8601_timestamp`, refs/mpp-rs/src/protocol/core/headers.rs:210,284)
  # so a malformed timestamp never reaches HMAC / verifier expiry checks.
  # Absent expires still parses; server-side `Verifier.check_expiration/1` is
  # unchanged (missing vs expired vs malformed stay distinct there).
  defp validate_expires(nil), do: :ok

  defp validate_expires(expires) when is_binary(expires) do
    case DateTime.from_iso8601(expires) do
      {:ok, _dt, _offset} -> :ok
      {:error, _} -> {:error, :invalid_expires}
    end
  end

  defp validate_expires(_expires), do: {:error, :invalid_expires}

  api(
    :payment_authorization_header,
    "Return the only non-default credential field name this specification allows (`Payment-Authorization`).",
    returns: %{type: :string, description: "`Payment-Authorization`"}
  )

  @doc "Return the only non-default credential field name the draft allows."
  @spec payment_authorization_header() :: String.t()
  def payment_authorization_header, do: @payment_authorization_header

  api(:credential_header, "Return the HTTP field a client must use for this challenge's Payment credential.",
    params: [
      challenge: [kind: :value, description: "Challenge struct"]
    ],
    returns: %{
      type: :string,
      description:
        "The advertised `Payment-Authorization` spelling, or `Authorization` for the default and for any other value"
    }
  )

  @doc """
  Return the HTTP field a client must use for this challenge's Payment credential.

  `Payment-Authorization` matches in any ASCII case and the stored spelling is
  returned. Every other value, including `Cookie`, falls back to `Authorization`
  so a challenge cannot steer the credential into another field (mpp-rs #453).
  """
  @spec credential_header(t()) :: String.t()
  def credential_header(%__MODULE__{header: header}) do
    case bound_header(header) do
      nil -> @authorization_header
      name -> name
    end
  end

  api(:payable?, "Return whether a client may send a Payment credential for this challenge.",
    params: [
      challenge: [kind: :value, description: "Challenge struct"]
    ],
    returns: %{
      type: :boolean,
      description:
        "false when `header` is present and is not `Payment-Authorization` (compared case-insensitively), or when the challenge was parsed with a legacy backslash-u escape in a bound parameter"
    }
  )

  @doc """
  Return whether a client may send a Payment credential for this challenge.

  The draft allows only `Payment-Authorization` as a non-default `header` value,
  compared case-insensitively. Any other advertised value is an unrecognized
  challenge (draft-01 § Credentials) and must not be paid.

  A challenge parsed from a header that carried a legacy backslash-u escape in a
  bound parameter is not payable either: its values are not the ones the server
  bound into the id.
  """
  @spec payable?(t()) :: boolean()
  def payable?(%__MODULE__{legacy_unicode_escape: true}), do: false

  def payable?(%__MODULE__{header: header}) do
    case advertised_header(header) do
      nil -> true
      name -> payment_authorization_header?(name)
    end
  end

  api(
    :refuse_legacy!,
    "Return the challenge unchanged, or raise when it was parsed with a legacy backslash-u escape in a bound parameter. Called wherever a challenge is written back out.",
    params: [challenge: [kind: :value, description: "Challenge struct"]],
    returns: %{type: :struct, description: "The same `MPP.Challenge`"},
    errors: [:argument_error]
  )

  @doc """
  Return the challenge unchanged, or raise `ArgumentError` when it was parsed
  with a legacy backslash-u escape in a bound parameter.

  Sending such a challenge on would hand its receiver values the issuer never
  bound, without the marker that says so (mpp-rs `format_www_authenticate`
  refuses it, refs/mpp-rs/src/protocol/core/headers.rs).
  """
  @spec refuse_legacy!(t()) :: t()
  def refuse_legacy!(%__MODULE__{legacy_unicode_escape: true}) do
    raise ArgumentError,
          "MPP challenge was parsed from a header with a legacy unicode escape in a bound parameter; " <>
            "its values are not the ones its issuer bound"
  end

  def refuse_legacy!(%__MODULE__{} = challenge), do: challenge

  api(
    :bound_header,
    "Return the credential field name create/format HMAC-bind and emit. Only `Payment-Authorization` (any ASCII case) is returned, with the caller's spelling preserved; every other value is nil.",
    params: [header: [kind: :value, description: "Candidate `header` auth-param or nil"]],
    returns: %{
      type: :string,
      description: "The `Payment-Authorization` spelling to bind, or nil"
    }
  )

  @doc """
  Return the credential field name `create/2` stores and `format_challenge/1` emits.

  Only `Payment-Authorization` (any ASCII case) is kept, with its spelling
  preserved so the HMAC binds the bytes the server chose. `Authorization`,
  `Cookie`, and any other value return nil (draft-httpauth-payment-01
  § Credentials; mpp-rs #453).
  """
  @spec bound_header(String.t() | nil) :: String.t() | nil
  def bound_header(nil), do: nil
  def bound_header(""), do: nil

  def bound_header(header) when is_binary(header) do
    if payment_authorization_header?(header), do: header
  end

  defp payment_authorization_header?(header) when is_binary(header) do
    String.downcase(header, :ascii) == String.downcase(@payment_authorization_header, :ascii)
  end

  api(
    :advertised_header,
    "Normalize a credential-header name: `Authorization` (any ASCII case) and empty become nil; any other value is returned as advertised.",
    params: [header: [kind: :value, description: "Advertised `header` auth-param or nil"]],
    returns: %{type: :string, description: "Advertised field name, or nil for the Authorization default"}
  )

  @doc false
  @spec advertised_header(String.t() | nil) :: String.t() | nil
  def advertised_header(nil), do: nil
  def advertised_header(""), do: nil

  def advertised_header(header) when is_binary(header) do
    if default_credential_header?(header), do: nil, else: header
  end

  defp default_credential_header?(header) when is_binary(header) do
    String.downcase(header, :ascii) == String.downcase(@authorization_header, :ascii)
  end

  @min_secret_key_bytes 32

  api(
    :validate_secret_key!,
    "Return the secret key (or non-empty list of secret keys) unchanged, or raise when any key is not a binary of at least 32 bytes. Called before a challenge is created or a credential verified.",
    params: [
      secret_key: [kind: :value, description: "Server secret key for HMAC-SHA256, or a non-empty list of keys"]
    ],
    returns: %{type: :string, description: "The same secret key or list of keys"},
    errors: [:argument_error]
  )

  @doc """
  Return the secret key unchanged, or raise `ArgumentError` when it is not a
  binary of at least 32 bytes.

  A list is accepted for key rotation (`[current | previous]`). It must be
  non-empty and every entry must pass the same check: a weak previous key
  verifies challenges just as the current one does (mpp-rs `check_secret_key`,
  refs/mpp-rs/src/server/mpp.rs).

  Whoever can guess the key can mint challenges for any amount (mppx
  `SecretKey.assert`; mpp-rs `validate_secret_key`,
  refs/mpp-rs/src/protocol/core/binding.rs).
  """
  @spec validate_secret_key!(term()) :: secret_keys()
  def validate_secret_key!(key) when is_binary(key) and byte_size(key) >= @min_secret_key_bytes, do: key

  def validate_secret_key!([_ | _] = keys) do
    if Enum.all?(keys, &(is_binary(&1) and byte_size(&1) >= @min_secret_key_bytes)) do
      keys
    else
      raise ArgumentError,
            "every MPP secret key in a list must be a binary of at least #{@min_secret_key_bytes} bytes " <>
              "(generate one with `openssl rand -base64 32`)"
    end
  end

  def validate_secret_key!([]) do
    raise ArgumentError, "MPP secret key list must not be empty; pass the current key first, then previous keys"
  end

  def validate_secret_key!(_key) do
    raise ArgumentError,
          "MPP secret key must be a binary of at least #{@min_secret_key_bytes} bytes " <>
            "(generate one with `openssl rand -base64 32`), or a non-empty list of such keys"
  end

  api(
    :compute_id,
    "Compute the HMAC-SHA256 id of a challenge's bound fields. Applies no key-length check; `create/2` is the way to issue a challenge.",
    params: [
      challenge: [kind: :value, description: "Challenge struct; its `id` is ignored"],
      secret_key: [kind: :value, description: "HMAC key"]
    ],
    returns: %{type: :string, description: "Base64url id without padding"}
  )

  @doc """
  Compute the HMAC-SHA256 id of a challenge's bound fields.

  The id algorithm on its own, for published test vectors and interop tooling
  (mpp-rs `compute_challenge_id`). It applies no key-length check; issue
  challenges with `create/2`.
  """
  # Computes the HMAC-SHA256 challenge ID.
  #
  # Legacy seven-slot input (header-less, 0.16.0 byte-for-byte):
  #   realm|method|intent|request|expires_or_empty|digest_or_empty|opaque_or_empty
  #
  # When a non-default `header` is advertised, that value is inserted immediately
  # before `opaque` (mppx `idBindingInput`, refs/mppx/src/Challenge.ts:691-713;
  # mpp-rs `compute_challenge_id_with_header`, refs/mpp-rs/src/protocol/core/challenge.rs:522-538).
  #
  # draft-httpauth-payment-01 §HMAC-SHA256 Challenge Binding defines the same two
  # layouts (mpp-specs #362 aligned the spec to the SDKs, closing mpp-specs#357),
  # with three test vectors pinned in test/mpp/challenge_conformance_test.exs.
  @spec compute_id(t(), String.t()) :: String.t()
  def compute_id(%__MODULE__{} = challenge, secret_key) when is_binary(secret_key) do
    challenge |> binding_input() |> hmac_id(secret_key)
  end

  defp binding_input(%__MODULE__{} = challenge) do
    slots = [
      challenge.realm,
      challenge.method,
      challenge.intent,
      challenge.request,
      challenge.expires || "",
      challenge.digest || ""
    ]

    header_slot =
      case advertised_header(challenge.header) do
        nil -> []
        header -> [header]
      end

    Enum.join(slots ++ header_slot ++ [challenge.opaque || ""], @hmac_separator)
  end

  defp hmac_id(input, secret_key) when is_binary(secret_key) do
    :hmac
    |> :crypto.mac(:sha256, secret_key, input)
    |> Base.url_encode64(padding: false)
  end
end
