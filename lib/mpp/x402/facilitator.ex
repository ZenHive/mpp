defmodule MPP.X402.Facilitator do
  @moduledoc """
  Configurable x402 facilitator client (`GET /supported`, `POST /verify` and `POST /settle`).

  A facilitator is either an HTTP base URL or an in-process map of functions.
  Requests disable retries so observed error bodies are not swallowed.
  """

  alias MPP.X402.Headers

  @type t :: %{
          optional(:supported) => (-> {:ok, map()} | {:error, term()}),
          verify: (map(), map() -> {:ok, map()} | {:error, term()}),
          settle: (map(), map() -> {:ok, map()} | {:error, term()})
        }

  @doc "Resolve a URL, function map, or existing client into a facilitator client."
  @spec resolve(String.t() | t(), keyword()) :: t()
  def resolve(facilitator, opts \\ [])

  def resolve(%{verify: verify, settle: settle} = facilitator, _opts)
      when is_function(verify, 2) and is_function(settle, 2) do
    facilitator
  end

  def resolve(url, opts) when is_binary(url) and url != "" do
    http(url, opts)
  end

  def resolve(_other, _opts) do
    raise ArgumentError, "x402 facilitator must be a URL or %{verify: fun, settle: fun}"
  end

  @doc """
  Build an HTTP client. Pass shared headers in `:req_options` and endpoint
  headers in `:headers`, e.g. `headers: [verify: [{"authorization", token}]]`.
  Only the atom keys `:verify`, `:settle` and `:supported` are accepted.
  A zero-arity function can supply fresh headers for each request.
  Endpoint authorization overrides shared Req auth.
  """
  @spec http(String.t(), keyword()) :: t()
  def http(url, opts \\ []) when is_binary(url) do
    base = String.trim_trailing(url, "/")
    options = Keyword.get(opts, :req_options, [])
    headers = Keyword.get(opts, :headers, [])
    headers = if is_function(headers, 0), do: headers, else: endpoint_headers!(headers)

    %{
      verify: fn payload, requirements -> request(base, :verify, options, headers, envelope(payload, requirements)) end,
      settle: fn payload, requirements -> request(base, :settle, options, headers, envelope(payload, requirements)) end,
      supported: fn -> request(base, :supported, options, headers, []) end
    }
  end

  @doc "Read GET /supported and validate the advertised payment kinds."
  @spec supported(t()) :: {:ok, map()} | {:error, term()}
  def supported(%{supported: fetch}) when is_function(fetch, 0) do
    case fetch.() do
      {:ok, %{"kinds" => kinds} = body} when is_list(kinds) ->
        if Enum.all?(kinds, &valid_kind?/1) and strings?(Map.get(body, "extensions", [])) and
             signers?(Map.get(body, "signers", %{})) do
          {:ok, body}
        else
          {:error, :invalid_supported_response}
        end

      {:error, _} = error ->
        error

      _ ->
        {:error, :invalid_supported_response}
    end
  end

  def supported(_client), do: {:error, :unsupported}

  defp valid_kind?(%{"network" => network, "scheme" => scheme, "x402Version" => version} = kind) do
    is_binary(network) and network != "" and is_binary(scheme) and scheme != "" and
      is_number(version) and is_map(Map.get(kind, "extra", %{}))
  end

  defp valid_kind?(_), do: false

  defp strings?(values), do: is_list(values) and Enum.all?(values, &is_binary/1)
  defp signers?(map), do: is_map(map) and Enum.all?(map, fn {k, v} -> is_binary(k) and strings?(v) end)

  @doc "Resolve the unique v2 kind's extra.payTo as a checksummed EVM recipient."
  @spec pay_to(t() | String.t(), String.t(), String.t()) :: {:ok, String.t()} | {:error, term()}
  def pay_to(facilitator, network, scheme \\ "exact") do
    with {:ok, %{"kinds" => kinds}} <- supported(resolve(facilitator)) do
      case Enum.filter(kinds, &(&1["x402Version"] == 2 and &1["scheme"] == scheme and &1["network"] == network)) do
        [%{"extra" => %{"payTo" => "0x" <> <<_::binary-size(40)>> = address}}] -> Onchain.Address.checksum(address)
        [_, _ | _] -> {:error, :ambiguous_pay_to}
        _ -> {:error, :missing_pay_to}
      end
    end
  end

  @doc "Verify a payment payload against requirements."
  @spec verify(t(), map(), map()) :: {:ok, map()} | {:error, term()}
  def verify(%{verify: verify}, payload, requirements) when is_function(verify, 2) do
    with {:ok, body} <- verify.(payload, requirements) do
      Headers.parse_verify_response(body)
    end
  end

  @doc "Settle a verified payment payload."
  @spec settle(t(), map(), map()) :: {:ok, map()} | {:error, term()}
  def settle(%{settle: settle}, payload, requirements) when is_function(settle, 2) do
    with {:ok, body} <- settle.(payload, requirements) do
      Headers.parse_settle_response(body)
    end
  end

  defp envelope(payload, requirements) do
    [json: %{"x402Version" => 2, "paymentPayload" => payload, "paymentRequirements" => requirements}]
  end

  defp request(base, action, options, headers, body) do
    method = if action == :supported, do: :get, else: :post
    headers = path_headers(headers, action)

    options =
      if Enum.any?(headers, fn {name, _} -> String.downcase(to_string(name), :ascii) == "authorization" end),
        do: Keyword.delete(options, :auth),
        else: options

    request = Req.new(Keyword.put_new(options, :retry, false))
    opts = [method: method, url: "#{base}/#{action}", headers: headers] ++ body

    case Req.request(request, opts) do
      {:ok, %{status: status, body: response}} when status in 200..299 and is_map(response) ->
        {:ok, response}

      {:ok, %{status: status, body: body}} ->
        {:error, {:facilitator_http, status, body}}

      {:error, reason} ->
        {:error, {:facilitator_request, reason}}
    end
  end

  defp path_headers(fun, action) when is_function(fun, 0), do: Map.get(endpoint_headers!(fun.()), action, [])
  defp path_headers(headers, action), do: Map.get(headers, action, [])

  defp endpoint_headers!(headers) do
    if (is_list(headers) or is_map(headers)) and
         Enum.all?(headers, fn
           {key, value} when key in [:verify, :settle, :supported] -> is_map(value) or is_list(value)
           _ -> false
         end) do
      Map.new(headers)
    else
      raise ArgumentError, "x402 :headers must map only :verify, :settle or :supported to header collections"
    end
  end
end
