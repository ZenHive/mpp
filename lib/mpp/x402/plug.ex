defmodule MPP.X402.Plug do
  @moduledoc """
  Server-side x402 v2 exact settlement through a configurable facilitator.

  Verifies `PAYMENT-SIGNATURE`, binds route and body, claims the authorization
  nonce, settles, and attaches `PAYMENT-RESPONSE`. Coexists with native
  Payment-auth on the same `MPP.Plug` endpoint. The route's optional
  `:resource_check` runs after local binding checks and before the nonce
  claim or either facilitator call.

  Successful settlement assigns an `MPP.PaymentSuccessContext` to
  `conn.assigns.mpp_payment`. Its `requirements` are the matched server offer,
  `settlement` equals `conn.assigns.x402_settlement`, and `receipt.reference`
  is the transaction. The native `:mpp_receipt` assign remains absent.

  The facilitator always receives the server-configured requirements that the
  echoed `accepted` matched (including `extra`), never the client's copy —
  `refs/mppx/src/x402/server/EvmCharge.ts` `facilitatorPayment`. A
  route-bound credential (`extensions.mppx.info.nonce`) must echo the
  advertised `:extensions` (schema and info, minus the client nonce salt)
  before its nonce is recomputed — mppx `containsExtensions`.

  ## Route binding

  Every challenge advertises an `extensions.mppx` route binding derived from
  the route itself (mppx `routeExtensions`,
  `refs/mppx/src/x402/server/EvmCharge.ts:414-433`): `info.method` is the
  request method, `info.digest` the route digest and `info.opaque` the route
  opaque value. The digest and opaque come from the `MPP.Plug` route
  (`:digest` / `:opaque`) or from the nested `:x402` options; a value set in
  both places must agree. The route's `:scope` is advertised as
  `info._mppx_scope` and is part of its `info.opaque`. Caller-supplied `:extensions` are advertised
  alongside, and their other `mppx.info` keys are kept; the route-derived keys
  take precedence. A route-bound credential must echo this binding before its
  nonce is recomputed over it (`EvmCharge.ts:173-218`), so a credential signed
  for one route scope does not match another.

  A route is *scoped* when the derived `mppx.info` carries `digest`, `opaque`
  or `_mppx_scope` (`routeRequiresBinding`, `EvmCharge.ts:158-162`).
  `info.method` alone does not scope a route. `:route_binding` decides how a
  scoped route treats a credential without `extensions.mppx.info.nonce`
  (`EvmCharge.ts:168-198`):

    * `:required` (default) — rejected with `route_binding_required`. Only
      clients implementing the mppx route binding can pay a scoped route.
    * `:resource` — accepted on a route without a digest when the credential
      echoes `resource.url` and `accepted`. The EIP-3009 signature leaves
      `resource` unsigned.

  Unscoped routes accept plain x402 exact payloads in either mode; an echoed
  `resource.url` must still match. Route-bound credentials are always checked
  in full (resource, extensions, recomputed nonce).

  ## Body digest

  A digest challenge requires the route-bound `extensions.mppx` in both
  binding modes. With `digest: true`, `MPP.Plug` hashes the raw request body
  for each challenge and omits the digest on a bodiless request. A static
  digest is checked against the raw bytes, including the empty byte string
  on a bodiless request. When a parser runs before the payment plug,
  configure `MPP.BodyReader` to preserve the bytes for verification.
  """

  alias MPP.BodyDigest
  alias MPP.BodyReader
  alias MPP.Errors
  alias MPP.Methods.Shared
  alias MPP.PaymentSuccessContext
  alias MPP.Receipt
  alias MPP.Tempo.ConCacheStore
  alias MPP.X402
  alias MPP.X402.Facilitator
  alias MPP.X402.Headers
  alias MPP.X402.Nonce
  alias MPP.X402.Replay
  alias Onchain.Address
  alias Plug.Conn

  require Logger

  @support_timeout 5_000
  @support_ttl 60_000
  @route_scope_keys ["digest", "opaque", "_mppx_scope"]
  @mppx_binding_schema %{
    "additionalProperties" => false,
    "properties" => %{
      "_mppx_scope" => %{"type" => "string"},
      "digest" => %{"type" => "string"},
      "method" => %{"type" => "string"},
      "nonce" => %{"type" => "string"},
      "opaque" => %{"type" => "string"}
    },
    "required" => ["method"],
    "type" => "object"
  }

  @type t :: %__MODULE__{
          facilitator: Facilitator.t(),
          accepts: [map()],
          resource: map() | nil,
          extensions: map() | nil,
          route_binding: :resource | :required,
          digest: String.t() | true | nil,
          opaque: String.t() | nil,
          scope: String.t() | nil
        }

  @enforce_keys [:facilitator, :accepts]
  defstruct [
    :facilitator,
    :accepts,
    resource: nil,
    extensions: nil,
    route_binding: :required,
    digest: nil,
    opaque: nil,
    scope: nil
  ]

  @doc """
  Build x402 plug options from `MPP.Plug` `:x402` config.

  `route` carries the enclosing route's `:digest`, `:opaque` and `:scope`; they
  scope the x402 binding together with any nested `:digest` / `:opaque`.
  """
  @spec configure(nil | false | keyword() | map(), keyword()) :: t() | nil
  def configure(opts, route \\ [])
  def configure(nil, _route), do: nil
  def configure(false, _route), do: nil

  def configure(opts, route) when is_list(opts), do: configure(Map.new(opts), route)

  def configure(%{} = opts, route) do
    digest = route_scope!(:digest, Map.get(opts, :digest), Keyword.get(route, :digest)) || nil

    %__MODULE__{
      facilitator: Facilitator.resolve(Map.get(opts, :facilitator)),
      accepts: normalize_accepts(opts),
      resource: Map.get(opts, :resource),
      extensions: configured_extensions(Map.get(opts, :extensions), digest),
      route_binding: configure_binding(opts),
      digest: digest,
      opaque: route_scope!(:opaque, Map.get(opts, :opaque), Keyword.get(route, :opaque)),
      scope: Keyword.get(route, :scope)
    }
  end

  # A per-request digest owns this member, including its absence on a bodiless request.
  defp configured_extensions(%{"mppx" => %{"info" => %{"digest" => _}}} = extensions, true) do
    {_digest, extensions} = pop_in(extensions, ["mppx", "info", "digest"])
    extensions
  end

  defp configured_extensions(extensions, _digest), do: extensions

  @doc "Settle a presented `PAYMENT-SIGNATURE` if the resource is available."
  @spec maybe_settle(Conn.t(), t() | nil, term()) :: :continue | {:ok, Conn.t()} | {:error, Errors.t()}
  @spec maybe_settle(Conn.t(), t() | nil, term(), MPP.Plug.resource_check() | nil) ::
          :continue | {:ok, Conn.t()} | {:error, Errors.t()} | {:resource_unavailable, :not_found | :gone}
  def maybe_settle(conn, x402, store, resource_check \\ nil)
  def maybe_settle(_conn, nil, _store, _resource_check), do: :continue

  def maybe_settle(%Conn{} = conn, %__MODULE__{} = x402, store, resource_check) do
    case Conn.get_req_header(conn, "payment-signature") do
      [] -> :continue
      [header | _rest] -> settle_header(conn, x402, store, header, resource_check)
    end
  end

  @doc "Attach `PAYMENT-REQUIRED` to a 402 response when x402 is configured."
  @spec put_challenge(Conn.t(), t() | nil) :: Conn.t()
  def put_challenge(%Conn{} = conn, nil), do: conn

  def put_challenge(%Conn{} = conn, %__MODULE__{} = x402) do
    with {:ok, binding, conn} <- request_binding(conn, x402),
         [_ | _] = accepts <- supported_accepts(x402),
         envelope = payment_required_envelope(conn, %{x402 | accepts: accepts}, binding),
         {:ok, header} <- Headers.encode_payment_required(envelope) do
      Conn.put_resp_header(conn, "payment-required", header)
    else
      [] -> Conn.delete_resp_header(conn, "payment-required")
      {:error, _reason} -> Conn.delete_resp_header(conn, "payment-required")
    end
  end

  # Share one snapshot across routes without retaining credentials in cache keys.
  defp supported_accepts(%{facilitator: %{supported: fetch}, accepts: accepts}) when is_function(fetch, 0) do
    config = :erlang.term_to_binary(support_identity(fetch), [:deterministic])
    key = "x402:supported:" <> Base.encode16(:crypto.hash(:sha256, config))
    now = System.monotonic_time(:millisecond)

    case ConCacheStore.get(key) do
      {:ok, {expires, networks}} when expires > now ->
        filter_accepts(accepts, networks)

      _ ->
        # Recheck under the lock so simultaneous offers share the same request.
        {:ok, offered} =
          ConCacheStore.update(
            key,
            fn
              {expires, networks} when expires > now ->
                {:noop, filter_accepts(accepts, networks)}

              _ ->
                networks = check_support(fetch, now + @support_timeout)
                offered = filter_accepts(accepts, networks)

                if offered == [] do
                  Logger.warning(fn ->
                    missing = Enum.map_join(accepts, ", ", & &1["network"])
                    "MPP x402 withholding PAYMENT-REQUIRED: facilitator omitted exact v2 on #{missing}"
                  end)
                end

                {:put, {System.monotonic_time(:millisecond) + @support_ttl, networks}, offered}
            end,
            []
          )

        offered
    end
  catch
    :exit, {:timeout, {GenServer, :call, _}} ->
      Logger.warning("MPP x402 facilitator support cache timed out, keeping offers")
      accepts
  end

  defp supported_accepts(%{accepts: accepts}), do: accepts

  # Before OTP 27 even nested closures serialize their creator PID. Keep the
  # function identity and captured configuration, independent of request processes.
  defp support_identity(fun) when is_function(fun) do
    info = fun |> :erlang.fun_info() |> Keyword.delete(:pid)
    {:function, Keyword.update!(info, :env, &support_identity/1)}
  end

  defp support_identity(pid) when is_pid(pid), do: :pid
  defp support_identity([head | tail]), do: [support_identity(head) | support_identity(tail)]
  defp support_identity(tuple) when is_tuple(tuple), do: {:tuple, support_identity(Tuple.to_list(tuple))}
  defp support_identity(map) when is_map(map), do: {:map, Enum.sort(support_identity(:maps.to_list(map)))}
  defp support_identity(value), do: value

  defp filter_accepts(accepts, :unknown), do: accepts

  defp filter_accepts(accepts, networks), do: Enum.filter(accepts, &MapSet.member?(networks, &1["network"]))

  # A callback can block or crash independently of Req's receive timeout.
  defp check_support(fetch, deadline) do
    token = make_ref()
    callers = [self() | Process.get(:"$callers", [])]

    {pid, ref} =
      spawn_monitor(fn ->
        Process.put(:"$callers", callers)

        case Facilitator.supported(%{supported: fetch}) do
          {:ok, %{"kinds" => kinds}} ->
            networks =
              for %{"scheme" => "exact", "x402Version" => v, "network" => network} <- kinds,
                  v == 2,
                  into: MapSet.new(),
                  do: network

            exit({token, networks})

          {:error, _} ->
            :unknown
        end
      end)

    receive do
      {:DOWN, ^ref, :process, ^pid, {^token, networks}} ->
        networks

      {:DOWN, ^ref, :process, ^pid, _} ->
        Logger.warning("MPP x402 facilitator GET /supported failed, keeping offers")
        :unknown
    after
      max(0, deadline - System.monotonic_time(:millisecond)) ->
        Process.exit(pid, :kill)
        Process.demonitor(ref, [:flush])
        Logger.warning("MPP x402 facilitator GET /supported timed out, keeping offers")
        :unknown
    end
  end

  defp settle_header(conn, x402, store, header, resource_check) do
    with {:ok, payload} <- Headers.decode_payment_signature(header),
         {:ok, accepted, conn} <- bind_route(payload, conn, x402),
         :ok <- reject_native_nonce(payload, conn, x402),
         :ok <- MPP.Plug.check_resource(conn, resource_check),
         :ok <- Replay.claim(store, authorization_nonce(payload)),
         resource = payload["resource"] || %{"url" => resource_url(conn, x402)},
         payload = Map.merge(payload, %{"accepted" => accepted, "resource" => facilitator_resource(resource)}),
         {:ok, verified} <- facilitator_call(:verify, Facilitator.verify(x402.facilitator, payload, accepted)),
         :ok <- require_valid(verified),
         {:ok, settled} <- facilitator_call(:settle, Facilitator.settle(x402.facilitator, payload, accepted)),
         :ok <- require_success(settled) do
      {:ok, put_settlement(conn, accepted, settled)}
    else
      {:resource_unavailable, _status} = unavailable -> unavailable
      {:error, %Errors{} = error} -> {:error, error}
      {:error, :already_used} -> {:error, Errors.new(:invalid_challenge, "x402 payment has already been presented")}
      {:error, :store_error} -> {:error, Shared.internal_payment_error()}
      {:error, reason} when is_atom(reason) -> {:error, Errors.new(:verification_failed, "x402 #{reason}")}
      {:error, reason} when is_binary(reason) -> {:error, Errors.new(:verification_failed, reason)}
    end
  end

  # A raw facilitator error (transport, HTTP, or callback term of any shape) is
  # an internal failure; only the facilitator's `isValid`/`success` results are
  # public rejections. Typed errors pass through and are rendered by
  # `MPP.Errors.client_detail/1`.
  defp facilitator_call(_stage, {:ok, _response} = ok), do: ok
  defp facilitator_call(_stage, {:error, %Errors{}} = error), do: error

  defp facilitator_call(stage, {:error, reason}) do
    Logger.error("MPP x402 facilitator #{stage} failed: #{inspect(reason)}")
    {:error, Shared.internal_payment_error()}
  end

  defp bind_route(payload, conn, x402) do
    with {:ok, accepted} <- match_accepted(payload["accepted"], x402.accepts),
         {:ok, binding, conn} <- request_binding(conn, x402),
         :ok <- match_resource(payload, conn, x402, binding),
         :ok <- match_digest(conn, x402),
         :ok <- match_extensions(payload, binding),
         :ok <- match_payment_nonce(payload, accepted, conn, x402) do
      {:ok, accepted, conn}
    end
  end

  defp request_binding(conn, %__MODULE__{digest: true} = x402) do
    case BodyReader.fetch_digest(conn) do
      {:ok, digest, conn} -> {:ok, route_extensions(conn, %{x402 | digest: digest}), conn}
      {:error, _conn} -> {:error, :body_digest_unavailable}
    end
  end

  defp request_binding(conn, x402), do: {:ok, route_extensions(conn, x402), conn}

  defp match_accepted(accepted, accepts) do
    case Enum.find(accepts, &same_requirements?(&1, accepted)) do
      nil -> {:error, :requirements_mismatch}
      matched -> {:ok, matched}
    end
  end

  defp same_requirements?(left, right) do
    left["scheme"] == right["scheme"] and left["network"] == right["network"] and left["amount"] == right["amount"] and
      left["maxTimeoutSeconds"] == right["maxTimeoutSeconds"] and left["extra"] == right["extra"] and
      address_eq?(left["asset"], right["asset"]) and address_eq?(left["payTo"], right["payTo"])
  end

  defp address_eq?(left, right) do
    case {Address.normalize(left), Address.normalize(right)} do
      {{:ok, a}, {:ok, b}} -> a == b
      _other -> left == right
    end
  end

  defp match_resource(payload, conn, x402, binding) do
    expected = resource_url(conn, x402)
    actual = get_in(payload, ["resource", "url"])
    compare_resource(actual, expected, route_bound?(payload), x402, binding)
  end

  defp compare_resource(actual, expected, true, _x402, _binding) do
    if actual == expected, do: :ok, else: {:error, :resource_mismatch}
  end

  defp compare_resource(_actual, _expected, false, _x402, %{"mppx" => %{"info" => %{"digest" => _digest}}}),
    do: {:error, :route_binding_required}

  defp compare_resource(actual, expected, false, x402, binding) do
    case {scoped?(binding), x402.route_binding, actual} do
      {true, :required, _actual} -> {:error, :route_binding_required}
      {false, _binding, nil} -> :ok
      _other -> if actual == expected, do: :ok, else: {:error, :resource_mismatch}
    end
  end

  defp scoped?(%{"mppx" => %{"info" => info}}), do: Enum.any?(@route_scope_keys, &Map.has_key?(info, &1))

  # mppx routeExtensions (refs/mppx/src/x402/server/EvmCharge.ts:414-433).
  defp route_extensions(%Conn{method: method}, %__MODULE__{} = x402) do
    caller = if is_map(x402.extensions), do: x402.extensions, else: %{}
    mppx = if is_map(caller["mppx"]), do: caller["mppx"], else: %{}
    info = if is_map(mppx["info"]), do: mppx["info"], else: %{}

    info =
      info
      |> Map.put("method", method)
      |> put_present("digest", x402.digest)
      |> put_present("opaque", x402.opaque)
      |> put_present("_mppx_scope", x402.scope)

    Map.put(caller, "mppx", %{"info" => info, "schema" => Map.get(mppx, "schema", @mppx_binding_schema)})
  end

  defp put_present(map, _key, nil), do: map
  defp put_present(map, key, value), do: Map.put(map, key, value)

  defp match_digest(%Conn{} = conn, %__MODULE__{digest: digest}) when is_binary(digest) do
    case request_body(conn) do
      :unavailable -> {:error, :body_digest_unavailable}
      {:ok, body} -> if BodyDigest.verify(digest, body), do: :ok, else: {:error, :body_digest_mismatch}
    end
  end

  defp match_digest(_conn, _x402), do: :ok

  defp match_extensions(payload, expected) do
    if route_bound?(payload) and not contains_extensions?(payload["extensions"], expected) do
      {:error, :extension_mismatch}
    else
      :ok
    end
  end

  defp contains_extensions?(actual, expected) when is_map(actual) do
    Enum.all?(expected, fn {key, expected_extension} ->
      same_extension?(binding_digest(key, actual[key]), binding_digest(key, expected_extension))
    end)
  end

  defp contains_extensions?(_actual, _expected), do: false

  defp same_extension?(%{} = actual, %{} = expected) do
    actual["schema"] == expected["schema"] and
      strip_client_nonce(actual["info"] || %{}) == (expected["info"] || %{})
  end

  defp same_extension?(actual, expected), do: actual == expected

  defp strip_client_nonce(%{"nonce" => nonce} = info) when is_binary(nonce), do: Map.delete(info, "nonce")
  defp strip_client_nonce(info), do: info

  # Only `extensions.mppx.info.digest` is the bound body digest. It compares
  # in its RFC 9530 form, so a payload echoing the bare `sha-256=<base64>`
  # form matches a route that issues the byte sequence, and the reverse. Every
  # other extension, and every other member, compares exactly.
  defp binding_digest("mppx", %{"info" => %{"digest" => digest} = info} = extension) when is_binary(digest) do
    %{extension | "info" => %{info | "digest" => BodyDigest.normalize(digest)}}
  end

  defp binding_digest(_key, extension), do: extension

  defp match_payment_nonce(payload, accepted, conn, x402) do
    with {:ok, recipient} <- Nonce.tempo_recipient(accepted),
         {:ok, nonce} <- verify_tempo_nonce(recipient, accepted, payload) do
      extensions = payload["extensions"]

      case Nonce.contract(extensions) do
        :extension_bound ->
          compare_nonce(nonce, Nonce.extension_bound(accepted, %{"url" => resource_url(conn, x402)}, extensions))

        :random ->
          :ok
      end
    end
  end

  defp verify_tempo_nonce(nil, _accepted, payload), do: {:ok, authorization_nonce(payload)}

  defp verify_tempo_nonce(recipient, accepted, payload) do
    salt = payload["payload"]["tempoSettlementSalt"]

    with {:ok, chain_id} <- X402.chain_id(accepted["network"]),
         {:ok, expected} <- Nonce.tempo_bound(chain_id, recipient, salt),
         :ok <- compare_nonce(authorization_nonce(payload), expected) do
      {:ok, salt}
    end
  end

  defp compare_nonce("0x" <> actual, "0x" <> expected) do
    if String.downcase(actual, :ascii) == expected, do: :ok, else: {:error, :nonce_mismatch}
  end

  defp compare_nonce(_actual, _expected), do: {:error, :nonce_mismatch}

  defp reject_native_nonce(payload, conn, x402) do
    nonce = authorization_nonce(payload)
    realm = resource_host(conn, x402)
    id = X402.synthetic_id_prefix() <> "0"

    if Nonce.challenge_hash?(nonce, id, realm) do
      {:error, :native_nonce}
    else
      :ok
    end
  end

  defp require_valid(%{"isValid" => true}), do: :ok

  defp require_valid(%{"isValid" => false} = verified) do
    {:error, failure_reason(verified["invalidReason"], :verify_failed)}
  end

  defp require_success(%{"success" => true}), do: :ok

  defp require_success(%{"success" => false} = settled) do
    {:error, failure_reason(settled["errorReason"], :settle_failed)}
  end

  # The client sees only the facilitator's short reason code, never its
  # free-text `invalidMessage` / `errorMessage`; a code that is long or spans
  # lines is replaced by the fixed fallback (refs/mppx src/internal/x402/Types.ts
  # failureReason).
  @max_failure_reason_bytes 128

  defp failure_reason(reason, fallback) when is_binary(reason) and reason != "" do
    if byte_size(reason) <= @max_failure_reason_bytes and not String.contains?(reason, ["\r", "\n"]),
      do: reason,
      else: fallback
  end

  defp failure_reason(_reason, fallback), do: fallback

  defp put_settlement(conn, accepted, settled) do
    payment = %PaymentSuccessContext{
      transport: :x402,
      receipt: Receipt.new(method: "evm", reference: settled["transaction"]),
      requirements: accepted,
      settlement: settled
    }

    conn
    |> Conn.assign(:mpp_payment, payment)
    |> Conn.assign(:x402_settlement, settled)
    |> Conn.register_before_send(&maybe_put_payment_response(&1, settled))
  end

  defp maybe_put_payment_response(%Conn{status: status} = conn, settled) when status in 200..299 do
    case Headers.encode_payment_response(settled) do
      {:ok, header} -> Conn.put_resp_header(conn, "payment-response", header)
      {:error, _reason} -> conn
    end
  end

  defp maybe_put_payment_response(conn, _settled), do: conn

  defp payment_required_envelope(conn, x402, binding) do
    %{
      "x402Version" => 2,
      "error" => "PAYMENT-SIGNATURE header is required",
      "resource" => %{"url" => resource_url(conn, x402)},
      "accepts" => x402.accepts,
      "extensions" => binding
    }
  end

  defp resource_url(_conn, %__MODULE__{resource: %{"url" => url}}) when is_binary(url) and url != "", do: url
  defp resource_url(%Conn{} = conn, _x402), do: Conn.request_url(conn)

  defp facilitator_resource(%{"url" => url} = resource) do
    uri = URI.parse(url)
    Map.put(resource, "url", URI.to_string(%{uri | query: nil, fragment: nil, path: uri.path || "/"}))
  end

  defp resource_host(conn, x402) do
    case conn |> resource_url(x402) |> URI.parse() do
      %URI{host: host} when is_binary(host) and host != "" -> host
      _other -> "x402"
    end
  end

  defp route_bound?(%{"extensions" => %{"mppx" => %{"info" => info}}}) when is_map(info) do
    is_binary(info["nonce"])
  end

  defp route_bound?(_payload), do: false

  defp authorization_nonce(payload) do
    get_in(payload, ["payload", "authorization", "nonce"]) || ""
  end

  # A failed BodyReader fetch takes precedence over partial cached bytes.
  defp request_body(%Conn{private: %{mpp_raw_body_unavailable: true}}), do: :unavailable

  defp request_body(%Conn{private: %{raw_body: body}}) when is_binary(body), do: {:ok, body}

  defp request_body(conn) do
    if Conn.get_req_header(conn, "content-length") == ["0"] or bodyless?(conn), do: {:ok, ""}, else: :unavailable
  end

  # HTTP/1.x framing: a request without Content-Length or Transfer-Encoding has
  # no body. HTTP/2 and later may carry a body without either header. Cowboy
  # decodes chunked bodies itself and drops the Transfer-Encoding header, so its
  # request map's `has_body` is the only sign of a chunked body
  # (`cowboy_http.erl` `parse_hd_before_value`, `cowboy_req:has_body/1`).
  defp bodyless?(conn) do
    Conn.get_http_protocol(conn) in [:"HTTP/1.0", :"HTTP/1.1"] and
      Conn.get_req_header(conn, "content-length") == [] and
      Conn.get_req_header(conn, "transfer-encoding") == [] and
      not adapter_has_body?(conn.adapter)
  end

  defp adapter_has_body?({_adapter, %{has_body: has_body}}), do: has_body != false
  defp adapter_has_body?(_adapter), do: false

  defp normalize_accepts(opts) do
    case Map.get(opts, :accepts) do
      accepts when is_list(accepts) and accepts != [] -> Enum.map(accepts, &parse_accept!/1)
      _other -> raise ArgumentError, "MPP.Plug :x402 requires a non-empty :accepts list"
    end
  end

  defp parse_accept!(accept) do
    case Headers.parse_requirements(accept) do
      {:ok, parsed} -> parsed
      {:error, reason} -> raise ArgumentError, "MPP.Plug :x402 :accepts is invalid (#{reason})"
    end
  end

  defp configure_binding(opts) do
    case Map.get(opts, :route_binding, :required) do
      binding when binding in [:resource, :required] -> binding
      _other -> raise ArgumentError, "MPP.Plug :x402 :route_binding must be :resource or :required"
    end
  end

  defp route_scope!(_key, nil, route), do: route
  defp route_scope!(_key, nested, nil), do: nested
  defp route_scope!(_key, same, same), do: same

  defp route_scope!(key, _nested, _route) do
    raise ArgumentError, "MPP.Plug :x402 :#{key} conflicts with the route :#{key}"
  end
end
