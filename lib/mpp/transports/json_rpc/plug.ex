defmodule MPP.Transports.JsonRpc.Plug do
  @moduledoc """
  Plug adapter for the bare JSON-RPC payment transport.

  Mount on a POST route (or `forward`) with the same endpoint options as
  `MPP.Plug`, plus a `:handler` that receives the verified JSON-RPC request
  map and returns a result or JSON-RPC response:

      forward "/rpc",
        to: MPP.Transports.JsonRpc.Plug,
        init_opts: [
          handler: &MyApp.Rpc.dispatch/1,
          secret_key: secret,
          realm: "rpc.example.com",
          method: MyMethod,
          amount: "1000",
          currency: "usd"
        ]

  Payment-required and verification failures are JSON-RPC errors (`-32042` /
  `-32602` / `-32043`) on HTTP 200, matching JSON-RPC-over-HTTP convention
  and the MPP transport spec's `error.data.httpStatus: 402` field. Payment-gated
  notifications (JSON-RPC requests with no `id`) are dropped with HTTP 204.

  With `require_https: true`, a request that did not arrive over HTTPS is
  answered HTTP 400 with a `bad-request` problem before the body is read
  (`MPP.HTTPS`).

  With `digest: true`, challenges omit the digest. The HTTP body is the
  JSON-RPC envelope, which carries the credential on retry.
  """

  @behaviour Plug

  alias MPP.Transports.JsonRpc

  @parse_error_code -32_700
  @invalid_request_code -32_600

  @type state :: %{config: MPP.Plug.Config.t(), handler: (map() -> term())}

  @impl Plug
  @spec init(keyword()) :: state()
  def init(opts) when is_list(opts) do
    {handler, plug_opts} = Keyword.pop(opts, :handler)

    if !is_function(handler, 1) do
      raise ArgumentError, "MPP.Transports.JsonRpc.Plug requires :handler (arity-1 function)"
    end

    config = JsonRpc.init(plug_opts)

    # The posted envelope carries the credential, so no body digest can cover it.
    if is_binary(config.digest) do
      raise ArgumentError, "MPP.Transports.JsonRpc.Plug does not take :digest: a JSON-RPC request has no body to bind"
    end

    %{config: config, handler: handler}
  end

  @impl Plug
  @spec call(Plug.Conn.t(), state()) :: Plug.Conn.t()
  def call(%Plug.Conn{} = conn, %{config: config} = state) do
    case MPP.Plug.refuse_insecure(conn, config) do
      {:refused, conn} -> conn
      :ok -> handle(conn, state)
    end
  end

  defp handle(conn, %{config: config, handler: handler}) do
    case read_json_rpc(conn) do
      {:ok, conn, request} when is_map(request) ->
        cond do
          notification?(request) ->
            conn
            |> Plug.Conn.send_resp(204, "")
            |> Plug.Conn.halt()

          json_rpc_request?(request) ->
            request
            |> JsonRpc.call(config, handler)
            |> then(&send_json(conn, 200, &1))

          true ->
            send_json(conn, 200, rpc_error(Map.get(request, "id"), @invalid_request_code, "Invalid Request"))
        end

      {:ok, conn, _other} ->
        send_json(conn, 200, rpc_error(nil, @invalid_request_code, "Invalid Request"))

      {:error, conn, :parse} ->
        send_json(conn, 200, rpc_error(nil, @parse_error_code, "Parse error"))
    end
  end

  defp read_json_rpc(%Plug.Conn{body_params: %Plug.Conn.Unfetched{}} = conn), do: read_raw_body(conn)

  defp read_json_rpc(%Plug.Conn{body_params: params} = conn) when is_map(params) and map_size(params) > 0 do
    {:ok, conn, params}
  end

  defp read_json_rpc(conn), do: read_raw_body(conn)

  defp read_raw_body(conn) do
    case Plug.Conn.read_body(conn) do
      {:ok, body, conn} when is_binary(body) and body != "" ->
        case Jason.decode(body) do
          {:ok, decoded} -> {:ok, conn, decoded}
          {:error, _} -> {:error, conn, :parse}
        end

      _other ->
        {:error, conn, :parse}
    end
  end

  defp notification?(request) when is_map(request) do
    json_rpc_request?(request) and not Map.has_key?(request, "id")
  end

  defp json_rpc_request?(request) when is_map(request) do
    request["jsonrpc"] == "2.0" and is_binary(request["method"])
  end

  defp rpc_error(id, code, message) do
    %{
      "jsonrpc" => "2.0",
      "id" => id,
      "error" => %{"code" => code, "message" => message}
    }
  end

  defp send_json(conn, status, body) do
    conn
    |> register_response_headers(body)
    |> Plug.Conn.put_resp_content_type("application/json")
    |> Plug.Conn.send_resp(status, Jason.encode!(body))
    |> Plug.Conn.halt()
  end

  defp register_response_headers(conn, body) do
    receipt = get_in(body, ["_meta", JsonRpc.receipt_meta_key()])

    Plug.Conn.register_before_send(conn, fn conn ->
      if conn.status in 200..299 and is_map(receipt) do
        conn
        |> Plug.Conn.put_resp_header("payment-receipt", encode_receipt(receipt))
        |> MPP.Plug.put_private_cache_control()
      else
        Plug.Conn.put_resp_header(conn, "cache-control", "no-store")
      end
    end)
  end

  defp encode_receipt(receipt) do
    receipt
    |> Map.delete("challengeId")
    |> Jason.encode!()
    |> Base.url_encode64(padding: false)
  end
end
