defmodule MPP.Transports.WebSocket do
  @moduledoc """
  Server-side WebSocket adapter for JSON-RPC plus MPP payment challenges.

  Consumers bring their own WebSocket library (Bandit, Cowboy, …). This
  module speaks decoded text frames — `open/1` and `handle_text/2` return
  JSON strings ready to push.

  Payment challenges ride on the subscription handshake: `open/1` emits a
  `challenge` frame before application traffic. The client answers with a
  `credential` frame (`Payment <base64url>`). A successful verify yields a
  `receipt` frame; JSON-RPC then travels in `message` frames.

  A successful handshake sets `session.payer` to the payer verified by the
  method, or `nil` when unavailable. A two-argument `:handler` receives the
  JSON-RPC request and the accepted `MPP.PaymentSuccessContext` with the
  public route intent, receipt and nullable `payer`. Reopening clears both.
  One-argument handlers still receive only the request.

  The handshake carries exactly one challenge: the endpoint's first payment
  offer. A `challenge` frame holds a single challenge, and both the mpp-rs
  client (`alloy-transport-mpp/src/ws.rs`) and `MPP.Client.Transport.WebSocket`
  treat a second challenge as fatal or as superseding the first, never as an
  alternative offer. Multi-offer endpoints (several methods, or several Tempo
  `:currencies`) advertise their alternatives over HTTP, MCP, or JSON-RPC.

  Session-intent sockets can run the mpp-rs metering loop (`ws_session.rs`):
  `tick/1` deducts per generated item, emits `needVoucher` when the channel
  is exhausted, waits for a voucher credential, then resumes and finishes
  with a session receipt. Pass `:generate` and optional `:tick_cost` to
  `init/1`; use `generate: nil` to bind data later with `start_metering/2`.
  Before each deduction the channel's on-chain state is re-read through the
  method's required `"verify_channel_state"` callback
  (`MPP.Session.Actions.verify_channel_state/2`); a successful read is reused
  for at most five seconds (`"channel_state_ttl_ms"`, capped at 5000), and a
  failed read, a pending or completed on-chain close, or an unfunded escrow
  stops delivery.

  Wire format matches mpp-rs `server::ws` / `alloy-transport-mpp`
  (`refs/mpp-rs/src/server/ws.rs`, `refs/mpp-rs/src/server/ws_session.rs`,
  `refs/mpp-rs/crates/alloy-transport-mpp/src/ws.rs`):

    * Client → server: `credential`, `message`
    * Server → client: `challenge`, `message`, `needVoucher`, `receipt`, `error`

  ## Inbound frame size

  `handle_text/2` checks the byte size of every inbound text frame before
  decoding it. The cap is `:max_incoming_message_bytes` (positive integer,
  default `65_536`, matching mpp-rs `MAX_INCOMING_MESSAGE_BYTES` and mppx
  `maxIncomingMessageBytes`). A frame larger than the cap is not decoded: the
  reply is an `error` frame (`"payment message is too large"`) and the session's
  `:close` field becomes `{1009, "payment message is too large"}`. The host
  must then close the socket with that code (1009, "message too big"); a closed
  session ignores further frames in both `handle_text/2` and `handle_frame/2`.
  Hosts that decode frames themselves use `decode_frame/2` with the session's
  `max_incoming_message_bytes`, which returns `{:error, :message_too_large}`
  for an oversized payload without parsing it.

  The check runs on a frame the WebSocket library has already buffered, so also
  bound the transport itself (e.g. the server's maximum frame size option).
  """

  use Descripex, namespace: "/transports"

  alias MPP.Challenge
  alias MPP.Credential
  alias MPP.Headers
  alias MPP.Plug
  alias MPP.Plug.Config
  alias MPP.Transports.JsonRpc
  alias MPP.Transports.JsonRpc.Adapter
  alias MPP.Transports.WebSocket.Frame
  alias MPP.Transports.WebSocket.Session

  @metered_session_request_amount 0
  @default_max_incoming_message_bytes 64 * 1024
  @message_too_large "payment message is too large"
  @close_message_too_big 1009

  @type status :: :open | :authorized | :awaiting_voucher | :complete

  @type t :: %__MODULE__{
          config: Config.t(),
          handler: Adapter.handler(),
          payment: MPP.PaymentSuccessContext.t() | nil,
          payer: String.t() | nil,
          status: status(),
          challenge: Challenge.t() | nil,
          meter: Session.Meter.t() | nil,
          max_incoming_message_bytes: pos_integer(),
          close: {non_neg_integer(), String.t()} | nil
        }

  @enforce_keys [:config, :handler]
  defstruct [
    :config,
    :handler,
    :payer,
    :payment,
    status: :open,
    challenge: nil,
    meter: nil,
    max_incoming_message_bytes: @default_max_incoming_message_bytes,
    close: nil
  ]

  api(:init, "Build a WebSocket session from the same endpoint options as `MPP.Plug`, plus a JSON-RPC `:handler`.",
    params: [
      opts: [
        kind: :value,
        description:
          "Keyword options including :handler, :secret_key, :realm, one or more payment methods, and optional :max_incoming_message_bytes"
      ]
    ],
    returns: %{type: :struct, description: "`MPP.Transports.WebSocket` session"}
  )

  @spec init(keyword()) :: t()
  def init(opts) when is_list(opts) do
    {handler, opts} = Keyword.pop(opts, :handler)

    if !(is_function(handler, 1) or is_function(handler, 2)) do
      raise ArgumentError, "MPP.Transports.WebSocket requires :handler (arity-1 or arity-2 function)"
    end

    {max_bytes, opts} = Keyword.pop(opts, :max_incoming_message_bytes, @default_max_incoming_message_bytes)

    if !(is_integer(max_bytes) and max_bytes > 0) do
      raise ArgumentError,
            "MPP.Transports.WebSocket :max_incoming_message_bytes must be a positive integer, got: #{inspect(max_bytes)}"
    end

    config = JsonRpc.init(drop_meter_opts(opts))
    {meter, _opts} = Session.parse_opts(opts, config)
    config = websocket_config(config, meter)
    %__MODULE__{config: config, handler: handler, meter: meter, max_incoming_message_bytes: max_bytes}
  end

  api(:open, "Emit the subscription-handshake challenge frame for a newly accepted socket.",
    params: [
      session: [kind: :value, description: "Session from init/1"]
    ],
    returns: %{type: :tuple, description: "`{session, [json_text]}` — push the texts as WebSocket text frames"}
  )

  @spec open(t()) :: {t(), [String.t()]}
  def open(%__MODULE__{} = session) do
    challenge = handshake_challenge(session)
    frame = Frame.challenge_frame(challenge)
    {%{session | challenge: challenge, status: :open, payer: nil, payment: nil}, [Frame.encode(frame)]}
  end

  api(:handle_text, "Handle one inbound WebSocket text frame and return outbound frames to push.",
    params: [
      text: [kind: :value, description: "Raw WebSocket text payload"],
      session: [kind: :value, description: "Current session"]
    ],
    returns: %{
      type: :tuple,
      description: "`{session, [json_text]}`; close the socket with `session.close` when it is set"
    }
  )

  @spec handle_text(String.t(), t()) :: {t(), [String.t()]}
  def handle_text(text, %__MODULE__{close: {_code, _reason}} = session) when is_binary(text), do: {session, []}

  def handle_text(text, %__MODULE__{max_incoming_message_bytes: max_bytes} = session) when is_binary(text) do
    case decode_frame(text, max_bytes) do
      {:ok, frame} ->
        {session, replies} = handle_frame(frame, session)
        {session, Enum.map(replies, &Frame.encode/1)}

      {:error, :message_too_large} ->
        session = %{session | close: {@close_message_too_big, @message_too_large}}
        {session, [Frame.encode(Frame.error_frame(@message_too_large))]}

      {:error, :malformed_frame} ->
        {session, [Frame.encode(Frame.error_frame("malformed MPP frame"))]}

      {:error, :unknown_frame} ->
        {session, [Frame.encode(Frame.error_frame("unknown MPP frame"))]}
    end
  end

  api(
    :handle_frame,
    "Handle one already-decoded MPP frame map. Decode it with `decode_frame/2` and the session's " <>
      "`max_incoming_message_bytes` so the inbound size bound applies; a session whose `close` is set " <>
      "ignores the frame and returns no replies.",
    params: [
      frame: [kind: :value, description: "Decoded frame map with a `type` discriminator"],
      session: [kind: :value, description: "Current session"]
    ],
    returns: %{type: :tuple, description: "`{session, [frame_map]}`"}
  )

  @spec handle_frame(map(), t()) :: {t(), [map()]}
  def handle_frame(%{} = _frame, %__MODULE__{close: {_code, _reason}} = session), do: {session, []}

  def handle_frame(%{"type" => "credential"} = frame, %__MODULE__{} = session) do
    handle_credential(frame, session)
  end

  def handle_frame(%{"type" => "message"} = frame, %__MODULE__{} = session) do
    handle_message(frame, session)
  end

  def handle_frame(%{"type" => _other}, %__MODULE__{} = session) do
    {session, [Frame.error_frame("unexpected MPP frame")]}
  end

  api(
    :decode_frame,
    "Parse a WebSocket text payload into an MPP frame map. A payload larger than `max_bytes` " <>
      "(default 65_536) is not parsed and returns `{:error, :message_too_large}`; answer it with " <>
      "`error_frame(\"payment message is too large\")` and close the socket with code 1009.",
    params: [
      text: [kind: :value, description: "Raw WebSocket text payload"],
      max_bytes: [
        kind: :value,
        description: "Inbound byte cap; pass the session's `max_incoming_message_bytes`"
      ]
    ],
    returns: %{
      type: :tagged_tuple,
      description: "`{:ok, frame}` or `{:error, :message_too_large | :malformed_frame | :unknown_frame}`"
    },
    errors: [:message_too_large, :malformed_frame, :unknown_frame]
  )

  @spec decode_frame(String.t(), pos_integer()) ::
          {:ok, map()} | {:error, :message_too_large | :malformed_frame | :unknown_frame}
  def decode_frame(text, max_bytes \\ @default_max_incoming_message_bytes)

  def decode_frame(text, max_bytes) when is_binary(text) and is_integer(max_bytes) and max_bytes > 0 do
    if byte_size(text) > max_bytes do
      {:error, :message_too_large}
    else
      Frame.decode(text)
    end
  end

  api(:encode_frame, "Serialize an MPP frame map to a WebSocket text payload.",
    params: [
      frame: [kind: :value, description: "Frame map with a `type` discriminator"]
    ],
    returns: %{type: :string, description: "JSON text"}
  )

  @spec encode_frame(map()) :: String.t()
  def encode_frame(%{} = frame), do: Frame.encode(frame)

  api(:challenge_frame, "Build a server `challenge` frame from an `MPP.Challenge`.",
    params: [
      challenge: [kind: :value, description: "Challenge struct"],
      error: [kind: :value, description: "Optional error string carried next to the challenge"]
    ],
    returns: %{type: :map, description: "Frame map"}
  )

  @spec challenge_frame(Challenge.t(), String.t() | nil) :: map()
  def challenge_frame(%Challenge{} = challenge, error \\ nil), do: Frame.challenge_frame(challenge, error)

  api(:need_voucher_frame, "Build a server `needVoucher` frame for a session top-up.",
    params: [
      attrs: [kind: :value, description: "Map or keyword with channelId/requiredCumulative/acceptedCumulative/deposit"]
    ],
    returns: %{type: :map, description: "Frame map"}
  )

  @spec need_voucher_frame(keyword() | map()) :: map()
  def need_voucher_frame(attrs), do: Frame.need_voucher_frame(attrs)

  api(:receipt_frame, "Build a server `receipt` frame.",
    params: [
      receipt: [kind: :value, description: "Receipt map as sent on the wire"]
    ],
    returns: %{type: :map, description: "Frame map"}
  )

  @spec receipt_frame(map()) :: map()
  def receipt_frame(%{} = receipt), do: Frame.receipt_frame(receipt)

  api(:error_frame, "Build a server `error` frame.",
    params: [
      error: [kind: :value, description: "Error message"]
    ],
    returns: %{type: :map, description: "Frame map"}
  )

  @spec error_frame(String.t()) :: map()
  def error_frame(error) when is_binary(error), do: Frame.error_frame(error)

  api(:message_frame, "Build a server `message` frame wrapping a JSON-RPC payload as a JSON string.",
    params: [
      data: [kind: :value, description: "JSON-RPC envelope, or an already-encoded JSON string"]
    ],
    returns: %{type: :map, description: "Frame map"}
  )

  @spec message_frame(term()) :: map()
  def message_frame(data), do: Frame.message_frame(data)

  api(
    :start_metering,
    "Bind data on a metering-enabled session and drain until a voucher is needed or the list is empty.",
    params: [
      session: [kind: :value, description: "Authorized WebSocket session initialized with :generate"],
      opts: [
        kind: :value,
        description: "Keyword with :channel_id, :generate (list of data items), and optional :tick_cost"
      ]
    ],
    returns: %{type: :tuple, description: "`{session, [frame_map]}`"}
  )

  @spec start_metering(t(), keyword()) :: {t(), [map()]}
  def start_metering(%__MODULE__{} = session, opts) when is_list(opts) do
    Session.start(session, opts)
  end

  api(:tick, "Deduct per remaining generated item until needVoucher, a session receipt, or an error.",
    params: [
      session: [kind: :value, description: "Authorized or awaiting-voucher session with metering bound"]
    ],
    returns: %{type: :tuple, description: "`{session, [frame_map]}`"}
  )

  @spec tick(t()) :: {t(), [map()]}
  def tick(%__MODULE__{} = session), do: Session.drain(session)

  defp handle_credential(%{"credential" => authorization}, session) when is_binary(authorization) do
    case Headers.parse_credential(authorization) do
      {:ok, %Credential{} = credential} ->
        verify_and_receipt(session, credential)

      {:error, reason} ->
        {session, [Frame.error_frame("malformed credential: #{reason}")]}
    end
  end

  defp handle_credential(_frame, session) do
    {session, [Frame.error_frame("malformed credential")]}
  end

  defp handle_message(_frame, %{status: :awaiting_voucher} = session) do
    {session, [Frame.error_frame("voucher required")]}
  end

  defp handle_message(frame, %{status: status} = session) when status in [:authorized, :complete] do
    case Frame.unwrap_message_data(frame) do
      {:ok, request} when is_map(request) ->
        response = Adapter.dispatch(session.handler, request, session.payment)
        {session, [Frame.message_frame(response)]}

      {:ok, _other} ->
        {session, [Frame.error_frame("malformed JSON-RPC payload")]}

      {:error, :malformed_frame} ->
        {session, [Frame.error_frame("malformed MPP frame")]}
    end
  end

  defp handle_message(_frame, session) do
    {challenge, session} = ensure_challenge(session)
    {session, [Frame.challenge_frame(challenge)]}
  end

  defp verify_and_receipt(session, credential) do
    request =
      JsonRpc.attach_credential(
        %{
          "jsonrpc" => "2.0",
          "id" => "mpp.ws.handshake",
          "method" => "mpp.ws.handshake",
          "params" => []
        },
        credential
      )

    case JsonRpc.call(request, session.config, fn _req, context -> context end) do
      %{"error" => error} ->
        {session, [Frame.error_frame(error["message"] || "payment verification failed")]}

      %{"_meta" => meta, "result" => context} ->
        receipt = Map.get(meta, JsonRpc.receipt_meta_key(), %{})
        session = %{session | status: :authorized, payer: context.payer, payment: %{context | transport: :websocket}}
        session = Session.bind_channel(session, credential.payload)
        {session, drain_frames} = Session.drain(session)
        {session, [Frame.receipt_frame(receipt) | drain_frames]}
    end
  end

  defp drop_meter_opts(opts) do
    Keyword.drop(opts, [:generate, :tick_cost])
  end

  defp websocket_config(%Config{intent: "session"} = config, %Session.Meter{}) do
    entries =
      Enum.map(config.method_entries, fn entry ->
        %{
          entry
          | method_config: Map.put(entry.method_config, "request_amount", @metered_session_request_amount)
        }
      end)

    %{config | method_entries: entries}
  end

  defp websocket_config(config, _meter), do: config

  defp ensure_challenge(%{challenge: %Challenge{} = challenge} = session), do: {challenge, session}

  defp ensure_challenge(session) do
    challenge = handshake_challenge(session)
    {challenge, %{session | challenge: challenge}}
  end

  defp handshake_challenge(%{config: %Config{} = config}) do
    [entry | _] = config.method_entries
    Plug.generate_challenge(config, entry)
  end
end
