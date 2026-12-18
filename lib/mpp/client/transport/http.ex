defmodule MPP.Client.Transport.HTTP do
  @moduledoc """
  HTTP implementation of `MPP.Client.Transport` over `Req`.

  Operates on `Req.Response` / `Req.Request` structs — this module does not
  construct Req clients itself. Automatic 402 pay-and-retry lives in
  `MPP.Client.Req`; this transport only detects, parses, and attaches.

  ## Cross-origin redirects

  This transport is passive: `set_credential/2` attaches whatever credential
  the caller supplies. A payment credential must never be created or attached
  after a redirect changed the request origin (scheme/host/port). `Req` follows
  redirects by default, so callers that drive this transport themselves must
  refuse that path — the same guard as mpp-rs `HttpError::CrossOriginRedirect`
  (`refs/mpp-rs/src/client/fetch.rs:256-272`, #379). `MPP.Client.Req.attach/2`
  enforces this; this module documents the contract for hand-rolled transports.
  The same callers must not pay for a non-GET/HEAD request after any
  redirect, including one back to the same URL: `Req` rewrites a redirected POST (301/302) or any
  non-GET/HEAD (303) to a bodyless GET (`refs/mpp-rs/src/client/flow.rs`).
  A caller that attaches a credential with `set_credential/2` must also disable
  redirects on that request; `MPP.Client.Req` does this only for its own paid
  retry.

  ## Wire format

    * Payment-required response: HTTP status `402`
    * Challenges: one or more `WWW-Authenticate` headers carrying the `Payment`
      scheme. Multiple challenges may appear as repeated header values or as a
      single comma-separated header value; both forms are handled.
    * Credential attachment: `Authorization: Payment <base64url-json>` by default,
      or `Payment-Authorization` when the selected challenge advertised `header`.
      Produced via `MPP.Headers.format_credential/1`.
    * Sponsor-capacity responses remain payable 402 challenges. Call
      `retry_after/1` to consume their delta-seconds backoff signal; retry policy
      remains with the caller.
    * Optional `Accept-Payment` advertisement via `set_accept_payment/2` or
      `set_accept_payment_from_providers/3` (gated by `MPP.Client.AcceptPolicy`).
  """

  use MPP.Client.Transport
  use Descripex, namespace: "/client"

  alias MPP.AcceptPayment
  alias MPP.Challenge
  alias MPP.Client.AcceptPolicy
  alias MPP.Client.PaymentOutcomeUnknownError
  alias MPP.Client.Transport
  alias MPP.Credential
  alias MPP.Headers
  alias MPP.Mcp
  alias MPP.X402
  alias MPP.X402.Headers, as: X402Headers

  @payment_expired_type MPP.Errors.new(:payment_expired, "").type
  @invalid_challenge_type MPP.Errors.new(:invalid_challenge, "").type

  api(:payment_required?, "Return true if the HTTP response is a 402 Payment Required.",
    params: [
      response: [kind: :value, description: "Req.Response struct"]
    ],
    returns: %{type: :boolean, description: "true if status is 402"}
  )

  @impl Transport
  @spec payment_required?(Req.Response.t()) :: boolean()
  def payment_required?(%Req.Response{status: 402}), do: true

  @spec payment_required?(Req.Response.t()) :: false
  def payment_required?(%Req.Response{}), do: false

  api(
    :invalid_challenge?,
    "Return true if the response is a problem document of type `invalid-challenge`.",
    params: [
      response: [kind: :value, description: "Req.Response struct"]
    ],
    returns: %{type: :boolean, description: "true when the body is an RFC 9457 problem of type invalid-challenge"}
  )

  @doc """
  Whether the response body is an `invalid-challenge` problem document.

  A server answers a credential whose payment was already used this way, so a
  client that sent a credential must not pay the fresh challenge beside it
  (mppx `client/internal/Fetch.ts` `isInvalidChallengeResponse`).
  """
  @spec invalid_challenge?(Req.Response.t()) :: boolean()
  def invalid_challenge?(response), do: payment_problem(response) == :invalid_challenge

  @doc false
  @spec payment_problem(Req.Response.t()) :: :invalid_challenge | :payment_expired | :other | :unclassified
  def payment_problem(%Req.Response{body: body} = response) do
    case problem_json?(response) && problem_type(body) do
      @payment_expired_type -> :payment_expired
      @invalid_challenge_type -> :invalid_challenge
      type when is_binary(type) and type != "" -> :other
      _ -> :unclassified
    end
  end

  defp problem_json?(response) do
    response
    |> Req.Response.get_header("content-type")
    |> Enum.any?(fn value ->
      value |> String.split(";", parts: 2) |> hd() |> String.trim() |> String.downcase() == "application/problem+json"
    end)
  end

  # Req hands the body over decoded (string or atom keys) or raw, by its options.
  defp problem_type(%{"type" => type}), do: type
  defp problem_type(%{type: type}), do: type

  defp problem_type(body) when is_binary(body) do
    case Jason.decode(body) do
      {:ok, %{"type" => type}} -> type
      _other -> nil
    end
  end

  defp problem_type(_body), do: nil

  api(:credential?, "Return true if the request already carries a payment credential.",
    params: [
      request: [kind: :value, description: "Req.Request struct"]
    ],
    returns: %{
      type: :boolean,
      description:
        "true when `Authorization` holds a `Payment` credential, or `Payment-Authorization` or `PAYMENT-SIGNATURE` is set"
    }
  )

  @spec credential?(Req.Request.t()) :: boolean()
  def credential?(%Req.Request{} = request) do
    payment_scheme?(request) or header_set?(request, Challenge.payment_authorization_header()) or
      header_set?(request, "payment-signature")
  end

  @doc false
  @spec attached_payment(Req.Request.t(), Req.Response.t()) ::
          Credential.t() | PaymentOutcomeUnknownError.t() | :unreadable | :present | nil
  def attached_payment(request, response) do
    receipt = response.status == 402 and Req.Response.get_header(response, "payment-receipt") != []
    headers = Req.Request.get_header(request, "payment-authorization") ++ Req.Request.get_header(request, "authorization")

    headers
    |> Stream.flat_map(&Headers.attached_payment_credentials/1)
    |> Stream.concat([request])
    |> Stream.map(&decode_candidate/1)
    |> Enum.reduce_while(nil, fn
      {:ok, %{challenge: %{intent: "charge"}} = credential}, _status when receipt ->
        {:halt, credential}

      {:ok, credential}, status ->
        case PaymentOutcomeUnknownError.from_broadcast_credential(credential, response) do
          nil -> {:cont, status || :present}
          error -> {:halt, error}
        end

      {:error, _reason}, _status ->
        {:cont, :unreadable}

      nil, status ->
        {:cont, status}
    end) || if(credential?(request), do: :present)
  end

  defp decode_candidate(%Req.Request{} = request), do: attached_mcp_payment(request)
  defp decode_candidate(:unreadable), do: {:error, :unreadable}
  defp decode_candidate(candidate), do: Headers.parse_attached_credential(candidate)

  defp attached_mcp_payment(%{body: nil}), do: nil

  defp attached_mcp_payment(%{body: body}) when is_binary(body) or is_list(body) do
    case decode_body(IO.iodata_to_binary(body)) do
      {:ok, %{"jsonrpc" => "2.0", "params" => %{"_meta" => %{} = meta}}} ->
        case meta[Mcp.credential_meta_key()] do
          nil -> nil
          value -> Mcp.decode_attached_credential(value)
        end

      _other ->
        nil
    end
  end

  defp attached_mcp_payment(request) do
    accept = request |> Req.Request.get_header("accept") |> Enum.join(",") |> String.downcase(:ascii)

    if Req.Request.get_header(request, "mcp-method") != [] or
         (String.contains?(accept, "application/json") and String.contains?(accept, "text/event-stream")),
       do: {:error, :unreadable}
  end

  defp decode_body(body) do
    case Jason.decode(body) do
      {:error, _reason} = error ->
        if String.starts_with?(String.trim_leading(body), "{") and not String.valid?(body),
          do: Jason.decode(String.replace_invalid(body)),
          else: error

      result ->
        result
    end
  end

  defp payment_scheme?(request) do
    request |> Req.Request.get_header("authorization") |> Enum.any?(&(Headers.attached_payment_credentials(&1) != []))
  end

  defp header_set?(request, name) do
    request |> Req.Request.get_header(String.downcase(name)) |> Enum.any?(&(String.trim(&1) != ""))
  end

  api(:retry_after, "Read a Retry-After delta-seconds value from an HTTP response.",
    params: [response: [kind: :value, description: "Req.Response struct"]],
    returns: %{type: :tagged_tuple, description: "`{:ok, seconds}` or `:error`"}
  )

  @doc "Read a positive `Retry-After` delta-seconds header from a response."
  @spec retry_after(Req.Response.t()) :: {:ok, pos_integer()} | :error
  def retry_after(%Req.Response{} = response) do
    case Req.Response.get_header(response, "retry-after") do
      [value] -> parse_retry_after(value)
      _values -> :error
    end
  end

  defp parse_retry_after(value) when is_binary(value) do
    case Integer.parse(String.trim(value)) do
      {seconds, ""} when seconds > 0 -> {:ok, seconds}
      _other -> :error
    end
  end

  api(:get_challenges, "Parse the Payment challenges from a 402 response's WWW-Authenticate headers.",
    params: [
      response: [kind: :value, description: "Req.Response struct"]
    ],
    returns: %{
      type: :tagged_tuple,
      description: "`{:ok, [challenge]}` on success, `{:error, reason}` otherwise"
    },
    errors: [
      :no_payment_challenges,
      :missing_www_authenticate,
      :invalid_scheme,
      :missing_required_params,
      :duplicate_param,
      :invalid_auth_params,
      :invalid_expires
    ]
  )

  @impl Transport
  @spec get_challenges(Req.Response.t()) :: {:ok, [Challenge.t()]} | {:error, term()}
  def get_challenges(%Req.Response{} = response), do: get_challenges(response, nil)

  @doc """
  Parse native Payment challenges and x402 `PAYMENT-REQUIRED` offers together.

  `request_url` is accepted for existing callers and is not compared to an
  x402 `resource.url`. `MPP.X402.challenges_from_header/1` no longer takes a
  request URL (mppx #908): exact equality dropped payable offers when query
  strings, redirects, proxies, or port rewriting made the URLs differ.
  `MPP.X402.Plug` still binds the paid resource.
  """
  @spec get_challenges(Req.Response.t(), String.t() | nil) :: {:ok, [Challenge.t()]} | {:error, term()}
  def get_challenges(%Req.Response{} = response, _request_url) do
    merge_challenges(native_challenges(response), x402_challenges(response))
  end

  defp native_challenges(response) do
    case Req.Response.get_header(response, "www-authenticate") do
      [] ->
        {:error, :missing_www_authenticate}

      values ->
        # Mint stores raw field bytes. Decode them as Latin-1 for mpp-rs #489
        # compatibility, not as an RFC 9110 charset requirement (see §5.5).
        # A Latin-1 0xE9 is "é". ASCII is unchanged (mpp-rs #489). Decode here, before parse — callers that
        # already hold an Elixir string must not be re-decoded.
        values
        |> Enum.map_join(", ", &decode_latin1/1)
        |> Headers.parse_challenges()
    end
  end

  defp decode_latin1(value) when is_binary(value) do
    case :unicode.characters_to_binary(value, :latin1, :utf8) do
      utf8 when is_binary(utf8) -> utf8
    end
  end

  defp x402_challenges(response) do
    case Req.Response.get_header(response, "payment-required") do
      [] -> {:ok, []}
      [header | _rest] -> parse_x402_offers(header)
    end
  end

  defp parse_x402_offers(header) do
    case X402.challenges_from_header(header) do
      {:ok, challenges} -> {:ok, challenges}
      {:error, _reason} -> {:ok, []}
    end
  end

  defp merge_challenges({:ok, native}, {:ok, x402}), do: nonempty(native ++ x402)
  defp merge_challenges({:error, :missing_www_authenticate}, {:ok, []}), do: {:error, :missing_www_authenticate}
  defp merge_challenges({:error, :missing_www_authenticate}, {:ok, x402}), do: nonempty(x402)
  defp merge_challenges({:error, :no_payment_challenges}, {:ok, x402}), do: nonempty(x402)
  defp merge_challenges({:error, _reason}, {:ok, x402}) when x402 != [], do: {:ok, x402}
  defp merge_challenges({:error, reason}, _x402), do: {:error, reason}

  defp nonempty([]), do: {:error, :no_payment_challenges}
  defp nonempty(challenges), do: {:ok, challenges}

  api(:set_credential, "Attach a credential to a Req.Request on the challenge's advertised field.",
    params: [
      request: [kind: :value, description: "Req.Request struct"],
      credential: [kind: :value, description: "MPP.Credential struct"]
    ],
    returns: %{
      type: :struct,
      description: "Req.Request with the credential header set (`Authorization` or `Payment-Authorization`)"
    }
  )

  @impl Transport
  @spec set_credential(Req.Request.t(), Credential.t()) :: Req.Request.t()
  def set_credential(%Req.Request{} = request, %Credential{} = credential) do
    if X402.synthetic?(credential.challenge) do
      put_x402_signature(request, credential)
    else
      header_name = credential.challenge |> Challenge.credential_header() |> String.downcase(:ascii)
      value = Headers.format_credential(credential)

      request
      |> clear_stale_payment_headers(header_name)
      |> Req.Request.put_header(header_name, value)
    end
  end

  defp put_x402_signature(request, credential) do
    case X402Headers.encode_payment_signature(credential.payload) do
      {:ok, header} ->
        request
        |> Req.Request.delete_header("payment-signature")
        |> Req.Request.put_header("payment-signature", header)

      {:error, reason} ->
        raise ArgumentError, "invalid x402 PAYMENT-SIGNATURE payload: #{inspect(reason)}"
    end
  end

  # Never erase ordinary application credentials from Authorization. A stale
  # `Payment` scheme on Authorization is cleared when attaching to
  # Payment-Authorization (mppx `setCredentialHeader`). The unused alternate
  # field is always dropped so a retry cannot present credentials in both.
  defp clear_stale_payment_headers(request, "payment-authorization") do
    request
    |> delete_payment_scheme("authorization")
    |> Req.Request.delete_header("payment-authorization")
  end

  defp clear_stale_payment_headers(request, _authorization) do
    Req.Request.delete_header(request, "payment-authorization")
  end

  defp delete_payment_scheme(request, name) do
    values = Req.Request.get_header(request, name)

    case values |> Enum.map(&Headers.without_payment_credentials/1) |> Enum.reject(&is_nil/1) do
      ^values -> request
      [] -> Req.Request.delete_header(request, name)
      kept -> Req.merge(request, headers: [{name, kept}])
    end
  end

  api(
    :set_accept_payment,
    "Attach an `Accept-Payment` header built from preference entries.",
    params: [
      request: [kind: :value, description: "Req.Request struct"],
      entries: [
        kind: :value,
        description: "List of `{method, intent, q}` tuples advertising client capabilities"
      ]
    ],
    returns: %{type: :struct, description: "Req.Request with Accept-Payment header set"}
  )

  @doc """
  Attach an `Accept-Payment` header from preference entries.

  Does not overwrite an existing `Accept-Payment` header on the request.
  """
  @spec set_accept_payment(Req.Request.t(), [AcceptPayment.entry() | map()]) ::
          Req.Request.t()
  def set_accept_payment(%Req.Request{} = request, entries) when is_list(entries) do
    if entries == [] or has_accept_payment_header?(request) do
      request
    else
      Req.Request.put_header(request, "accept-payment", AcceptPayment.format(entries))
    end
  end

  api(
    :set_accept_payment_from_providers,
    "Attach `Accept-Payment` from supported `(method, intent)` pairs when policy allows.",
    params: [
      request: [kind: :value, description: "Req.Request struct"],
      providers: [
        kind: :value,
        description: "List of `{method, intent}` tuples the client can pay with"
      ],
      policy: [
        kind: :value,
        description: "MPP.Client.AcceptPolicy gate (defaults to `:always`)"
      ]
    ],
    returns: %{type: :struct, description: "Req.Request, unchanged when policy blocks injection"}
  )

  @doc """
  Attach `Accept-Payment` from a list of supported `{method, intent}` pairs.

  Respects `MPP.Client.AcceptPolicy` — when `allows?/2` is false the request is
  returned unchanged. Caller-set `Accept-Payment` headers are never overwritten.
  """
  @spec set_accept_payment_from_providers(
          Req.Request.t(),
          [{String.t(), String.t()}],
          AcceptPolicy.t()
        ) :: Req.Request.t()
  def set_accept_payment_from_providers(%Req.Request{} = request, providers, policy \\ :always) when is_list(providers) do
    url = request_url(request)

    if providers == [] or has_accept_payment_header?(request) or not AcceptPolicy.allows?(policy, url) do
      request
    else
      entries = Enum.map(providers, fn {method, intent} -> {method, intent, 1.0} end)
      set_accept_payment(request, entries)
    end
  end

  defp has_accept_payment_header?(request) do
    Req.Request.get_header(request, "accept-payment") != []
  end

  defp request_url(%Req.Request{url: %URI{} = uri}), do: URI.to_string(uri)
  defp request_url(%Req.Request{url: url}) when is_binary(url), do: url
  defp request_url(%Req.Request{}), do: ""
end
