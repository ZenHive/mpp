defmodule MPP.Client.Transport.WebSocketTest do
  use ExUnit.Case, async: true

  alias MPP.Challenge
  alias MPP.Client.Transport.WebSocket, as: Transport
  alias MPP.Client.Transport.WebSocket.Retry
  alias MPP.Credential
  alias MPP.Headers
  alias MPP.Mcp

  @secret_key "test-secret-key-xxxxxxxxxxxxxxxx"
  @request "eyJhbW91bnQiOiIxMDAwIiwiY3VycmVuY3kiOiJ1c2QifQ"

  defp make_challenge do
    Challenge.create(
      [realm: "ws.example.com", method: "tempo", intent: "charge", request: @request],
      @secret_key
    )
  end

  describe "payment_required?/1" do
    test "true for challenge frames" do
      assert Transport.payment_required?(%{"type" => "challenge", "challenge" => %{}})
    end

    test "true for JSON-RPC -32042 envelopes" do
      error = Mcp.payment_required_error(make_challenge())
      assert Transport.payment_required?(error)
      assert Transport.payment_required?(%{"jsonrpc" => "2.0", "id" => 1, "error" => error})
    end

    test "false for receipts, messages, and non-maps" do
      refute Transport.payment_required?(%{"type" => "receipt", "receipt" => %{}})
      refute Transport.payment_required?(%{"type" => "message", "data" => "{}"})
      refute Transport.payment_required?(%{"jsonrpc" => "2.0", "id" => 1, "result" => "0x1"})
      refute Transport.payment_required?("not-a-map")
    end
  end

  describe "get_challenges/1" do
    test "parses a WS challenge frame with base64url request" do
      challenge = make_challenge()

      frame = %{
        "type" => "challenge",
        "challenge" => %{
          "id" => challenge.id,
          "realm" => challenge.realm,
          "method" => challenge.method,
          "intent" => challenge.intent,
          "request" => challenge.request
        }
      }

      assert {:ok, [parsed]} = Transport.get_challenges(frame)
      assert parsed.id == challenge.id
      assert parsed.request == challenge.request
    end

    test "rejects an empty challenge id" do
      frame = %{
        "type" => "challenge",
        "challenge" => %{
          "id" => "",
          "realm" => "ws.example.com",
          "method" => "tempo",
          "intent" => "charge",
          "request" => @request,
          "description" => 12
        }
      }

      assert {:error, :invalid_challenge} = Transport.get_challenges(frame)
    end

    test "rejects a challenge whose request is a decoded object" do
      frame = %{
        "type" => "challenge",
        "challenge" => %{
          "id" => "ch-1",
          "realm" => "ws.example.com",
          "method" => "tempo",
          "intent" => "charge",
          "request" => %{"amount" => "1000"}
        }
      }

      assert {:error, :invalid_challenge} = Transport.get_challenges(frame)
    end

    test "returns :no_challenges when the challenge object is missing" do
      assert {:error, :no_challenges} = Transport.get_challenges(%{"type" => "challenge"})
    end

    test "returns :malformed_envelope for non-maps" do
      assert {:error, :malformed_envelope} = Transport.get_challenges("nope")
    end

    test "parses JSON-RPC -32042 challenge lists" do
      challenge = make_challenge()
      error = Mcp.payment_required_error(challenge)
      assert {:ok, [parsed]} = Transport.get_challenges(%{"jsonrpc" => "2.0", "id" => 1, "error" => error})
      assert parsed.id == challenge.id
    end
  end

  describe "set_credential/2" do
    test "replaces the request with a Payment authorization credential frame" do
      challenge = make_challenge()
      credential = %Credential{challenge: challenge, payload: %{"type" => "hash"}}

      frame = Transport.set_credential(%{"type" => "message", "data" => %{"jsonrpc" => "2.0"}}, credential)

      assert frame["type"] == "credential"
      assert frame["credential"] == Headers.format_credential(credential)
      assert String.starts_with?(frame["credential"], "Payment ")
    end
  end

  describe "receipt?/1, error?/1, and need_voucher?/1" do
    test "discriminate handshake terminal frames from challenges" do
      assert Transport.receipt?(%{"type" => "receipt", "receipt" => %{}})
      refute Transport.receipt?(%{"type" => "challenge"})
      refute Transport.receipt?("nope")

      assert Transport.error?(%{"type" => "error", "error" => "malformed MPP frame"})
      refute Transport.error?(%{"type" => "receipt"})
      refute Transport.error?(nil)
    end

    test "need_voucher? and voucher_request parse the mpp-rs wire keys" do
      frame = %{
        "type" => "needVoucher",
        "channelId" => "0xabc",
        "requiredCumulative" => "2000",
        "acceptedCumulative" => "1000",
        "deposit" => "5000"
      }

      assert Transport.need_voucher?(frame)
      refute Transport.need_voucher?(%{"type" => "receipt"})
      refute Transport.need_voucher?("nope")

      assert {:ok, request} = Transport.voucher_request(frame)
      assert request.channel_id == "0xabc"
      assert request.required_cumulative == "2000"
      assert {:error, :invalid_need_voucher} = Transport.voucher_request(%{"type" => "needVoucher"})
    end
  end

  describe "Retry" do
    test "defaults match alloy-transport-mpp / alloy-pubsub" do
      state = Retry.new()
      assert state.max_retries == 10
      assert state.retry_interval_ms == 3_000
      assert Retry.handshake_timeout_ms(state) == 30_000
      assert Retry.should_pay?(state)
      assert Retry.reconnect?(state)
    end

    test "capped exponential backoff: 3s base → 3, 6, 12, 24, 30" do
      state = Retry.new()

      {_, state} = Retry.transition(state, :connection_dropped)
      assert Retry.delay_ms(state) == 3_000

      {_, state} = Retry.transition(state, :connection_dropped)
      assert Retry.delay_ms(state) == 6_000

      {_, state} = Retry.transition(state, :connection_dropped)
      assert Retry.delay_ms(state) == 12_000

      {_, state} = Retry.transition(state, :connection_dropped)
      assert Retry.delay_ms(state) == 24_000

      {_, state} = Retry.transition(state, :connection_dropped)
      assert Retry.delay_ms(state) == 30_000
    end

    test "configured base above the 30s cap is preserved" do
      state = Retry.new(retry_interval_ms: 60_000)
      {_, state} = Retry.transition(state, :connection_dropped)
      assert Retry.delay_ms(state) == 60_000
      {_, state} = Retry.transition(state, :connection_dropped)
      assert Retry.delay_ms(state) == 60_000
    end

    test "drop after credential sent is fatal and refuses another payment" do
      state = Retry.new()
      {:continue, state} = Retry.transition(state, :pay_started)
      assert state.pay_count == 1
      {{:arm_receipt_deadline, _ms}, state} = Retry.transition(state, :credential_sent)
      refute Retry.should_pay?(state)

      {{:fatal, :dropped_awaiting_receipt}, state} = Retry.transition(state, :connection_dropped)
      refute Retry.should_pay?(state)
      refute Retry.reconnect?(state)

      {{:fatal, :dropped_awaiting_receipt}, state} = Retry.transition(state, :pay_started)
      assert state.pay_count == 1
    end

    test "socket error before paying is transient and still allows pay" do
      state = Retry.new()
      {{:retry, 3_000}, state} = Retry.transition(state, {:socket_error, :closed})
      assert Retry.should_pay?(state)
      assert Retry.reconnect?(state)
      assert state.attempts == 1
    end

    test "close 1012/1013 are transient; other close codes are fatal" do
      assert Retry.transient_close?(1012)
      assert Retry.transient_close?(1013)
      refute Retry.transient_close?(1000)
      refute Retry.transient_close?(nil)

      {{:retry, _}, _} = Retry.transition(Retry.new(), {:close, 1012})
      {{:fatal, :fatal_close}, _} = Retry.transition(Retry.new(), {:close, 1000})
    end

    test "deterministic MPP failures latch and do not burn the retry budget" do
      for event <- [:malformed_frame, :binary_frame, :handshake_timeout, :provider_error, :server_error] do
        {{:fatal, ^event}, state} = Retry.transition(Retry.new(), event)
        assert state.attempts == 0
        refute Retry.reconnect?(state)
        {{:fatal, ^event}, _} = Retry.transition(state, :connection_dropped)
      end
    end

    test "second challenge while payment is in flight is fatal" do
      {:continue, state} = Retry.transition(Retry.new(), :pay_started)
      {{:fatal, :second_challenge_in_flight}, state} = Retry.transition(state, :challenge)
      refute Retry.should_pay?(state)
    end

    test "a replacement challenge after an unacked credential rolls back and allows re-pay" do
      {:continue, state} = Retry.transition(Retry.new(), :pay_started)
      {{:arm_receipt_deadline, _ms}, state} = Retry.transition(state, :credential_sent)
      {:continue, state} = Retry.transition(state, :challenge)
      assert Retry.should_pay?(state)
      refute state.fatal?
    end

    test "exhausting max_retries latches fatal" do
      state = Retry.new(max_retries: 2)
      {{:retry, _}, state} = Retry.transition(state, :connection_dropped)
      {{:fatal, :max_retries}, state} = Retry.transition(state, :connection_dropped)
      refute Retry.reconnect?(state)
    end

    test "receipt clears awaiting and allows later session vouchers" do
      {:continue, state} = Retry.transition(Retry.new(), :pay_started)
      {{:arm_receipt_deadline, _ms}, state} = Retry.transition(state, :credential_sent)
      {:continue, state} = Retry.transition(state, :receipt)
      assert Retry.should_pay?(state)
      refute state.awaiting_receipt?
    end

    test "a challenge with no payment in flight is continue" do
      assert {:continue, _} = Retry.transition(Retry.new(), :challenge)
    end

    test "pay_started while awaiting a receipt is refused" do
      {:continue, state} = Retry.transition(Retry.new(), :pay_started)
      {{:arm_receipt_deadline, _ms}, state} = Retry.transition(state, :credential_sent)
      {{:fatal, :payment_retry_refused}, state} = Retry.transition(state, :pay_started)
      assert state.pay_count == 1
    end

    test "drop variants while awaiting receipt are all fatal" do
      awaiting = fn ->
        {:continue, state} = Retry.transition(Retry.new(), :pay_started)
        {{:arm_receipt_deadline, _ms}, state} = Retry.transition(state, :credential_sent)
        state
      end

      {{:fatal, :dropped_awaiting_receipt}, _} = Retry.transition(awaiting.(), :server_gone)
      {{:fatal, :dropped_awaiting_receipt}, _} = Retry.transition(awaiting.(), {:socket_error, :econnreset})
      {{:fatal, :dropped_awaiting_receipt}, _} = Retry.transition(awaiting.(), {:close, 1012})
    end

    test "server_gone and socket_error before pay are transient" do
      {{:retry, 3_000}, _} = Retry.transition(Retry.new(), :server_gone)
      {{:retry, 3_000}, _} = Retry.transition(Retry.new(), {:close, 1013})
    end

    test "delay_ms with a huge attempt count stays capped" do
      state = %{Retry.new() | attempts: 40}
      assert Retry.delay_ms(state) == 30_000
    end

    test "drop after a receipt is fatal and refuses another payment" do
      {:continue, state} = Retry.transition(Retry.new(), :pay_started)
      {{:arm_receipt_deadline, _ms}, state} = Retry.transition(state, :credential_sent)
      {:continue, state} = Retry.transition(state, :receipt)
      refute Retry.reconnect?(state)

      for event <- [:connection_dropped, :server_gone, {:socket_error, :closed}, {:close, 1012}, {:close, 1013}] do
        {{:fatal, :dropped_after_payment}, latched} = Retry.transition(state, event)
        refute Retry.should_pay?(latched)
        refute Retry.reconnect?(latched)
        assert latched.attempts == 0
        {{:fatal, :dropped_after_payment}, latched} = Retry.transition(latched, :pay_started)
        assert latched.pay_count == 1
      end
    end

    test "drop after a voucher started is fatal" do
      {:continue, state} = Retry.transition(Retry.new(), :need_voucher)
      {:continue, state} = Retry.transition(state, :credential_sent)
      {:continue, state} = Retry.transition(state, :receipt)
      assert state.pay_count == 0
      {{:fatal, :dropped_after_payment}, _} = Retry.transition(state, :connection_dropped)
    end

    # mpp-rs `receipt_deadline_is_disarmed_by_progress_and_never_extended`
    # (refs/mpp-rs/crates/alloy-transport-mpp/src/ws.rs).
    test "a sent payment credential arms the receipt deadline; data or a voucher request disarms it" do
      refute Retry.receipt_deadline_armed?(Retry.new())
      {:continue, state} = Retry.transition(Retry.new(handshake_timeout_ms: 5_000), :pay_started)
      refute Retry.receipt_deadline_armed?(state)

      {{:arm_receipt_deadline, 5_000}, sent} = Retry.transition(state, :credential_sent)
      assert Retry.receipt_deadline_armed?(sent)

      for event <- [:data, :need_voucher] do
        {:continue, progressing} = Retry.transition(sent, event)
        refute Retry.receipt_deadline_armed?(progressing)
        assert progressing.awaiting_receipt?
        assert {:continue, ^progressing} = Retry.transition(progressing, :receipt_timeout)
      end

      {:continue, settled} = Retry.transition(sent, :receipt)
      refute Retry.receipt_deadline_armed?(settled)
      assert {:continue, ^settled} = Retry.transition(settled, :data)
    end

    test "a receipt that acknowledges nothing re-arms the deadline once and never extends it" do
      {:continue, state} = Retry.transition(Retry.new(handshake_timeout_ms: 5_000), :pay_started)
      {{:arm_receipt_deadline, 5_000}, sent} = Retry.transition(state, :credential_sent)

      # After progress: armed again from now, once.
      {:continue, progressing} = Retry.transition(sent, :data)
      {{:arm_receipt_deadline, 5_000}, final} = Retry.transition(progressing, :unacknowledged_receipt)
      assert Retry.receipt_deadline_armed?(final)
      assert final.awaiting_receipt?
      assert {:continue, ^final} = Retry.transition(final, :unacknowledged_receipt)
      assert {:continue, ^final} = Retry.transition(final, :data)

      # Before any progress: the running deadline stays, and later data no longer disarms it.
      {:continue, final} = Retry.transition(sent, :unacknowledged_receipt)
      assert {:continue, ^final} = Retry.transition(final, :data)
      assert Retry.receipt_deadline_armed?(final)

      assert {:continue, state} = Retry.transition(Retry.new(), :unacknowledged_receipt)
      refute Retry.receipt_deadline_armed?(state)
    end

    test "the timeout while the deadline is armed ends the attempt without another payment" do
      {:continue, state} = Retry.transition(Retry.new(), :pay_started)
      {{:arm_receipt_deadline, _ms}, sent} = Retry.transition(state, :credential_sent)
      {:continue, final} = Retry.transition(sent, :unacknowledged_receipt)

      for armed <- [sent, final] do
        {{:fatal, :receipt_timeout}, latched} = Retry.transition(armed, :receipt_timeout)
        refute Retry.should_pay?(latched)
        refute Retry.reconnect?(latched)
        refute Retry.receipt_deadline_armed?(latched)
        {{:fatal, :receipt_timeout}, latched} = Retry.transition(latched, :pay_started)
        assert latched.pay_count == 1
      end

      assert {:continue, _state} = Retry.transition(Retry.new(), :receipt_timeout)
    end

    test "a replacement challenge clears the deadline and a voucher send does not arm it" do
      {:continue, state} = Retry.transition(Retry.new(), :pay_started)
      {{:arm_receipt_deadline, _ms}, sent} = Retry.transition(state, :credential_sent)

      {:continue, replaced} = Retry.transition(sent, :challenge)
      refute Retry.receipt_deadline_armed?(replaced)

      {:continue, voucher} = Retry.transition(sent, :need_voucher)
      {:continue, voucher} = Retry.transition(voucher, :credential_sent)
      refute Retry.receipt_deadline_armed?(voucher)
      {{:arm_receipt_deadline, _ms}, voucher} = Retry.transition(voucher, :unacknowledged_receipt)
      {{:fatal, :receipt_timeout}, _latched} = Retry.transition(voucher, :receipt_timeout)
    end

    test "a challenge for a settled push credential before progress latches payment_outcome_unknown" do
      challenge = %Challenge{id: "c", realm: "r", method: "tempo", intent: "charge", request: "e30"}

      for payload <- [%{"type" => "hash", "hash" => "0xabc"}, %{"type" => "zone", "hash" => "0xdef"}],
          credential <- [payload, %Credential{challenge: challenge, payload: payload}] do
        {:continue, state} = Retry.transition(Retry.new(), :pay_started)
        {{:arm_receipt_deadline, _ms}, sent} = Retry.transition(state, {:credential_sent, credential})

        {{:fatal, :payment_outcome_unknown}, latched} = Retry.transition(sent, :challenge)
        refute Retry.should_pay?(latched)
        refute Retry.reconnect?(latched)
        {{:fatal, :payment_outcome_unknown}, _} = Retry.transition(latched, :pay_started)

        # An unacknowledged receipt before any progress keeps it unprogressed.
        {:continue, final} = Retry.transition(sent, :unacknowledged_receipt)
        {:continue, final} = Retry.transition(final, :data)
        {{:fatal, :payment_outcome_unknown}, _} = Retry.transition(final, :challenge)
      end
    end

    test "a challenge after progress on a settled push credential continues" do
      push = %{"type" => "hash", "hash" => "0xabc"}

      for progress <- [:data, :need_voucher] do
        {:continue, state} = Retry.transition(Retry.new(), :pay_started)
        {{:arm_receipt_deadline, _ms}, sent} = Retry.transition(state, {:credential_sent, push})
        {:continue, progressed} = Retry.transition(sent, progress)
        assert {:continue, _} = Retry.transition(progressed, :challenge)

        # Progress carries across an unacknowledged receipt (mpp-rs Final { progressed: true }).
        {{:arm_receipt_deadline, _ms}, final} = Retry.transition(progressed, :unacknowledged_receipt)
        assert {:continue, replaced} = Retry.transition(final, :challenge)
        refute replaced.fatal?
        refute replaced.settled_push_pending?
        refute replaced.payment_progressed?
      end
    end

    test "a challenge for a pull credential, or after the push receipt, continues and allows re-pay" do
      for credential <- [%{"type" => "transaction", "signature" => "0x1"}, %{"type" => "proof"}, %{}] do
        {:continue, state} = Retry.transition(Retry.new(), :pay_started)
        {{:arm_receipt_deadline, _ms}, sent} = Retry.transition(state, {:credential_sent, credential})
        {:continue, replaced} = Retry.transition(sent, :challenge)
        assert Retry.should_pay?(replaced)
      end

      {:continue, state} = Retry.transition(Retry.new(), :pay_started)
      {{:arm_receipt_deadline, _ms}, sent} = Retry.transition(state, {:credential_sent, %{"type" => "hash"}})
      {:continue, progressed} = Retry.transition(sent, :data)
      {:continue, settled} = Retry.transition(progressed, :receipt)
      refute settled.settled_push_pending?
      refute settled.payment_progressed?
      assert {:continue, next} = Retry.transition(settled, :challenge)
      assert Retry.should_pay?(next)
    end

    test "a receipt event is checked against the pending challenge" do
      challenge = %Challenge{id: "c", realm: "r", method: "tempo", intent: "charge", request: "e30"}
      {:continue, state} = Retry.transition(Retry.new(), :pay_started)
      {{:arm_receipt_deadline, _ms}, sent} = Retry.transition(state, :credential_sent)

      good = %{"status" => "success", "reference" => "0xabc", "method" => "Tempo"}
      assert Retry.acknowledges_payment?(good, challenge)
      assert Retry.acknowledges_payment?(MPP.Receipt.new(method: "tempo", reference: "0xabc"), challenge)

      {:continue, settled} = Retry.transition(sent, {:receipt, good, challenge})
      refute settled.awaiting_receipt?

      for receipt <- [
            %{},
            Map.put(good, "status", "failed"),
            Map.put(good, "method", "stripe"),
            Map.delete(good, "reference"),
            Map.put(good, "reference", 1)
          ] do
        refute Retry.acknowledges_payment?(receipt, challenge)
        {:continue, pending} = Retry.transition(sent, {:receipt, receipt, challenge})
        assert pending.awaiting_receipt?
        assert pending.receipt_deadline == :final
        refute Retry.should_pay?(pending)
      end

      refute Retry.acknowledges_payment?("receipt", challenge)
      {{:fatal, :malformed_frame}, _latched} = Retry.transition(sent, {:receipt, "receipt", challenge})
      {{:fatal, :malformed_frame}, _latched} = Retry.transition(Retry.new(), {:receipt, nil, challenge})
    end

    # mpp-rs checks the method only while a payment is pending
    # (refs/mpp-rs/crates/alloy-transport-mpp/src/ws.rs handle_text Receipt).
    test "a receipt for a voucher sent after a settled payment needs no acknowledgement" do
      challenge = %Challenge{id: "c", realm: "r", method: "tempo", intent: "session", request: "e30"}
      fresh = Retry.new()
      assert {:continue, ^fresh} = Retry.transition(fresh, {:receipt, %{}, challenge})

      {:continue, state} = Retry.transition(fresh, :pay_started)
      {{:arm_receipt_deadline, _ms}, state} = Retry.transition(state, :credential_sent)
      {:continue, state} = Retry.transition(state, :receipt)
      {:continue, state} = Retry.transition(state, :need_voucher)
      {:continue, state} = Retry.transition(state, :credential_sent)
      assert state.awaiting_receipt?
      refute Retry.receipt_deadline_armed?(state)

      {:continue, settled} = Retry.transition(state, {:receipt, %{"action" => "voucher"}, challenge})
      refute settled.awaiting_receipt?
      assert Retry.should_pay?(settled)
    end

    test "a receipt does not clear provider work that is still running" do
      {:continue, paying} = Retry.transition(Retry.new(), :pay_started)
      {:continue, paying} = Retry.transition(paying, :receipt)
      assert paying.payment_in_flight?
      {{:fatal, :payment_retry_refused}, _latched} = Retry.transition(paying, :pay_started)

      {:continue, vouching} = Retry.transition(Retry.new(), :need_voucher)
      {:continue, vouching} = Retry.transition(vouching, :receipt)
      assert vouching.voucher_in_flight?
      {{:fatal, :second_voucher_in_flight}, _latched} = Retry.transition(vouching, :need_voucher)
    end

    test "a server error clears what was pending" do
      {:continue, state} = Retry.transition(Retry.new(), :pay_started)
      {{:arm_receipt_deadline, _ms}, sent} = Retry.transition(state, :credential_sent)
      {{:fatal, :server_error}, latched} = Retry.transition(sent, :server_error)

      refute latched.awaiting_receipt?
      assert latched.receipt_deadline == :off
      refute Retry.should_pay?(latched)
    end

    test "payments per connection are capped at max_payments (default 3)" do
      pay = fn state ->
        {:continue, state} = Retry.transition(state, :pay_started)
        {{:arm_receipt_deadline, _ms}, state} = Retry.transition(state, :credential_sent)
        {:continue, state} = Retry.transition(state, :receipt)
        state
      end

      state = Retry.new()
      assert state.max_payments == 3
      state = state |> pay.() |> pay.() |> pay.()
      assert state.pay_count == 3
      refute Retry.should_pay?(state)
      {{:fatal, :payment_limit}, state} = Retry.transition(state, :pay_started)
      assert state.pay_count == 3

      state = pay.(Retry.new(max_payments: 1))
      {{:fatal, :payment_limit}, _} = Retry.transition(state, :pay_started)
    end

    test "needVoucher while a voucher is in flight is fatal" do
      {:continue, state} = Retry.transition(Retry.new(), :need_voucher)
      assert state.voucher_in_flight?
      refute Retry.should_pay?(state)

      {{:fatal, :second_voucher_in_flight}, state} = Retry.transition(state, :need_voucher)
      refute Retry.should_pay?(state)
      {{:fatal, :second_voucher_in_flight}, _} = Retry.transition(state, :pay_started)
    end

    test "voucher send awaits receipt and a later receipt allows another voucher" do
      {:continue, state} = Retry.transition(Retry.new(), :need_voucher)
      {:continue, state} = Retry.transition(state, :credential_sent)
      assert state.awaiting_receipt?
      refute state.voucher_in_flight?
      refute Retry.should_pay?(state)

      {:continue, state} = Retry.transition(state, :receipt)
      assert Retry.should_pay?(state)
      {:continue, state} = Retry.transition(state, :need_voucher)
      assert state.voucher_in_flight?
    end

    test "pay_started while a voucher is in flight is refused" do
      {:continue, state} = Retry.transition(Retry.new(), :need_voucher)
      {{:fatal, :payment_retry_refused}, state} = Retry.transition(state, :pay_started)
      assert state.pay_count == 0
    end
  end

  describe "check_url/1 (HTTPS-only mode)" do
    test "passes wss and ws to a loopback host" do
      assert :ok = Transport.check_url("wss://ws.example.com/socket")
      assert :ok = Transport.check_url("ws://localhost:4000/socket")
      assert :ok = Transport.check_url("ws://127.0.0.1/socket")
      assert :ok = Transport.check_url(URI.parse("ws://[::1]:4000/socket"))
    end

    test "refuses ws and http to any other host" do
      assert {:error, {:https_required, "ws://ws.example.com"}} = Transport.check_url("ws://ws.example.com/socket")
      assert {:error, {:https_required, "ws://10.0.0.1:4000"}} = Transport.check_url("WS://10.0.0.1:4000/socket")
      assert {:error, {:https_required, "http://ws.example.com"}} = Transport.check_url("http://ws.example.com/")
    end
  end

  describe "Retry.new/1 with require_https" do
    test "a plain ws URL outside loopback never pays and never reconnects" do
      state = Retry.new(require_https: true, url: "ws://ws.example.com/socket")

      refute Retry.should_pay?(state)
      refute Retry.reconnect?(state)
      assert {{:fatal, :https_required}, state} = Retry.transition(state, :challenge)
      assert {{:fatal, :https_required}, state} = Retry.transition(state, :pay_started)
      assert {{:fatal, :https_required}, state} = Retry.transition(state, :connection_dropped)
      assert state.pay_count == 0
      refute state.payment_in_flight?
    end

    test "a loopback URL with a port outside 0..65535 never pays" do
      for url <- ["ws://localhost:65536", "http://localhost:65536", %URI{scheme: "ws", host: "127.0.0.1", port: -1}] do
        state = Retry.new(require_https: true, url: url)
        refute Retry.should_pay?(state)
        assert {{:fatal, :https_required}, _state} = Retry.transition(state, :pay_started)
        assert {:error, {:https_required, _origin}} = Transport.check_url(url)
      end
    end

    test "wss and loopback ws URLs pay as usual" do
      for url <- ["wss://ws.example.com/socket", "ws://127.0.0.1:4000/socket", URI.parse("ws://localhost/socket")] do
        state = Retry.new(require_https: true, url: url)
        assert Retry.should_pay?(state)
        assert {:continue, state} = Retry.transition(state, :pay_started)
        assert state.pay_count == 1
      end
    end

    test "is off by default: a plain ws URL pays" do
      for opts <- [[], [url: "ws://ws.example.com/socket"], [require_https: false, url: "ws://ws.example.com/socket"]] do
        assert {:continue, _state} = Retry.transition(Retry.new(opts), :pay_started)
      end
    end

    test "needs :url and a boolean" do
      assert_raise ArgumentError, ~r/:require_https needs :url/, fn -> Retry.new(require_https: true) end
      assert_raise ArgumentError, ~r/:require_https needs :url/, fn -> Retry.new(require_https: true, url: nil) end

      assert_raise ArgumentError, ~r/Retry.new\/1 :require_https must be a boolean/, fn ->
        Retry.new(require_https: 1, url: "wss://ws.example.com")
      end
    end
  end
end
