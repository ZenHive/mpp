defmodule MPP.HTTPS do
  @moduledoc """
  HTTPS-only mode: the rules behind the `require_https: true` option.

  With the option on, a server answers `400` instead of issuing a challenge or
  accepting a credential for a request that did not arrive over HTTPS
  (`MPP.Plug`, `MPP.Transports.JsonRpc.Plug`), and a client refuses to create a
  credential for a plain `http:` or `ws:` URL (`MPP.Client.Req`,
  `MPP.Client.MCP`, `MPP.Client.Transport.WebSocket`). Loopback hosts stay
  allowed in both.

  The option is explicit configuration and defaults to `false`. mppx
  (`requireHttps`) and mpp-rs (`require_https`) can also turn the mode on from
  the `MPP_REQUIRE_HTTPS` environment variable; this library reads no
  environment variable. An application that wants that switch reads it itself:

      require_https: System.get_env("MPP_REQUIRE_HTTPS") in ["1", "true"]

  ## Loopback hosts

  `localhost` (ASCII case-insensitive), an IPv4 address in `127.0.0.0/8`
  written as four decimal numbers, and the IPv6 loopback address `::1` in any
  spelling, bracketed or not, each optionally followed by `:port` (digits, at
  most 65535; an unbracketed IPv6 address takes none). The whole host must
  read that way: `[::1]evil.example`, `[localhost]`, `[127.0.0.1]` and
  `127.0.0.1:abc` are not loopback. Nothing else: not `localhost.` with a trailing
  dot, not a `*.localhost` name, not the IPv4-mapped `::ffff:127.0.0.1`, not a
  short form such as `127.1` (as `refs/mppx/src/internal/https.ts` `isLoopback`
  and `refs/mpp-rs/src/https.rs` `is_loopback_host`).

  ## Server requests

  When the request has an `X-Forwarded-Proto` header, its first
  comma-separated value alone decides: trimmed, compared case-insensitively
  with `https`. A loopback host does not override a forwarded `http`. Without
  the header the request passes when its scheme is `https` or its host is
  loopback.

  Behind a TLS-terminating proxy, have the proxy set `X-Forwarded-Proto` and
  replace any value the client sent. The header and the `Host` header are
  whatever reached the server: the mode keeps an honest client from sending a
  credential in the clear; it does not authenticate the connection.

  ## Client URLs

  Any scheme other than `http` and `ws` passes; those two pass only for a
  loopback host. A URL without a scheme, that does not parse, or whose port is
  not within 0 to 65535 is refused, whatever its scheme. A
  plain `http:` loopback URL is refused when the request goes through a proxy
  (`proxy: true`), since the proxy would see the credential.
  `MPP.Client.Req` reads the proxy from the request's `:connect_options` and
  inline `:finch` options, and checks URL and proxy again on the request that
  carries the credential, after every request step ran.
  """

  use Descripex, namespace: "/protocol"

  @reason "Payment requires HTTPS"

  @typedoc "Refusal reason returned by `check_url/2` when HTTPS is required."
  @type refusal :: {:https_required, String.t()}

  api(:loopback_host?, "Return true for `localhost`, an address in `127.0.0.0/8`, or the IPv6 loopback address.",
    params: [
      host: [kind: :value, description: "Host name or IP literal, optionally bracketed (IPv6) and followed by `:port`"]
    ],
    returns: %{type: :boolean, description: "true for a loopback host"}
  )

  @spec loopback_host?(term()) :: boolean()
  def loopback_host?(host) when is_binary(host) do
    loopback?(host)
  end

  def loopback_host?(_host), do: false

  api(:allows_request?, "Return true if a server request may be answered in HTTPS-only mode.",
    params: [
      conn: [kind: :value, description: "Plug.Conn of the request"]
    ],
    returns: %{
      type: :boolean,
      description:
        "true when the first `X-Forwarded-Proto` value is `https` or, without the header, the scheme is https or the host is loopback"
    }
  )

  @spec allows_request?(Plug.Conn.t()) :: boolean()
  def allows_request?(%Plug.Conn{} = conn) do
    forwarded = conn |> Plug.Conn.get_req_header("x-forwarded-proto") |> List.first()
    secure_request?(forwarded, conn.scheme, conn.host)
  end

  api(:secure_request?, "Decide a server request from its `X-Forwarded-Proto` value, scheme and host.",
    params: [
      forwarded_proto: [kind: :value, description: "`X-Forwarded-Proto` header value, or nil when absent"],
      scheme: [kind: :value, description: "Request scheme as a string or atom, or nil when unknown"],
      host: [kind: :value, description: "Request host, or nil when unknown"]
    ],
    returns: %{type: :boolean, description: "true when the request may be answered"}
  )

  @spec secure_request?(String.t() | nil, String.t() | atom() | nil, String.t() | nil) :: boolean()
  def secure_request?(forwarded_proto, scheme, host)

  def secure_request?(forwarded_proto, _scheme, _host) when is_binary(forwarded_proto) do
    forwarded_proto |> String.split(",", parts: 2) |> hd() |> scheme?("https")
  end

  def secure_request?(nil, scheme, host), do: scheme?(scheme, "https") or loopback_host?(host)

  api(:check_url, "Check that a client may create a credential for a URL in HTTPS-only mode.",
    params: [
      url: [kind: :value, description: "URL string or URI struct the credential would be sent to"],
      opts: [kind: :value, description: "`proxy: true` when the request goes through an HTTP proxy"]
    ],
    returns: %{
      type: :tagged_tuple,
      description: "`:ok` or `{:error, {:https_required, origin}}`"
    },
    errors: [:https_required]
  )

  @spec check_url(String.t() | URI.t() | term(), keyword()) :: :ok | {:error, refusal()}
  def check_url(url, opts \\ []) when is_list(opts) do
    case parse(url) do
      {:ok, %URI{} = uri} ->
        if allows_uri?(uri, Keyword.get(opts, :proxy, false)), do: :ok, else: {:error, {:https_required, origin(uri)}}

      :error ->
        {:error, {:https_required, inspect(url)}}
    end
  end

  api(:refusal_message, "Describe a refused URL for an error message.",
    params: [
      refusal: [kind: :value, description: "`{:https_required, origin}` from check_url/2"]
    ],
    returns: %{type: :string, description: "Human-readable refusal"}
  )

  @spec refusal_message(refusal()) :: String.t()
  def refusal_message({:https_required, origin}) when is_binary(origin) do
    "refusing to send a payment credential to #{origin}: HTTPS is required"
  end

  api(:refusal, "The `400` problem a server answers instead of a challenge to a request that did not use HTTPS.",
    params: [],
    returns: %{type: :struct, description: "MPP.Errors struct of type `bad-request`"}
  )

  @spec refusal() :: MPP.Errors.t()
  def refusal, do: MPP.Errors.new(:bad_request, @reason)

  api(:validate_option!, "Validate a `:require_https` option value, raising `ArgumentError` unless it is a boolean.",
    params: [
      value: [kind: :value, description: "The configured option value"],
      where: [kind: :value, description: "Name of the function taking the option, for the error message"]
    ],
    returns: %{type: :boolean, description: "The value, when it is a boolean"}
  )

  @spec validate_option!(term(), String.t()) :: boolean()
  def validate_option!(value, _where) when is_boolean(value), do: value

  def validate_option!(value, where) do
    raise ArgumentError, "#{where} :require_https must be a boolean, got: #{inspect(value)}"
  end

  defp parse(%URI{} = uri), do: {:ok, uri}

  defp parse(url) when is_binary(url) do
    case URI.new(url) do
      {:ok, uri} -> {:ok, uri}
      {:error, _part} -> :error
    end
  end

  defp parse(_url), do: :error

  defp allows_uri?(%URI{scheme: nil}, _proxy?), do: false

  # `URI.new/1` keeps a port over 65535, and a struct can hold anything.
  defp allows_uri?(%URI{port: port}, _proxy?) when not (is_nil(port) or (is_integer(port) and port in 0..65_535)),
    do: false

  defp allows_uri?(%URI{scheme: scheme, host: host}, proxy?) do
    http? = scheme?(scheme, "http")

    if http? or scheme?(scheme, "ws") do
      loopback_host?(host) and not (http? and proxy? == true)
    else
      true
    end
  end

  defp scheme?(scheme, expected) when is_atom(scheme) and not is_nil(scheme),
    do: scheme?(Atom.to_string(scheme), expected)

  defp scheme?(scheme, expected) when is_binary(scheme),
    do: scheme |> String.trim() |> String.downcase(:ascii) == expected

  defp scheme?(_scheme, _expected), do: false

  defp origin(%URI{scheme: scheme, host: host, port: port}) do
    host = if is_binary(host) and String.contains?(host, ":"), do: "[#{host}]", else: host || ""
    port = if is_nil(port) or (is_binary(scheme) and port == URI.default_port(scheme)), do: "", else: ":#{port}"
    "#{scheme}://#{host}#{port}"
  end

  # The whole host is read, as `host [":" port]` (RFC 3986 §3.2): a bracketed
  # IPv6 literal, a name or IPv4 address, or an unbracketed IPv6 address, which
  # takes no port. Anything left over makes the host not loopback.
  defp loopback?("[" <> rest) do
    case String.split(rest, "]", parts: 2) do
      [address, suffix] -> port_suffix?(suffix) and ipv6_loopback?(address)
      [_unclosed] -> false
    end
  end

  defp loopback?(host) do
    case String.split(host, ":") do
      [name] -> loopback_name?(name)
      [name, port] -> port?(port) and loopback_name?(name)
      _several_colons -> ipv6_loopback?(host)
    end
  end

  defp port_suffix?(""), do: true
  defp port_suffix?(":" <> port), do: port?(port)
  defp port_suffix?(_other), do: false

  defp port?(port) when byte_size(port) in 1..5 do
    port |> :binary.bin_to_list() |> Enum.all?(&(&1 in ?0..?9)) and String.to_integer(port) <= 65_535
  end

  defp port?(_port), do: false

  # The IPv4 form must be the canonical dotted quad: `0127.0.0.1` reads as
  # another address elsewhere.
  defp loopback_name?(name) do
    String.downcase(name, :ascii) == "localhost" or
      (match?({:ok, {127, _, _, _}}, address(name)) and ipv4_text(name) == name)
  end

  defp ipv4_text(name) do
    {:ok, address} = address(name)
    address |> :inet.ntoa() |> List.to_string()
  end

  # A zone id (`::1%eth0`) is not an address spelling.
  defp ipv6_loopback?(host) do
    address(host) == {:ok, {0, 0, 0, 0, 0, 0, 0, 1}} and not String.contains?(host, "%")
  end

  defp address(host), do: :inet.parse_strict_address(:binary.bin_to_list(host))
end
