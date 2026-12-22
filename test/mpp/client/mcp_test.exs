defmodule MPP.Client.MCPTest do
  use ExUnit.Case, async: true

  alias MPP.Challenge
  alias MPP.Client.Budget
  alias MPP.Client.MCP, as: ClientMCP
  alias MPP.Client.MultiProvider
  alias MPP.Client.PaymentLimitExceededError
  alias MPP.Client.PaymentOutcomeUnknownError
  alias MPP.Client.PaymentProvider
  alias MPP.Client.Providers.Tempo
  alias MPP.Client.Transport.MCP, as: ClientTransportMCP
  alias MPP.Credential
  alias MPP.Demo.Method, as: DemoMethod
  alias MPP.Intents.Charge
  alias MPP.Mcp

  @secret_key "test-secret-key-for-mcp-client-x"
  @realm "api.example.com"
  @request "eyJhbW91bnQiOiIxMDAwIiwiY3VycmVuY3kiOiJ1c2QifQ"

  defmodule DemoProvider do
    @moduledoc false
    use PaymentProvider

    @impl PaymentProvider
    def supports?(method, intent, _config), do: method == "demo" and intent == "charge"

    @impl PaymentProvider
    def pay(challenge, config) do
      if pid = config[:test_pid], do: send(pid, {:paid, challenge.method, challenge.id})

      {:ok, %Credential{challenge: challenge, payload: %{"token" => "demo-token"}, source: nil}}
    end
  end

  defmodule TempoProvider do
    @moduledoc false
    use PaymentProvider

    @impl PaymentProvider
    def supports?(method, intent, _config), do: method == "tempo" and intent == "charge"

    @impl PaymentProvider
    def pay(challenge, config) do
      if pid = config[:test_pid], do: send(pid, {:paid, challenge.method})

      {:ok, %Credential{challenge: challenge, payload: %{"type" => "hash"}, source: nil}}
    end
  end

  defmodule StripeProvider do
    @moduledoc false
    use PaymentProvider

    @impl PaymentProvider
    def supports?(method, intent, _config), do: method == "stripe" and intent == "charge"

    @impl PaymentProvider
    def pay(challenge, config) do
      if pid = config[:test_pid], do: send(pid, {:paid, challenge.method})

      {:ok, %Credential{challenge: challenge, payload: %{"spt" => "spt_test"}, source: nil}}
    end
  end

  defmodule FailingProvider do
    @moduledoc false
    use PaymentProvider

    @impl PaymentProvider
    def supports?(_method, _intent, _config), do: true

    @impl PaymentProvider
    def pay(_challenge, _config), do: {:error, :payment_failed}
  end

  defp make_challenge(method) do
    Challenge.create(
      [realm: @realm, method: method, intent: "charge", request: @request],
      @secret_key
    )
  end

  defp json_rpc_request(id \\ "req-1") do
    %{
      "jsonrpc" => "2.0",
      "id" => id,
      "method" => "tools/call",
      "params" => %{"name" => "premium_lookup", "arguments" => %{"query" => "alpha"}}
    }
  end

  defp server_config(overrides \\ []) do
    [
      secret_key: @secret_key,
      realm: @realm,
      method: DemoMethod,
      amount: "1000",
      currency: "usd",
      store: false
    ]
    |> Keyword.merge(overrides)
    |> Mcp.init()
  end

  defp paid_handler do
    fn request ->
      send(self(), {:handled, request["id"]})
      %{"content" => [%{"type" => "text", "text" => "premium data"}]}
    end
  end

  defp local_server(config \\ server_config()) do
    handler = paid_handler()
    fn request -> Mcp.call(request, config, handler) end
  end

  describe "new/1" do
    test "requires a provider" do
      assert_raise ArgumentError, ~r/:provider/, fn ->
        ClientMCP.new([])
      end
    end

    test "accepts a MultiProvider, a tuple, and a bare module" do
      multi = MultiProvider.new([{DemoProvider, %{}}])

      assert %ClientMCP{} = ClientMCP.new(provider: multi)
      assert %ClientMCP{} = ClientMCP.new(provider: {DemoProvider, %{}})
      assert %ClientMCP{} = ClientMCP.new(provider: DemoProvider)
    end

    test "rejects an invalid selection policy" do
      assert_raise ArgumentError, ~r/:selection/, fn ->
        ClientMCP.new(provider: DemoProvider, selection: :newest)
      end
    end

    test "accepts :server_order, accept-payment, and function selection policies" do
      assert %ClientMCP{selection: :server_order} = ClientMCP.new(provider: DemoProvider, selection: :server_order)

      assert %ClientMCP{selection: {:accept_payment, [{"demo", "charge", 1.0}]}} =
               ClientMCP.new(provider: DemoProvider, selection: {:accept_payment, [{"demo", "charge", 1.0}]})

      fun = fn challenges -> Enum.reverse(challenges) end
      assert %ClientMCP{selection: ^fun} = ClientMCP.new(provider: DemoProvider, selection: fun)
    end

    test "rejects a non-function approval hook" do
      assert_raise ArgumentError, ~r/on_payment_required/, fn ->
        ClientMCP.new(provider: DemoProvider, on_payment_required: :yes)
      end
    end
  end

  describe "passthrough" do
    test "returns a non-payment JSON-RPC result without paying" do
      send_fun = fn request ->
        send(self(), {:sent, request})
        %{"jsonrpc" => "2.0", "id" => request["id"], "result" => %{"content" => []}}
      end

      client = ClientMCP.new(provider: {DemoProvider, %{test_pid: self()}})

      assert {:ok, %{"result" => %{"content" => []}}} =
               ClientMCP.call(client, json_rpc_request(), send_fun)

      assert_received {:sent, _}
      refute_received {:paid, _, _}
    end

    test "returns a non-payment JSON-RPC error without paying" do
      send_fun = fn request ->
        %{"jsonrpc" => "2.0", "id" => request["id"], "error" => %{"code" => -32_000, "message" => "boom"}}
      end

      client = ClientMCP.new(provider: DemoProvider)

      assert {:ok, %{"error" => %{"code" => -32_000}}} =
               ClientMCP.call(client, json_rpc_request(), send_fun)
    end
  end

  describe "end-to-end against the local MPP MCP server" do
    test "pays the selected challenge and retries the original tool call once" do
      client = ClientMCP.new(provider: {DemoProvider, %{test_pid: self()}})
      request = json_rpc_request()

      assert {:ok, response} = ClientMCP.call(client, request, local_server())

      assert response["jsonrpc"] == "2.0"
      assert response["id"] == "req-1"
      assert response["result"]["content"] == [%{"type" => "text", "text" => "premium data"}]
      assert response["result"]["_meta"][Mcp.receipt_meta_key()]["status"] == "success"
      assert response["result"]["_meta"][Mcp.receipt_meta_key()]["method"] == "demo"

      assert_received {:paid, "demo", _id}
      assert_received {:handled, "req-1"}
      refute_received {:paid, _, _}
      refute_received {:handled, _}
    end

    test "decline after selection performs neither payment nor retry" do
      hook = fn challenge ->
        send(self(), {:approval, challenge.method})
        false
      end

      client =
        ClientMCP.new(
          provider: {DemoProvider, %{test_pid: self()}},
          on_payment_required: hook
        )

      assert {:error, :payment_declined} = ClientMCP.call(client, json_rpc_request(), local_server())

      assert_received {:approval, "demo"}
      refute_received {:paid, _, _}
      refute_received {:handled, _}
    end
  end

  describe "approval callback timing" do
    test "invokes approval after selection and before payment with the selected challenge" do
      tempo = make_challenge("tempo")
      stripe = make_challenge("stripe")
      error = Mcp.payment_required_error([tempo, stripe])

      send_fun = fn request ->
        send(self(), {:sent, get_in(request, ["params", "_meta"])})

        if get_in(request, ["params", "_meta", Mcp.credential_meta_key()]) do
          %{"jsonrpc" => "2.0", "id" => request["id"], "result" => %{"ok" => true}}
        else
          %{"jsonrpc" => "2.0", "id" => request["id"], "error" => error}
        end
      end

      hook = fn challenge ->
        send(self(), {:approval, challenge.method})
        true
      end

      client =
        ClientMCP.new(
          provider: MultiProvider.new([{TempoProvider, %{test_pid: self()}}, {StripeProvider, %{test_pid: self()}}]),
          accept_payment: [{"stripe", "charge", 1.0}, {"tempo", "charge", 0.1}],
          on_payment_required: hook
        )

      assert {:ok, %{"result" => %{"ok" => true}}} = ClientMCP.call(client, json_rpc_request(), send_fun)

      cred_key = Mcp.credential_meta_key()
      assert_received {:sent, nil}
      assert_received {:approval, "stripe"}
      assert_received {:paid, "stripe"}
      assert_received {:sent, %{^cred_key => _}}
      refute_received {:paid, "tempo"}
      refute_received {:approval, "tempo"}
    end

    test "per-call nil bypasses the configured approval hook" do
      tempo = make_challenge("tempo")

      send_fun = fn request ->
        if get_in(request, ["params", "_meta", Mcp.credential_meta_key()]) do
          %{"jsonrpc" => "2.0", "id" => request["id"], "result" => %{"ok" => true}}
        else
          %{"jsonrpc" => "2.0", "id" => request["id"], "error" => Mcp.payment_required_error(tempo)}
        end
      end

      hook = fn _challenge ->
        send(self(), :config_hook)
        false
      end

      client = ClientMCP.new(provider: {TempoProvider, %{test_pid: self()}}, on_payment_required: hook)

      assert {:ok, %{"result" => %{"ok" => true}}} =
               ClientMCP.call(client, json_rpc_request(), send_fun, on_payment_required: nil)

      refute_received :config_hook
      assert_received {:paid, "tempo"}
    end

    test "custom selection policy can prefer a later offer" do
      tempo = make_challenge("tempo")
      stripe = make_challenge("stripe")

      send_fun = fn request ->
        if get_in(request, ["params", "_meta", Mcp.credential_meta_key()]) do
          %{"jsonrpc" => "2.0", "id" => request["id"], "result" => %{"ok" => true}}
        else
          %{"jsonrpc" => "2.0", "id" => request["id"], "error" => Mcp.payment_required_error([tempo, stripe])}
        end
      end

      client =
        ClientMCP.new(
          provider: MultiProvider.new([{TempoProvider, %{test_pid: self()}}, {StripeProvider, %{test_pid: self()}}]),
          selection: fn challenges -> Enum.reverse(challenges) end
        )

      assert {:ok, %{"result" => %{"ok" => true}}} = ClientMCP.call(client, json_rpc_request(), send_fun)
      assert_received {:paid, "stripe"}
      refute_received {:paid, "tempo"}
    end

    test "does not invoke approval when no provider supports the offers" do
      error = Mcp.payment_required_error(make_challenge("tempo"))

      send_fun = fn request ->
        %{"jsonrpc" => "2.0", "id" => request["id"], "error" => error}
      end

      hook = fn _challenge ->
        send(self(), :approval)
        true
      end

      client = ClientMCP.new(provider: MultiProvider.new([]), on_payment_required: hook)

      assert {:error, {:no_supported_challenge, message}} = ClientMCP.call(client, json_rpc_request(), send_fun)
      assert message == "No method found for challenges: tempo.charge. Available: none"

      refute_received :approval
    end

    test "names why the provider declined each offer, under the spending gate it selects with" do
      error = Mcp.payment_required_error(make_challenge("tempo"))
      send_fun = fn request -> %{"jsonrpc" => "2.0", "id" => request["id"], "error" => error} end

      config = %{private_key: String.duplicate("11", 32), rpc_url: "https://rpc.invalid", expected_chain_id: 42_431}

      for {opts, config, reason} <- [
            {[], Map.put(config, :currencies, ["0xabc"]), "currency usd is not one of the client's currencies: 0xabc"},
            {[max_payment: {"1", "USD"}], config, "the challenge names no chain, which a spending limit requires"}
          ] do
        client = ClientMCP.new([provider: {Tempo, config}] ++ opts)

        assert {:error, {:no_supported_challenge, message}} = ClientMCP.call(client, json_rpc_request(), send_fun)

        assert message ==
                 "No method found for challenges: tempo.charge. Available: tempo.charge, tempo.subscription. " <>
                   "Rejected: tempo.charge: " <> reason
      end
    end
  end

  describe "zero-amount Tempo proof realm" do
    @chain_id 42_431

    test "refuses a proof when the realm is not listed as trusted" do
      client = ClientMCP.new(provider: {Tempo, tempo_config()})

      assert {:error, {:untrusted_proof_realm, @realm, nil}} =
               ClientMCP.call(client, json_rpc_request(), proof_server())

      refute_received {:credential_sent, _}
    end

    test "ignores a :request_url left in the provider config" do
      config = Map.put(tempo_config(), :request_url, "https://#{@realm}/mcp")
      client = ClientMCP.new(provider: {Tempo, config})

      assert {:error, {:untrusted_proof_realm, @realm, nil}} =
               ClientMCP.call(client, json_rpc_request(), proof_server())

      refute_received {:credential_sent, _}
    end

    test "signs a proof for a realm listed as trusted" do
      stub_chain_id()
      config = Map.put(tempo_config(), :trusted_tempo_proof_realms, [@realm])
      client = ClientMCP.new(provider: {Tempo, config})

      assert {:ok, %{"result" => %{"content" => []}}} =
               ClientMCP.call(client, json_rpc_request(), proof_server())

      assert_received {:credential_sent, %{"payload" => %{"type" => "proof"}}}
    end
  end

  describe "errors and malformed envelopes" do
    test "returns the provider error when payment fails" do
      error = Mcp.payment_required_error(make_challenge("tempo"))

      send_fun = fn request ->
        %{"jsonrpc" => "2.0", "id" => request["id"], "error" => error}
      end

      client = ClientMCP.new(provider: FailingProvider)

      assert {:error, :payment_failed} = ClientMCP.call(client, json_rpc_request(), send_fun)
    end

    # The credential was sent, so the payment may have settled (mppx #1043).
    test "a paid send that fails without a response is an unknown payment outcome" do
      error = Mcp.payment_required_error(make_challenge("tempo"))

      failures = [
        {fn -> raise "socket closed" end, &match?(%RuntimeError{message: "socket closed"}, &1)},
        {fn -> exit(:timeout) end, &(&1 == {:exit, :timeout})},
        {fn -> throw(:gone) end, &(&1 == {:throw, :gone})},
        {fn -> {:error, :closed} end, &(&1 == {:error, :closed})},
        {fn -> %RuntimeError{message: "returned"} end, &match?(%RuntimeError{message: "returned"}, &1)}
      ]

      for {fail, expected?} <- failures do
        send_fun = fn request ->
          if ClientTransportMCP.credential?(request),
            do: fail.(),
            else: %{"jsonrpc" => "2.0", "id" => request["id"], "error" => error}
        end

        client = ClientMCP.new(provider: {TempoProvider, %{test_pid: self()}})

        assert {:error, %PaymentOutcomeUnknownError{} = unknown} = ClientMCP.call(client, json_rpc_request(), send_fun)
        assert unknown.challenge.method == "tempo"
        assert unknown.credential.challenge == unknown.challenge
        assert unknown.transaction_hash == nil
        assert expected?.(unknown.cause)

        assert_received {:paid, "tempo"}
        refute_received {:paid, _}
      end
    end

    test "a credential that cannot be attached was never sent" do
      error = Mcp.payment_required_error(make_challenge("tempo"))
      request = put_in(json_rpc_request(), ["params", "_meta"], "not-a-map")
      test_pid = self()

      send_fun = fn request ->
        send(test_pid, :sent)
        %{"jsonrpc" => "2.0", "id" => request["id"], "error" => error}
      end

      client = ClientMCP.new(provider: TempoProvider)

      assert_raise BadMapError, fn -> ClientMCP.call(client, request, send_fun) end
      assert_received :sent
      refute_received :sent
    end

    test "a first send that fails stays the caller's failure" do
      client = ClientMCP.new(provider: {TempoProvider, %{test_pid: self()}})

      assert {:error, :malformed_envelope} = ClientMCP.call(client, json_rpc_request(), fn _request -> :closed end)
      assert_raise RuntimeError, "down", fn -> ClientMCP.call(client, json_rpc_request(), fn _ -> raise "down" end) end
      refute_received {:paid, _}
    end

    test "returns :no_challenges for a -32042 envelope with no challenge list" do
      send_fun = fn request ->
        %{
          "jsonrpc" => "2.0",
          "id" => request["id"],
          "error" => %{"code" => Mcp.payment_required_code(), "message" => "Payment Required"}
        }
      end

      client = ClientMCP.new(provider: DemoProvider)

      assert {:error, :no_challenges} = ClientMCP.call(client, json_rpc_request(), send_fun)
    end

    test "a first response that is not a JSON-RPC map is :malformed_envelope; after a payment the outcome is unknown" do
      client = ClientMCP.new(provider: {TempoProvider, %{test_pid: self()}})

      assert {:error, :malformed_envelope} =
               ClientMCP.call(client, json_rpc_request(), fn _request -> "not-json-rpc" end)

      refute_received {:paid, _}

      send_fun = fn request ->
        if get_in(request, ["params", "_meta", Mcp.credential_meta_key()]) do
          :not_a_map
        else
          %{"jsonrpc" => "2.0", "id" => request["id"], "error" => Mcp.payment_required_error(make_challenge("tempo"))}
        end
      end

      assert {:error, %PaymentOutcomeUnknownError{cause: :not_a_map}} =
               ClientMCP.call(client, json_rpc_request(), send_fun)

      assert_received {:paid, "tempo"}
    end

    test "retries only once and returns a second payment-required response" do
      error = Mcp.payment_required_error(make_challenge("tempo"))

      send_fun = fn request ->
        send(self(), {:sent, Map.has_key?(request["params"]["_meta"] || %{}, Mcp.credential_meta_key())})
        %{"jsonrpc" => "2.0", "id" => request["id"], "error" => error}
      end

      client = ClientMCP.new(provider: {TempoProvider, %{test_pid: self()}})

      assert {:ok, %{"error" => %{"code" => -32_042}}} = ClientMCP.call(client, json_rpc_request(), send_fun)
      assert_received {:sent, false}
      assert_received {:paid, "tempo"}
      assert_received {:sent, true}
      refute_received {:paid, _}
      refute_received {:sent, _}
    end

    test "pays a -32043 re-challenge once, fires approval on every payment, then surfaces the terminal response" do
      required = Mcp.payment_required_error(make_challenge("tempo"))
      failed = Mcp.verification_failed_error(make_challenge("tempo"), MPP.Errors.new(:verification_failed, "stale"))
      terminal = %{"jsonrpc" => "2.0", "id" => "req-1", "result" => %{"ok" => true}}

      send_fun = fn request ->
        paid? = get_in(request, ["params", "_meta", Mcp.credential_meta_key()]) != nil
        send(self(), {:sent, paid?})

        cond do
          not paid? ->
            %{"jsonrpc" => "2.0", "id" => request["id"], "error" => required}

          not Process.get(:paid_once, false) ->
            Process.put(:paid_once, true)
            %{"jsonrpc" => "2.0", "id" => request["id"], "error" => failed}

          true ->
            terminal
        end
      end

      hook = fn challenge ->
        send(self(), {:approval, challenge.method})
        true
      end

      client =
        ClientMCP.new(
          provider: {TempoProvider, %{test_pid: self()}},
          on_payment_required: hook
        )

      assert {:ok, ^terminal} = ClientMCP.call(client, json_rpc_request(), send_fun)

      assert_received {:sent, false}
      assert_received {:approval, "tempo"}
      assert_received {:paid, "tempo"}
      assert_received {:sent, true}
      assert_received {:approval, "tempo"}
      assert_received {:paid, "tempo"}
      assert_received {:sent, true}
      refute_received {:paid, _}
      refute_received {:approval, _}
    end

    test "payment-expired answering a caller credential permits a fresh payment" do
      original = %Credential{challenge: make_challenge("stripe"), payload: %{"spt" => "caller"}}
      attached = ClientTransportMCP.set_credential(json_rpc_request(), original)
      offer = make_challenge("demo")
      expired = Mcp.verification_failed_error(offer, MPP.Errors.new(:payment_expired, "expired"))
      client = ClientMCP.new(provider: {DemoProvider, %{test_pid: self()}})

      send_fun = fn
        ^attached ->
          %{"error" => expired}

        paid ->
          assert {:ok, %Credential{challenge: ^offer}} = ClientTransportMCP.get_credential(paid)
          %{"result" => "paid"}
      end

      assert {:ok, %{"result" => "paid"}} = ClientMCP.call(client, attached, send_fun)
      assert_received {:paid, "demo", _}
      refute_received {:paid, _, _}
    end

    test "a failed payment-expired resend preserves the credential and cause" do
      challenge = make_challenge("demo")
      expired = Mcp.verification_failed_error(challenge, MPP.Errors.new(:payment_expired, "expired"))
      request = json_rpc_request()
      client = ClientMCP.new(provider: {DemoProvider, %{test_pid: self()}})

      for cause <- [RuntimeError.exception("connection lost"), :closed] do
        send_fun = fn
          ^request ->
            Mcp.payment_required_error(challenge)

          paid ->
            case Process.put({:paid_request, cause}, paid) do
              nil ->
                send(self(), ClientTransportMCP.get_credential(paid))
                %{"error" => expired}

              ^paid ->
                if is_exception(cause), do: raise(cause), else: cause
            end
        end

        assert {:error, %PaymentOutcomeUnknownError{cause: ^cause, challenge: ^challenge, credential: credential}} =
                 ClientMCP.call(client, request, send_fun)

        assert_received {:ok, ^credential}
        assert_received {:paid, "demo", _}
        refute_received {:paid, _, _}
      end
    end

    test "payment-expired resends after expiry without another approval or budget debit" do
      expires = DateTime.utc_now() |> DateTime.add(500, :millisecond) |> DateTime.to_iso8601()
      challenge = %{make_challenge("demo") | expires: expires}
      Process.send_after(self(), :expired, 510)
      required = Mcp.payment_required_error(challenge)
      expired = Mcp.verification_failed_error(challenge, MPP.Errors.new(:payment_expired, "expired"))
      terminal = Mcp.verification_failed_error(challenge, MPP.Errors.new(:verification_failed, "failed"))
      budget = start_supervised!({Budget, total: %{network: "demo", asset: "usd", amount: 1_000}})

      client =
        ClientMCP.new(
          provider: {DemoProvider, %{test_pid: self()}},
          budget: budget,
          on_payment_required: fn _challenge ->
            send(self(), :approved)
            true
          end
        )

      request = json_rpc_request()

      send_fun = fn
        ^request ->
          required

        paid ->
          case Process.put(:paid_request, paid) do
            nil ->
              assert_receive :expired, 2000
              assert {:error, :challenge_expired} = MPP.Client.Spend.check(client.spend, challenge)
              %{"error" => expired}

            ^paid ->
              terminal
          end
      end

      assert {:ok, ^terminal} = ClientMCP.call(client, request, send_fun)
      assert Budget.spent(budget).amount == 1_000
      assert_received :approved
      refute_received :approved
      assert_received {:paid, "demo", _}
      refute_received {:paid, _, _}
    end

    test "payment-expired returns a different offer unchanged, including a changed challenge with the same id" do
      challenge = make_challenge("demo")
      client = ClientMCP.new(provider: {DemoProvider, %{test_pid: self()}})
      request = json_rpc_request()

      for offer <- [[%{challenge | id: "other"}], [%{challenge | realm: "other.example"}], []] do
        expired = Mcp.verification_failed_error(offer, MPP.Errors.new(:payment_expired, "expired"))
        response = %{"error" => expired}

        send_fun = fn
          ^request ->
            Mcp.payment_required_error(challenge)

          _paid ->
            send(self(), :sent)
            response
        end

        assert {:ok, ^response} = ClientMCP.call(client, request, send_fun)
        assert_received :sent
        refute_received :sent
        assert_received {:paid, "demo", _}
        refute_received {:paid, _, _}
      end
    end

    test "payment-expired in result metadata permits an unchanged resend" do
      challenge = make_challenge("demo")
      expired = Mcp.verification_failed_error(challenge, MPP.Errors.new(:payment_expired, "expired"))
      response = %{"result" => %{"_meta" => %{Mcp.payment_required_meta_key() => expired["data"]}}}
      assert ClientTransportMCP.payment_expired?(response)
      request = json_rpc_request()

      send_fun = fn
        ^request -> Mcp.payment_required_error(challenge)
        paid -> if Process.put(:paid_request, paid), do: %{"result" => "done"}, else: response
      end

      client = ClientMCP.new(provider: {DemoProvider, %{test_pid: self()}})
      assert {:ok, %{"result" => "done"}} = ClientMCP.call(client, request, send_fun)
      assert_received {:paid, "demo", _}
      refute_received {:paid, _, _}
    end

    # refs/mppx/src/mcp/client/McpClient.ts: invalid-challenge answering the
    # credential just sent can mean it was already settled, so the result is final.
    test "pays once when a -32043 with challenges carries an invalid-challenge problem" do
      required = Mcp.payment_required_error(make_challenge("tempo"))
      replayed = Mcp.verification_failed_error(make_challenge("tempo"), MPP.Errors.new(:invalid_challenge, "used"))

      send_fun = fn request ->
        paid? = get_in(request, ["params", "_meta", Mcp.credential_meta_key()]) != nil
        %{"jsonrpc" => "2.0", "id" => request["id"], "error" => if(paid?, do: replayed, else: required)}
      end

      client = ClientMCP.new(provider: {TempoProvider, %{test_pid: self()}})

      assert {:ok, %{"error" => ^replayed}} = ClientMCP.call(client, json_rpc_request(), send_fun)
      assert_received {:paid, "tempo"}
      refute_received {:paid, _}
    end

    test "does not pay when invalid-challenge answers a credential the caller attached" do
      replayed = Mcp.verification_failed_error(make_challenge("tempo"), MPP.Errors.new(:invalid_challenge, "used"))
      request = put_in(json_rpc_request(), ["params", "_meta"], %{Mcp.credential_meta_key() => %{"challenge" => %{}}})
      send_fun = fn request -> %{"jsonrpc" => "2.0", "id" => request["id"], "error" => replayed} end
      client = ClientMCP.new(provider: {TempoProvider, %{test_pid: self()}})

      assert {:ok, %{"error" => ^replayed}} = ClientMCP.call(client, request, send_fun)
      refute_received {:paid, _}
    end

    test "returns the attached Tempo broadcast hash for payment-required errors and tool results" do
      challenge = make_challenge("tempo")
      error = Mcp.payment_required_error(make_challenge("demo"))
      tool_result = %{"_meta" => %{Mcp.payment_required_meta_key() => error["data"]}}

      client =
        ClientMCP.new(
          provider: {DemoProvider, %{test_pid: self()}},
          on_payment_required: fn _ -> flunk("approval called") end
        )

      for type <- ["hash", "zone"],
          request <- [json_rpc_request(), json_rpc_request()["params"]],
          response <- [%{"error" => error}, %{"result" => tool_result}] do
        credential = %Credential{challenge: challenge, payload: %{"type" => type, "hash" => "confirmed-hash"}}
        attached = ClientTransportMCP.set_credential(request, credential)
        path = if Map.has_key?(request, "params"), do: ["params"], else: []
        path = path ++ ["_meta", Mcp.credential_meta_key()]

        attached =
          attached
          |> put_in(path ++ ["source"], nil)
          |> put_in(path ++ ["challenge", "opaque"], nil)
          |> put_in(path ++ ["challenge", "meta"], nil)

        assert {:error,
                %PaymentOutcomeUnknownError{
                  challenge: ^challenge,
                  credential: ^credential,
                  transaction_hash: "confirmed-hash",
                  response: ^response
                }} =
                 ClientMCP.call(client, attached, fn ^attached -> response end)

        refute_received {:paid, _, _}
      end
    end

    test "returns invalid-challenge as the final response to an attached broadcast credential" do
      error = Mcp.payment_required_error(make_challenge("tempo"))
      error = put_in(error, ["data", "problem"], %{"type" => "https://paymentauth.org/problems/invalid-challenge"})
      response = %{"error" => error}

      credential = %Credential{
        challenge: make_challenge("tempo"),
        payload: %{"type" => "zone", "hash" => "confirmed-hash"}
      }

      request = ClientTransportMCP.set_credential(json_rpc_request(), credential)
      client = ClientMCP.new(provider: {TempoProvider, %{test_pid: self()}})

      assert {:ok, ^response} = ClientMCP.call(client, request, fn ^request -> response end)
      refute_received {:paid, _}
    end

    test "preserves decoded MCP metadata on an attached broadcast credential" do
      metadata = %{"label" => String.duplicate("x", 70 * 1024)}

      credential = %Credential{
        challenge: make_challenge("tempo"),
        payload: %{"type" => "hash", "hash" => "confirmed-hash"}
      }

      request = ClientTransportMCP.set_credential(json_rpc_request()["params"], credential)
      path = ["_meta", Mcp.credential_meta_key(), "challenge"]
      response = %{"error" => Mcp.payment_required_error(make_challenge("demo"))}
      client = ClientMCP.new(provider: {DemoProvider, %{test_pid: self()}})

      for {fields, expected} <- [
            {%{"opaque" => metadata, "meta" => %{"count" => 1}}, metadata},
            {%{"opaque" => nil, "meta" => metadata}, metadata},
            {%{"meta" => [1, "two"]}, [1, "two"]}
          ] do
        opaque = expected |> MPP.JCS.canonicalize() |> Base.url_encode64(padding: false)
        attached = update_in(request, path, &Map.merge(&1, fields))

        assert {:error, %PaymentOutcomeUnknownError{challenge: %{opaque: ^opaque}, transaction_hash: "confirmed-hash"}} =
                 ClientMCP.call(client, attached, fn ^attached -> response end)

        refute_received {:paid, _, _}
      end
    end

    test "returns the original response for unreadable caller credentials" do
      response = %{"error" => Mcp.payment_required_error(make_challenge("demo"))}
      client = ClientMCP.new(provider: {DemoProvider, %{test_pid: self()}})

      for value <- ["invalid", %{}, %{"challenge" => %{"request" => %{}}}] do
        request = put_in(json_rpc_request(), ["params", "_meta"], %{Mcp.credential_meta_key() => value})
        assert {:ok, ^response} = ClientMCP.call(client, request, fn ^request -> response end)
        refute_received {:paid, _, _}
      end
    end

    test "classifies only decoded credentials with valid source and opaque fields" do
      credential = %Credential{
        challenge: make_challenge("tempo"),
        payload: %{"type" => "hash", "hash" => "confirmed-hash"}
      }

      request = ClientTransportMCP.set_credential(json_rpc_request()["params"], credential)
      key = Mcp.credential_meta_key()
      response = %{"error" => Mcp.payment_required_error(make_challenge("demo"))}
      client = ClientMCP.new(provider: DemoProvider, on_payment_required: fn _ -> false end)

      for attached <- [
            put_in(request, ["_meta", key, "source"], 42),
            put_in(request, ["_meta", key, "challenge", "opaque"], %{"order" => 42})
          ] do
        assert {:ok, ^response} = ClientMCP.call(client, attached, fn ^attached -> response end)
      end
    end

    test "continues payment selection for attached credentials without a Tempo charge broadcast hash" do
      tempo = make_challenge("tempo")
      response = %{"error" => Mcp.payment_required_error(make_challenge("demo"))}
      client = ClientMCP.new(provider: {DemoProvider, %{test_pid: self()}})

      for {challenge, payload} <- [
            {tempo, %{"type" => "hash", "hash" => ""}},
            {tempo, %{"type" => "zone"}},
            {tempo, %{"type" => "proof", "hash" => "other"}},
            {%{tempo | intent: "subscription"}, %{"type" => "hash", "hash" => "other"}},
            {make_challenge("evm"), %{"type" => "hash", "hash" => "other"}}
          ] do
        attached =
          ClientTransportMCP.set_credential(json_rpc_request(), %Credential{challenge: challenge, payload: payload})

        assert {:ok, %{"result" => %{}}} =
                 ClientMCP.call(client, attached, fn
                   ^attached -> response
                   _paid -> %{"result" => %{}}
                 end)

        assert_received {:paid, "demo", _}
      end
    end

    test "does not pay an invalid-challenge tool result answering a caller-attached credential" do
      [challenge] = Mcp.payment_required_error(make_challenge("tempo"))["data"]["challenges"]

      result = %{
        "isError" => true,
        "_meta" => %{
          "org.paymentauth/payment-required" => %{
            "challenges" => [challenge],
            "problem" => %{"type" => "https://paymentauth.org/problems/invalid-challenge"}
          }
        }
      }

      request = put_in(json_rpc_request(), ["params", "_meta"], %{Mcp.credential_meta_key() => %{"challenge" => %{}}})
      client = ClientMCP.new(provider: {TempoProvider, %{test_pid: self()}})

      for response <- [result, %{"jsonrpc" => "2.0", "id" => 1, "result" => result}] do
        assert {:ok, ^response} = ClientMCP.call(client, request, fn _request -> response end)
        refute_received {:paid, _}
      end
    end

    test "pays an invalid-challenge answer when the request holds only a null credential placeholder" do
      replayed = Mcp.verification_failed_error(make_challenge("tempo"), MPP.Errors.new(:invalid_challenge, "used"))
      request = put_in(json_rpc_request(), ["params", "_meta"], %{Mcp.credential_meta_key() => nil})

      send_fun = fn request ->
        case get_in(request, ["params", "_meta", Mcp.credential_meta_key()]) do
          nil -> %{"jsonrpc" => "2.0", "id" => request["id"], "error" => replayed}
          _credential -> %{"jsonrpc" => "2.0", "id" => request["id"], "result" => %{"content" => []}}
        end
      end

      client = ClientMCP.new(provider: {TempoProvider, %{test_pid: self()}})

      assert {:ok, %{"result" => %{"content" => []}}} = ClientMCP.call(client, request, send_fun)
      assert_received {:paid, "tempo"}
    end

    test "does not pay a third time when the server keeps returning -32043 with challenges" do
      required = Mcp.payment_required_error(make_challenge("tempo"))
      failed = Mcp.verification_failed_error(make_challenge("tempo"), MPP.Errors.new(:verification_failed, "again"))

      send_fun = fn request ->
        send(self(), :sent)

        if get_in(request, ["params", "_meta", Mcp.credential_meta_key()]) do
          %{"jsonrpc" => "2.0", "id" => request["id"], "error" => failed}
        else
          %{"jsonrpc" => "2.0", "id" => request["id"], "error" => required}
        end
      end

      client = ClientMCP.new(provider: {TempoProvider, %{test_pid: self()}})

      assert {:ok, %{"error" => %{"code" => -32_043}}} = ClientMCP.call(client, json_rpc_request(), send_fun)

      assert_received :sent
      assert_received {:paid, "tempo"}
      assert_received :sent
      assert_received {:paid, "tempo"}
      assert_received :sent
      refute_received {:paid, _}
      refute_received :sent
    end

    test "surfaces a -32043 without challenges immediately after the initial payment" do
      required = Mcp.payment_required_error(make_challenge("tempo"))

      send_fun = fn request ->
        if get_in(request, ["params", "_meta", Mcp.credential_meta_key()]) do
          %{
            "jsonrpc" => "2.0",
            "id" => request["id"],
            "error" => %{"code" => Mcp.verification_failed_code(), "message" => "Payment Verification Failed"}
          }
        else
          %{"jsonrpc" => "2.0", "id" => request["id"], "error" => required}
        end
      end

      client = ClientMCP.new(provider: {TempoProvider, %{test_pid: self()}})

      assert {:ok, %{"error" => %{"code" => -32_043}}} = ClientMCP.call(client, json_rpc_request(), send_fun)
      assert_received {:paid, "tempo"}
      refute_received {:paid, _}
    end

    test "surfaces a first-call -32043 without challenges without paying" do
      send_fun = fn request ->
        %{
          "jsonrpc" => "2.0",
          "id" => request["id"],
          "error" => %{"code" => Mcp.verification_failed_code(), "message" => "Payment Verification Failed"}
        }
      end

      client = ClientMCP.new(provider: {TempoProvider, %{test_pid: self()}})

      assert {:ok, %{"error" => %{"code" => -32_043}}} = ClientMCP.call(client, json_rpc_request(), send_fun)
      refute_received {:paid, _}
    end

    test "pays a first-call -32043 that carries challenges" do
      failed = Mcp.verification_failed_error(make_challenge("tempo"), MPP.Errors.new(:verification_failed, "try again"))

      send_fun = fn request ->
        if get_in(request, ["params", "_meta", Mcp.credential_meta_key()]) do
          %{"jsonrpc" => "2.0", "id" => request["id"], "result" => %{"ok" => true}}
        else
          %{"jsonrpc" => "2.0", "id" => request["id"], "error" => failed}
        end
      end

      client = ClientMCP.new(provider: {TempoProvider, %{test_pid: self()}})

      assert {:ok, %{"result" => %{"ok" => true}}} = ClientMCP.call(client, json_rpc_request(), send_fun)
      assert_received {:paid, "tempo"}
      refute_received {:paid, _}
    end

    test "surfaces -32043 with an empty or malformed challenge list without paying again" do
      required = Mcp.payment_required_error(make_challenge("tempo"))

      for challenges <- [[], [%{"not" => "a challenge"}]] do
        send_fun = fn request ->
          if get_in(request, ["params", "_meta", Mcp.credential_meta_key()]) do
            %{
              "jsonrpc" => "2.0",
              "id" => request["id"],
              "error" => %{
                "code" => Mcp.verification_failed_code(),
                "message" => "Payment Verification Failed",
                "data" => %{"challenges" => challenges}
              }
            }
          else
            %{"jsonrpc" => "2.0", "id" => request["id"], "error" => required}
          end
        end

        client = ClientMCP.new(provider: {TempoProvider, %{test_pid: self()}})

        assert {:ok, %{"error" => %{"code" => -32_043, "data" => %{"challenges" => ^challenges}}}} =
                 ClientMCP.call(client, json_rpc_request(), send_fun)

        assert_received {:paid, "tempo"}
        refute_received {:paid, _}
      end
    end

    test "pays a payment-required result._meta the same way as a -32042 error" do
      challenge = make_challenge("tempo")
      [wire] = Mcp.payment_required_error(challenge)["data"]["challenges"]

      send_fun = fn request ->
        if get_in(request, ["params", "_meta", Mcp.credential_meta_key()]) do
          %{"jsonrpc" => "2.0", "id" => request["id"], "result" => %{"ok" => true}}
        else
          %{
            "jsonrpc" => "2.0",
            "id" => request["id"],
            "result" => %{
              "_meta" => %{Mcp.payment_required_meta_key() => %{"challenges" => [wire]}}
            }
          }
        end
      end

      client = ClientMCP.new(provider: {TempoProvider, %{test_pid: self()}})

      assert {:ok, %{"result" => %{"ok" => true}}} = ClientMCP.call(client, json_rpc_request(), send_fun)
      assert_received {:paid, "tempo"}
    end

    test "rejects a non-function per-call approval hook" do
      client = ClientMCP.new(provider: DemoProvider)

      assert_raise ArgumentError, ~r/on_payment_required/, fn ->
        ClientMCP.call(client, json_rpc_request(), fn _ -> %{} end, on_payment_required: :nope)
      end
    end

    test "raises when the approval hook does not return a boolean" do
      error = Mcp.payment_required_error(make_challenge("tempo"))
      send_fun = fn request -> %{"jsonrpc" => "2.0", "id" => request["id"], "error" => error} end
      client = ClientMCP.new(provider: TempoProvider, on_payment_required: fn _ -> :maybe end)

      assert_raise ArgumentError, ~r/boolean/, fn ->
        ClientMCP.call(client, json_rpc_request(), send_fun)
      end
    end
  end

  test "MCP client module exposes Descripex metadata" do
    names = for f <- ClientMCP.__api__(), do: f.name

    assert :new in names
    assert :call in names
  end

  defp proof_server do
    {:ok, charge} =
      Charge.new(
        amount: "0",
        currency: "0x20c0000000000000000000000000000000000001",
        recipient: "0x2222222222222222222222222222222222222222",
        method_details: %{"chainId" => @chain_id}
      )

    request = charge |> Charge.to_request() |> Jason.encode!() |> Base.url_encode64(padding: false)
    challenge = Challenge.create([realm: @realm, method: "tempo", intent: "charge", request: request], @secret_key)
    test_pid = self()

    fn rpc_request ->
      case get_in(rpc_request, ["params", "_meta", Mcp.credential_meta_key()]) do
        nil ->
          %{"jsonrpc" => "2.0", "id" => rpc_request["id"], "error" => Mcp.payment_required_error(challenge)}

        credential ->
          send(test_pid, {:credential_sent, credential})
          %{"jsonrpc" => "2.0", "id" => rpc_request["id"], "result" => %{"content" => []}}
      end
    end
  end

  defp tempo_config do
    %{
      private_key: String.duplicate("11", 32),
      rpc_url: "https://moderato.invalid",
      expected_chain_id: @chain_id,
      req_options: [plug: {Req.Test, __MODULE__}]
    }
  end

  defp stub_chain_id do
    Req.Test.stub(__MODULE__, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      request = Jason.decode!(body)

      Req.Test.json(conn, %{
        "jsonrpc" => "2.0",
        "id" => request["id"],
        "result" => "0x" <> Integer.to_string(@chain_id, 16)
      })
    end)
  end

  describe "spending limits" do
    # The server asks for 1000 units of "usd" on the "demo" method.
    test "a payment above max_payment is refused before approval and before the provider" do
      hook = fn _challenge ->
        send(self(), :asked)
        true
      end

      client =
        ClientMCP.new(
          provider: {DemoProvider, %{test_pid: self()}},
          max_payment: [%{network: "demo", asset: "usd", amount: 999}],
          on_payment_required: hook
        )

      assert {:error, %PaymentLimitExceededError{limit: :max_payment, reason: :amount}} =
               ClientMCP.call(client, json_rpc_request(), local_server())

      refute_received :asked
      refute_received {:paid, _method, _id}
      refute_received {:handled, _id}
    end

    test "a budget is charged per payment and refuses the one that does not fit" do
      budget = start_supervised!({Budget, total: {"0.0015", "USD"}})

      client =
        ClientMCP.new(
          provider: {DemoProvider, %{test_pid: self()}},
          max_payment: {"0.001", "USD"},
          budget: budget,
          tokens: [%{network: "demo", asset: "usd", currency: "USD", decimals: 6}]
        )

      assert {:ok, %{"result" => _result}} = ClientMCP.call(client, json_rpc_request(), local_server())
      assert_received {:paid, "demo", _id}
      assert Budget.spent(budget) == {"0.001", "USD"}

      assert {:error, %PaymentLimitExceededError{limit: :budget, reason: :amount}} =
               ClientMCP.call(client, json_rpc_request("req-2"), local_server())

      refute_received {:paid, _method, _id}
      refute_received {:handled, "req-2"}
      assert Budget.remaining(budget) == {"0.0005", "USD"}
    end

    test "a provider error releases the reservation" do
      budget = start_supervised!({Budget, total: %{network: "demo", asset: "usd", amount: 5_000}})
      client = ClientMCP.new(provider: FailingProvider, budget: budget)

      assert {:error, reason} = ClientMCP.call(client, json_rpc_request(), local_server())
      refute match?(%PaymentLimitExceededError{}, reason)
      assert Budget.remaining(budget).amount == 5_000
    end

    test "new/1 rejects a malformed limit" do
      assert_raise ArgumentError, ~r/:max_payment must be/, fn ->
        ClientMCP.new(provider: DemoProvider, max_payment: 5)
      end
    end
  end

  # refs/mppx/src/mcp/client/McpClient.ts `assertTransport` (before a challenge
  # is selected), refs/mpp-rs/src/mcp/client.rs
  # `https_only_mode_refuses_to_pay_plain_http_resources`.
  describe "require_https" do
    defp counting_server do
      server = local_server()
      test_pid = self()

      fn request ->
        send(test_pid, {:sent, ClientTransportMCP.credential?(request)})
        server.(request)
      end
    end

    defp https_only(url, opts \\ []) do
      ClientMCP.new([provider: {DemoProvider, %{test_pid: self()}}, require_https: true, url: url] ++ opts)
    end

    test "refuses to pay for a plain http or ws endpoint outside loopback, before a credential is created" do
      for {url, origin} <- [
            {"http://mcp.example.test/mcp", "http://mcp.example.test"},
            {"ws://mcp.example.test:9000/mcp", "ws://mcp.example.test:9000"},
            {URI.parse("http://10.0.0.1/mcp"), "http://10.0.0.1"},
            {"http://localhost:65536", "http://localhost:65536"},
            {"ws://localhost:65536/mcp", "ws://localhost:65536"},
            {%URI{scheme: "http", host: "localhost", port: -1}, "http://localhost:-1"}
          ] do
        hook = fn _challenge -> flunk("approval asked for a refused endpoint") end

        assert {:error, {:https_required, ^origin}} =
                 ClientMCP.call(https_only(url, on_payment_required: hook), json_rpc_request(), counting_server())

        # Only the unpaid call was sent.
        assert_received {:sent, false}
        refute_received {:sent, _credential?}
        refute_received {:paid, _method, _id}
        refute_received {:handled, _id}
      end
    end

    test "refuses a -32043 re-challenge the same way" do
      challenge = make_challenge("demo")

      send_fun = fn request ->
        send(self(), {:sent, ClientTransportMCP.credential?(request)})

        %{
          "jsonrpc" => "2.0",
          "id" => request["id"],
          "error" => Mcp.verification_failed_error([challenge], MPP.Errors.new(:verification_failed, "no"))
        }
      end

      assert {:error, {:https_required, "http://mcp.example.test"}} =
               ClientMCP.call(https_only("http://mcp.example.test/mcp"), json_rpc_request(), send_fun)

      assert_received {:sent, false}
      refute_received {:sent, _credential?}
      refute_received {:paid, _method, _id}
    end

    test "pays for https, wss, loopback and :local endpoints" do
      for url <- [
            "https://mcp.example.test/mcp",
            "wss://mcp.example.test/mcp",
            "http://127.0.0.1:8080/mcp",
            "ws://localhost:8080/mcp",
            "http://[::1]:8080/mcp",
            :local
          ] do
        assert {:ok, %{"result" => %{"content" => [_]}}} =
                 ClientMCP.call(https_only(url), json_rpc_request(), counting_server())

        assert_received {:sent, false}
        assert_received {:sent, true}
        assert_received {:paid, "demo", _id}
      end
    end

    test "a call that needs no payment passes for any endpoint" do
      send_fun = fn request -> %{"jsonrpc" => "2.0", "id" => request["id"], "result" => %{"content" => []}} end

      assert {:ok, %{"result" => %{"content" => []}}} =
               ClientMCP.call(https_only("http://mcp.example.test/mcp"), json_rpc_request(), send_fun)
    end

    test "is off by default: a plain http endpoint is paid" do
      for opts <- [[], [url: "http://mcp.example.test/mcp"], [require_https: false, url: "http://mcp.example.test/mcp"]] do
        client = ClientMCP.new([provider: {DemoProvider, %{test_pid: self()}}] ++ opts)
        refute client.require_https
        assert {:ok, %{"result" => _}} = ClientMCP.call(client, json_rpc_request(), local_server())
        assert_received {:paid, "demo", _id}
      end
    end

    test "new/1 needs :url under require_https and validates both options" do
      assert_raise ArgumentError, ~r/:require_https needs :url/, fn ->
        ClientMCP.new(provider: DemoProvider, require_https: true)
      end

      assert_raise ArgumentError, ~r/:url must be a string, a URI or :local/, fn ->
        ClientMCP.new(provider: DemoProvider, require_https: true, url: 42)
      end

      assert_raise ArgumentError, ~r/MPP.Client.MCP.new\/1 :require_https must be a boolean/, fn ->
        ClientMCP.new(provider: DemoProvider, require_https: "true", url: "https://mcp.example.test")
      end
    end
  end
end
