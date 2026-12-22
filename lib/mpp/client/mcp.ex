defmodule MPP.Client.MCP do
  @moduledoc """
  Payment-aware MCP client orchestration.

  Wraps a JSON-RPC send function: if the response is payment-required
  (`-32042` or payment-required result metadata), or a `-32043` re-challenge
  carrying a non-empty challenge list, selects a challenge through
  `MPP.Client.SelectionPolicy`, asks `on_payment_required` for approval, pays
  via `MPP.Client.MultiProvider`, and retries the original request with the
  credential attached.

  Total payment attempts per `call/4` are bounded at **two**: the initial
  `-32042` payment plus at most one re-payment on a `-32043` that carries
  challenges. A `-32043` without challenges surfaces immediately. This is a
  deliberate divergence from mppx `maxPaymentAttempts = 3`
  (`refs/mppx/src/mcp/client/McpClient.ts`) so a malicious server cannot drain
  a client wallet through repeated re-challenges.

  MCP has no request origin, so providers are paid with `request_url: nil`:
  a zero-amount Tempo proof is signed only for a realm listed as a bare
  string in the provider's `:trusted_tempo_proof_realms`
  (see `MPP.Client.Providers.Tempo`).

  With `require_https: true` the client pays only for an endpoint `:url` that
  HTTPS-only mode allows (`MPP.HTTPS`): a payment-required answer from a plain
  `http:` or `ws:` endpoint outside loopback is `{:error, {:https_required, origin}}`
  before a challenge is selected, so no credential is created or sent.

  When no offered challenge is payable, the result is
  `{:error, {:no_supported_challenge, message}}`, where `message` names each
  offer and why a configured provider declined it
  (`MPP.Client.SelectionPolicy.no_supported_challenge_message/2`).

  Approval runs **after** challenge selection and **before** each payment —
  matching `refs/mppx/src/mcp/client/McpClient.ts`. A declined approval neither
  pays nor retries.

      client = MPP.Client.MCP.new(provider: my_provider)
      MPP.Client.MCP.call(client, request, &MyTransport.send/1)
  """

  use Descripex, namespace: "/client"

  alias MPP.Challenge
  alias MPP.Client.MultiProvider
  alias MPP.Client.PaymentOutcomeUnknownError
  alias MPP.Client.SelectionPolicy
  alias MPP.Client.Spend
  alias MPP.Client.Transport
  alias MPP.Client.Transport.MCP, as: MCPTransport

  # Initial `-32042` payment + at most one `-32043` re-challenge. mppx uses 3
  # (`maxPaymentAttempts` in refs/mppx/src/mcp/client/McpClient.ts); we stay at 2.
  @max_payment_attempts 2

  @type approval :: (Challenge.t() -> boolean())

  @type t :: %__MODULE__{
          provider: MultiProvider.t(),
          selection: SelectionPolicy.t(),
          on_payment_required: approval() | nil,
          spend: Spend.t() | nil,
          require_https: boolean(),
          url: String.t() | URI.t() | :local | nil
        }

  @enforce_keys [:provider]
  defstruct provider: nil,
            selection: SelectionPolicy.default(),
            on_payment_required: nil,
            spend: nil,
            require_https: false,
            url: nil

  api(:new, "Build a payment-aware MCP client from provider and policy options.",
    params: [
      opts: [
        kind: :value,
        description: "Keyword options. Required: `:provider`. See new/1."
      ]
    ],
    returns: %{type: :struct, description: "MPP.Client.MCP struct"}
  )

  @doc """
  Build a payment-aware MCP client.

  ## Options

    * `:provider` — required. An `MPP.Client.MultiProvider`, a `{module, config}`
      tuple, or a provider module
    * `:selection` — `MPP.Client.SelectionPolicy.t()`. Defaults to
      `:server_order`, or `{:accept_payment, entries}` when `:accept_payment` is
      set
    * `:accept_payment` — preference entries used as the default ranking policy
    * `:on_payment_required` — `(MPP.Challenge.t() -> boolean())` invoked after
      challenge selection and before payment. Omitted or `nil` auto-approves.
    * `:max_payment`, `:budget`, `:tokens` — spending limits, see
      `MPP.Client.Spend`. A selected challenge is checked against
      `:max_payment` before the approval hook runs, and its amount is reserved
      in the `:budget` before the provider is asked for a credential. A
      refused payment is `{:error, %MPP.Client.PaymentLimitExceededError{}}`.
      While either is set, only `charge` challenges are paid.
    * `:require_https` — (default `false`) HTTPS-only mode, see `MPP.HTTPS`
      (mppx `requireHttps`, mpp-rs `require_https`; set here only, never from
      an environment variable). Needs `:url`.
    * `:url` — the endpoint `send_fun` sends to, as a string or `URI`
      (`https:`, `http:`, `wss:` or `ws:`), or `:local` for a transport that
      does not leave the machine (stdio, in-process). Read only under
      `:require_https`, where it is required: `send_fun` is opaque, so the
      endpoint cannot be checked without it. The caller keeps `:url` and
      `send_fun` in step, and `send_fun` must not follow a redirect to
      another origin.
  """
  @spec new(keyword()) :: t()
  def new(opts) when is_list(opts) do
    require_https = MPP.HTTPS.validate_option!(Keyword.get(opts, :require_https, false), "MPP.Client.MCP.new/1")

    %__MODULE__{
      provider: normalize_provider!(Keyword.get(opts, :provider)),
      selection: selection_from_opts(opts),
      on_payment_required: approval_from_opts(opts, :new),
      spend: Spend.new(opts),
      require_https: require_https,
      url: url_from_opts!(opts, require_https)
    }
  end

  api(:call, "Send a JSON-RPC request, paying at most twice (`-32042` plus one `-32043` re-challenge).",
    params: [
      client: [kind: :value, description: "MPP.Client.MCP struct from new/1"],
      request: [kind: :value, description: "JSON-RPC request map"],
      send_fun: [
        kind: :value,
        description: "Arity-1 function that sends the request and returns a JSON-RPC response map"
      ],
      opts: [
        kind: :value,
        description: "Optional `:on_payment_required` override; pass `nil` to bypass the configured hook"
      ]
    ],
    returns: %{
      type: :tagged_tuple,
      description: "`{:ok, response}` or `{:error, reason}`"
    },
    errors: [
      :payment_declined,
      :https_required,
      :no_supported_challenge,
      :legacy_unicode_escape,
      :malformed_envelope,
      :no_challenges,
      :invalid_challenge
    ]
  )

  @doc """
  Send `request` through `send_fun`, paying on `-32042` and at most once more
  on a `-32043` that carries challenges. An `invalid-challenge` answer to a
  credential that was sent, by this client or attached to `request` by the
  caller, is returned as final: the payment may already be settled.
  After `payment-expired`, the remaining attempt can only resend the same
  client-created credential for the same challenge, without another approval.

  `send_fun` receives the JSON-RPC request map and must return a JSON-RPC
  response map. Per-call `:on_payment_required` overrides the client hook;
  pass `nil` to bypass it (mppx `onPaymentRequired: null`). The approval hook
  fires on every payment. After two payment attempts the terminal response is
  returned as-is.

  When the send that carries a credential this client created raises, exits,
  throws or returns something other than a plain response map, the result is
  `{:error, %MPP.Client.PaymentOutcomeUnknownError{}}` with the challenge, the
  credential, the transaction hash when the provider can derive it, and the
  cause: the payment may have settled, and no further payment is made.
  """
  @spec call(t(), map(), (map() -> term()), keyword()) :: {:ok, map()} | {:error, term()}
  def call(%__MODULE__{} = client, %{} = request, send_fun, opts \\ []) when is_function(send_fun, 1) and is_list(opts) do
    hook = approval_for_call(client, opts)

    case send_fun.(request) do
      response when is_map(response) ->
        handle_response(client, request, response, send_fun, hook, 0)

      _other ->
        {:error, :malformed_envelope}
    end
  end

  defp handle_response(client, request, response, send_fun, hook, payments_made) do
    cond do
      # The payment behind a sent credential may already be settled; paying the
      # fresh challenge would pay twice (mppx mcp/client/McpClient.ts).
      MCPTransport.credential?(request) and MCPTransport.invalid_challenge?(response) ->
        {:ok, response}

      payments_made > 0 and payments_made < @max_payment_attempts and MCPTransport.payment_expired?(response) ->
        resend_only(client, request, response, send_fun)

      payments_made < @max_payment_attempts and payable?(response, payments_made) ->
        pay_and_continue(client, request, response, send_fun, hook, payments_made)

      true ->
        {:ok, response}
    end
  end

  defp resend_only(client, request, response, send_fun) do
    provider = Spend.selection_provider(client.spend, client.provider)

    with true <- MCPTransport.payment_required?(response) or MCPTransport.rechallenge?(response),
         {:ok, credential} <- MCPTransport.get_credential(request),
         nil <- PaymentOutcomeUnknownError.from_broadcast_credential(credential, response),
         {:ok, challenges} <- MCPTransport.get_challenges(response),
         {:ok, challenge} <- Transport.select_challenge(challenges, provider, selection: client.selection),
         true <- Map.delete(credential.challenge, :description) == Map.delete(challenge, :description) do
      case sent(request, send_fun) do
        {:ok, next} -> {:ok, next}
        {:failed, cause} -> {:error, PaymentOutcomeUnknownError.new(provider, credential, cause: cause)}
      end
    else
      %PaymentOutcomeUnknownError{} = error -> {:error, error}
      _other -> {:ok, response}
    end
  end

  defp payable?(response, 0) do
    MCPTransport.payment_required?(response) or MCPTransport.rechallenge?(response)
  end

  defp payable?(response, _payments_made), do: MCPTransport.rechallenge?(response)

  defp pay_and_continue(client, request, response, send_fun, hook, payments_made) do
    provider = Spend.selection_provider(client.spend, client.provider)

    with :ok <- check_https(client),
         :ok <- check_broadcast_credential(request, response, payments_made),
         {:ok, challenges} <- MCPTransport.get_challenges(response),
         {:ok, challenge} <- select_challenge(challenges, provider, client.selection),
         {:ok, _requirement} <- Spend.check(client.spend, challenge),
         :ok <- Transport.approve(challenge, hook),
         {:ok, credential} <- Spend.pay(client.spend, client.provider, challenge, %{request_url: nil}) do
      paid = MCPTransport.set_credential(request, credential)

      case sent(paid, send_fun) do
        {:ok, next} -> handle_response(client, paid, next, send_fun, hook, payments_made + 1)
        {:failed, cause} -> {:error, PaymentOutcomeUnknownError.new(provider, credential, cause: cause)}
      end
    end
  end

  defp select_challenge(challenges, provider, selection) do
    with {:error, :no_supported_challenge = reason} <- SelectionPolicy.select(challenges, provider, selection) do
      {:error, {reason, SelectionPolicy.no_supported_challenge_message(challenges, provider)}}
    end
  end

  # Refused before a challenge is selected, so nothing is signed or paid
  # (refs/mppx/src/mcp/client/McpClient.ts `assertTransport`,
  # refs/mpp-rs/src/mcp/client.rs `https_refusal`).
  defp check_https(%__MODULE__{require_https: true, url: :local}), do: :ok
  defp check_https(%__MODULE__{require_https: true, url: url}), do: MPP.HTTPS.check_url(url)
  defp check_https(%__MODULE__{}), do: :ok

  defp url_from_opts!(opts, require_https) do
    case Keyword.get(opts, :url) do
      nil when require_https ->
        raise ArgumentError,
              "MPP.Client.MCP.new/1 :require_https needs :url, the endpoint send_fun sends to " <>
                "(or :local for a stdio or in-process transport)"

      :local ->
        :local

      url when is_nil(url) or is_binary(url) or is_struct(url, URI) ->
        url

      other ->
        raise ArgumentError, "MPP.Client.MCP.new/1 :url must be a string, a URI or :local, got: #{inspect(other)}"
    end
  end

  defp check_broadcast_credential(request, response, payments_made) do
    with {:ok, credential} <- MCPTransport.get_credential(request),
         %PaymentOutcomeUnknownError{} = error <-
           PaymentOutcomeUnknownError.from_broadcast_credential(credential, response) do
      {:error, error}
    else
      {:error, _reason} -> attached_credential_fallback(request, response, payments_made)
      _other -> :ok
    end
  end

  defp attached_credential_fallback(request, response, 0) do
    if MCPTransport.credential?(request), do: {:ok, response}, else: :ok
  end

  defp attached_credential_fallback(_request, _response, _payments_made), do: :ok

  # A struct is a transport's own response or error, never a JSON-RPC response.
  defp sent(paid, send_fun) do
    case send_fun.(paid) do
      next when is_map(next) and not is_struct(next) -> {:ok, next}
      other -> {:failed, other}
    end
  rescue
    # Any failure of the send leaves the payment outcome open; it is reported, not raised.
    # reach:disable-next-line bare_rescue
    error -> {:failed, error}
  catch
    kind, value -> {:failed, {kind, value}}
  end

  defp approval_for_call(client, opts) do
    if Keyword.has_key?(opts, :on_payment_required) do
      approval_from_opts(opts, :call)
    else
      client.on_payment_required
    end
  end

  defp approval_from_opts(opts, context) do
    case Keyword.get(opts, :on_payment_required) do
      nil ->
        nil

      fun when is_function(fun, 1) ->
        fun

      other ->
        where = if context == :new, do: "new/1", else: "call/4"

        raise ArgumentError,
              "MPP.Client.MCP.#{where} :on_payment_required must be an arity-1 function or nil, got: #{inspect(other)}"
    end
  end

  defp normalize_provider!(%MultiProvider{} = multi), do: multi

  defp normalize_provider!({module, config}) when is_atom(module) and is_map(config) do
    MultiProvider.new([{module, config}])
  end

  defp normalize_provider!(module) when is_atom(module) and not is_nil(module) do
    MultiProvider.new([{module, %{}}])
  end

  defp normalize_provider!(_other) do
    raise ArgumentError,
          "MPP.Client.MCP.new/1 requires :provider (MultiProvider, {module, config}, or module)"
  end

  defp selection_from_opts(opts) do
    case Keyword.get(opts, :selection) do
      nil ->
        case Keyword.get(opts, :accept_payment, []) do
          [] -> SelectionPolicy.default()
          entries when is_list(entries) -> {:accept_payment, entries}
        end

      :server_order ->
        :server_order

      {:accept_payment, entries} = policy when is_list(entries) ->
        policy

      fun when is_function(fun, 1) ->
        fun

      other ->
        raise ArgumentError, "MPP.Client.MCP.new/1 :selection is invalid, got: #{inspect(other)}"
    end
  end
end
