defmodule MPP.Client.ReqTest do
  use ExUnit.Case, async: true

  alias MPP.Challenge
  alias MPP.Client.Budget
  alias MPP.Client.MultiProvider
  alias MPP.Client.PaymentLimitExceededError
  alias MPP.Client.PaymentOutcomeUnknownError
  alias MPP.Client.PaymentProvider
  alias MPP.Client.Providers.Tempo
  alias MPP.Client.Req, as: ClientReq
  alias MPP.Client.Spend
  alias MPP.Client.Transport.HTTP
  alias MPP.Credential
  alias MPP.Demo.Router
  alias MPP.Headers
  alias MPP.Intents.Charge

  @secret_key "test-secret-key-xxxxxxxxxxxxxxxx"
  @request "eyJhbW91bnQiOiIxMDAwIiwiY3VycmVuY3kiOiJ1c2QifQ"

  defmodule TempoProvider do
    @moduledoc false
    use PaymentProvider

    @impl PaymentProvider
    def supports?(method, intent, _config), do: method == "tempo" and intent == "charge"

    @impl PaymentProvider
    def pay(challenge, config) do
      if pid = config[:test_pid], do: send(pid, {:paid, challenge.method})

      {:ok,
       %Credential{
         challenge: challenge,
         payload: %{"type" => "hash", "hash" => "0xabc"},
         source: nil
       }}
    end
  end

  defmodule HashProvider do
    @moduledoc false
    use PaymentProvider

    @impl PaymentProvider
    def supports?(method, intent, _config), do: method == "tempo" and intent == "charge"

    @impl PaymentProvider
    def pay(challenge, config), do: MPP.Client.ReqTest.TempoProvider.pay(challenge, config)

    @impl PaymentProvider
    def transaction_hash(%Credential{payload: %{"hash" => hash}}, _config), do: hash
  end

  defmodule DownAdapter do
    @moduledoc false
    def run(request), do: {request, Req.Response.new(status: 502)}
  end

  defmodule ExitingAdapter do
    @moduledoc false
    def run(_request), do: exit(:noproc)
  end

  defmodule ProbedProvider do
    @moduledoc false
    use PaymentProvider

    @impl PaymentProvider
    def supports?(method, _intent, config) do
      send(config.test_pid, {:supports?, method})
      true
    end

    @impl PaymentProvider
    def pay(challenge, config), do: MPP.Client.ReqTest.TempoProvider.pay(challenge, config)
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

  defmodule ContextProvider do
    @moduledoc false
    use PaymentProvider

    @impl PaymentProvider
    def supports?(method, intent, _config), do: method == "tempo" and intent == "charge"

    @impl PaymentProvider
    def pay(challenge, config) do
      send(config.test_pid, {:request_url, config[:request_url]})
      {:ok, %Credential{challenge: challenge, payload: %{"type" => "hash", "hash" => "0xabc"}, source: nil}}
    end
  end

  defmodule DemoProvider do
    @moduledoc false
    use PaymentProvider

    @impl PaymentProvider
    def supports?(method, intent, _config), do: method == "demo" and intent == "charge"

    @impl PaymentProvider
    def pay(challenge, _config) do
      {:ok, %Credential{challenge: challenge, payload: %{"token" => "demo-token"}, source: nil}}
    end
  end

  defp make_challenge(method) do
    Challenge.create(
      [realm: "api.example.com", method: method, intent: "charge", request: @request],
      @secret_key
    )
  end

  defp challenge_header(method) do
    method
    |> make_challenge()
    |> Headers.format_challenge()
  end

  # good.example answers the unpaid request with a 402 and the paid retry with
  # a 302 to other.example; any request reaching other.example is reported.
  defp paid_retry_redirect_plug(challenge_header, credential_header) do
    test_pid = self()

    fn conn ->
      case {conn.host, Plug.Conn.get_req_header(conn, credential_header)} do
        {"good.example", []} ->
          conn
          |> Plug.Conn.put_resp_header("www-authenticate", challenge_header)
          |> Plug.Conn.send_resp(402, "pay")

        {"good.example", ["Payment " <> _blob]} ->
          conn
          |> Plug.Conn.put_resp_header("location", "http://other.example/landing")
          |> Plug.Conn.send_resp(302, "moved")

        {"other.example", _credential} ->
          send(test_pid, {:other_origin, conn.req_headers})
          Plug.Conn.send_resp(conn, 200, "other")
      end
    end
  end

  defp redirect_to_paid_plug(status, challenge_header) do
    fn conn ->
      case conn.request_path do
        "/start" ->
          conn
          |> Plug.Conn.put_resp_header("location", "/resource")
          |> Plug.Conn.send_resp(status, "")

        "/resource" ->
          conn
          |> Plug.Conn.put_resp_header("www-authenticate", challenge_header)
          |> Plug.Conn.send_resp(402, "pay")
      end
    end
  end

  # What MPP.Plug answers a replayed credential with: 402, a fresh challenge and
  # an invalid-challenge problem document.
  defp replay_answer(conn, challenge_header) do
    problem = MPP.Errors.new(:invalid_challenge, "Payment credential already used")

    conn
    |> Plug.Conn.put_resp_header("www-authenticate", challenge_header)
    |> Plug.Conn.put_resp_content_type("application/problem+json")
    |> Plug.Conn.send_resp(402, Jason.encode!(MPP.Errors.to_map(problem)))
  end

  defp client(plug, opts) do
    [plug: plug]
    |> Req.new()
    |> ClientReq.attach(opts)
  end

  describe "attach/2" do
    test "requires a provider" do
      assert_raise ArgumentError, ~r/:provider/, fn ->
        ClientReq.attach(Req.new(), [])
      end
    end

    test "rejects a negative retry budget" do
      assert_raise ArgumentError, ~r/max_payment_retries/, fn ->
        ClientReq.attach(Req.new(), provider: TempoProvider, max_payment_retries: -1)
      end
    end

    test "accepts a MultiProvider, a tuple, and a bare module" do
      multi = MultiProvider.new([{TempoProvider, %{}}])

      assert %Req.Request{} = ClientReq.attach(Req.new(), provider: multi)
      assert %Req.Request{} = ClientReq.attach(Req.new(), provider: {TempoProvider, %{}})
      assert %Req.Request{} = ClientReq.attach(Req.new(), provider: TempoProvider)
    end

    test "Error.message/1 uses the explicit message or inspects the reason" do
      with_message = %ClientReq.Error{reason: :no_supported_challenge, message: "no configured provider"}
      assert Exception.message(with_message) == "no configured provider"

      without_message = %ClientReq.Error{reason: :boom}
      assert Exception.message(without_message) == "MPP payment failed: :boom"
    end

    test "rejects an invalid selection policy" do
      assert_raise ArgumentError, ~r/:selection/, fn ->
        ClientReq.attach(Req.new(), provider: TempoProvider, selection: :newest)
      end
    end
  end

  describe "non-402 passthrough" do
    test "leaves a 200 response untouched and does not pay" do
      plug = fn conn ->
        Plug.Conn.send_resp(conn, 200, "ok")
      end

      req = client(plug, provider: {TempoProvider, %{test_pid: self()}})

      assert {:ok, %Req.Response{status: 200, body: "ok"}} =
               Req.get(req, url: "http://example.com/ok")

      refute_received {:paid, _}
    end
  end

  describe "request body that the paid retry sends again" do
    # Answers the unpaid request with a 402 and the paid one with its body.
    defp echo_paid_body_plug do
      header = challenge_header("tempo")

      fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)

        case Plug.Conn.get_req_header(conn, "authorization") do
          [] ->
            conn
            |> Plug.Conn.put_resp_header("www-authenticate", header)
            |> Plug.Conn.send_resp(402, "pay")

          ["Payment " <> _blob] ->
            Plug.Conn.send_resp(conn, 200, body)
        end
      end
    end

    # Yields "order" on its first enumeration and nothing afterwards, and
    # reports every enumeration.
    defp single_use_stream do
      test_pid = self()
      {:ok, left} = Agent.start_link(fn -> ["order"] end)

      Stream.resource(
        fn -> send(test_pid, :body_enumerated) end,
        fn acc ->
          case Agent.get_and_update(left, &{&1, []}) do
            [] -> {:halt, acc}
            chunks -> {chunks, acc}
          end
        end,
        fn _acc -> :ok end
      )
    end

    defp post_body(attach_opts, request_opts) do
      [provider: {TempoProvider, %{test_pid: self()}}]
      |> Keyword.merge(attach_opts)
      |> then(&client(echo_paid_body_plug(), &1))
      |> Req.post([url: "http://example.com/resource"] ++ request_opts)
    end

    test "returns the 402 of a single-use stream body without consulting a provider" do
      opts = [provider: {ProbedProvider, %{test_pid: self()}}]

      assert {:ok, %Req.Response{status: 402, body: "pay"}} = post_body(opts, body: single_use_stream())

      refute_received {:supports?, _}
      refute_received {:paid, _}
      assert_received :body_enumerated
      refute_received :body_enumerated
    end

    test "returns the 402 of a body function without asking a provider" do
      body = fn request -> {:done, request} end

      # Req's plug adapter cannot send a body function, so the adapter is a stub.
      adapter = fn request ->
        headers = %{"www-authenticate" => [challenge_header("tempo")]}
        {request, Req.Response.new(status: 402, headers: headers, body: "pay")}
      end

      req = ClientReq.attach(Req.new(adapter: adapter), provider: {TempoProvider, %{test_pid: self()}})

      assert {:ok, %Req.Response{status: 402, body: "pay"}} =
               Req.post(req, url: "http://example.com/resource", body: body)

      refute_received {:paid, _}
    end

    test "returns the 402 of a stream body also when no provider supports the challenge" do
      assert {:ok, %Req.Response{status: 402, body: "pay"}} =
               post_body([provider: {StripeProvider, %{test_pid: self()}}], body: single_use_stream())

      refute_received {:paid, _}
    end

    test "returns the 402 unpaid when the adapter consumed a stream body and cleared it" do
      adapter = fn request ->
        assert Enum.join(request.body) == "order"
        headers = %{"www-authenticate" => [challenge_header("tempo")]}
        {%{request | body: nil}, Req.Response.new(status: 402, headers: headers, body: "pay")}
      end

      req = ClientReq.attach(Req.new(adapter: adapter), provider: {ProbedProvider, %{test_pid: self()}})

      assert {:ok, %Req.Response{status: 402, body: "pay"}} =
               Req.post(req, url: "http://example.com/resource", body: single_use_stream())

      refute_received {:supports?, _}
      refute_received {:paid, _}
      assert_received :body_enumerated
      refute_received :body_enumerated
    end

    test "pays improper iodata and sends it again" do
      assert {:ok, %Req.Response{status: 200, body: "ok"}} = post_body([], body: [?o | "k"])
      assert_received {:paid, "tempo"}
    end

    for {name, body} <- [
          {"a list of atoms", [:order]},
          {"a list with a non-binary tail", [?o | :bad]},
          {"a list with an integer over 255", ["o", 256]},
          {"a nested non-iodata list", ["o", [[:bad]]]}
        ] do
      test "returns the 402 of #{name} without consulting a provider" do
        # Req's own request steps raise on such a list, so the request has
        # only this plugin's steps and a stub adapter.
        adapter = fn request ->
          headers = %{"www-authenticate" => [challenge_header("tempo")]}
          {request, Req.Response.new(status: 402, headers: headers, body: "pay")}
        end

        request =
          [method: :post, url: "http://example.com/resource", body: unquote(Macro.escape(body)), adapter: adapter]
          |> Req.Request.new()
          |> ClientReq.attach(provider: {ProbedProvider, %{test_pid: self()}})

        assert {_request, %Req.Response{status: 402, body: "pay"}} = Req.Request.run_request(request)

        refute_received {:supports?, _}
        refute_received {:paid, _}
      end
    end

    test "resendable_body?/1 accepts nil, binaries and iodata only" do
      resendable? = &ClientReq.RecordSend.resendable_body?/1

      for body <- [nil, "", "order", [], [?o | "k"], ["or", [?d, "er" | "!"]], [[], [[]]]] do
        assert resendable?.(body), inspect(body)
      end

      for body <- [[:order], [?o | :bad], [256], [-1], [1.0], ["o", [[:bad]]], [?o | ?k], %{}, :order, 1] do
        refute resendable?.(body), inspect(body)
      end

      refute resendable?.(Stream.map(["order"], & &1))
      refute resendable?.(fn request -> {:done, request} end)
    end

    test "returns the MCP response when a replayable stream cannot be inspected" do
      for headers <- [[{"mcp-method", "tools/call"}], [{"accept", "application/json, text/event-stream"}]] do
        assert {:ok, %Req.Response{status: 402, body: "pay"}} =
                 post_body([replayable_body: true], headers: headers, body: Stream.map(["{}"], & &1))

        refute_received {:paid, _}
      end
    end

    test "returns the MCP response for an unrecognized credential" do
      params = %{"_meta" => %{MPP.Mcp.credential_meta_key() => %{"payload" => %{}}}}
      message = %{"jsonrpc" => "2.0", "method" => "tools/call", "params" => params}

      assert {:ok, %Req.Response{status: 402, body: "pay"}} =
               post_body([], headers: [{"mcp-method", "tools/call"}], body: [Jason.encode!(message)])

      refute_received {:paid, _}
    end

    test "pays non-JSON byte bodies with MCP headers" do
      for headers <- [[{"mcp-method", "tools/call"}], [{"accept", "application/json, text/event-stream"}]],
          body <- [<<255>>, ["plain", " text"]] do
        expected = IO.iodata_to_binary(body)
        assert {:ok, %Req.Response{status: 200, body: ^expected}} = post_body([], headers: headers, body: body)
        assert_received {:paid, "tempo"}
        refute_received {:paid, _}
      end
    end

    test "pays a binary form upload with JSON and event-stream response formats" do
      assert {:ok, %Req.Response{status: 200}} =
               post_body([],
                 headers: [{"accept", "application/json, text/event-stream"}],
                 form_multipart: [file: {<<255>>, filename: "data.bin"}]
               )

      assert_received {:paid, "tempo"}
    end

    test "keeps payment selection for other schemes" do
      for header <- [{"payment-signature", "signed"}, {"payment-authorization", "Bearer token"}] do
        assert {:ok, %Req.Response{status: 200}} = post_body([], headers: [header], body: "order")
        assert_received {:paid, "tempo"}
      end
    end

    test "pays a stream body the caller declared replayable and sends it again" do
      test_pid = self()

      body =
        Stream.map(["or", "der"], fn chunk ->
          send(test_pid, {:chunk, chunk})
          chunk
        end)

      assert {:ok, %Req.Response{status: 200, body: "order"}} = post_body([replayable_body: true], body: body)

      assert_received {:paid, "tempo"}
      for _send <- 1..2, chunk <- ["or", "der"], do: assert_received({:chunk, ^chunk})
    end

    for {name, request_opts, sent} <- [
          {"a binary", [body: "order"], "order"},
          {"iodata", [body: ["or", [?d, "er"]]], "order"},
          {"a form", [form: [item: "order"]], "item=order"},
          {"json", [json: %{item: "order"}], ~s({"item":"order"})},
          {"a multipart form of binaries", [form_multipart: [item: "order"]], nil}
        ] do
      test "pays #{name} body and sends it again" do
        assert {:ok, %Req.Response{status: 200, body: body}} = post_body([], unquote(Macro.escape(request_opts)))

        case unquote(sent) do
          nil -> assert body =~ ~s(name="item") and body =~ "order"
          sent -> assert body == sent
        end

        assert_received {:paid, "tempo"}
      end
    end

    test "rejects a :replayable_body that is not a boolean" do
      assert_raise ArgumentError, ~r/:replayable_body/, fn ->
        ClientReq.attach(Req.new(), provider: TempoProvider, replayable_body: :yes)
      end
    end
  end

  describe "402 detection and retry" do
    test "pays the selected challenge and retries with Authorization" do
      challenge = make_challenge("tempo")
      header = Headers.format_challenge(challenge)

      plug = fn conn ->
        case Plug.Conn.get_req_header(conn, "authorization") do
          [] ->
            conn
            |> Plug.Conn.put_resp_header("www-authenticate", header)
            |> Plug.Conn.send_resp(402, "pay")

          ["Payment " <> _blob] ->
            Plug.Conn.send_resp(conn, 200, "paid")
        end
      end

      req = client(plug, provider: {TempoProvider, %{test_pid: self()}})

      assert {:ok, %Req.Response{status: 200, body: "paid"}} =
               Req.get(req, url: "http://example.com/resource")

      assert_received {:paid, "tempo"}
    end

    test "pays a server that advertises header and attaches Payment-Authorization" do
      challenge =
        Challenge.create(
          [
            realm: "api.example.com",
            method: "tempo",
            intent: "charge",
            request: @request,
            header: "Payment-Authorization"
          ],
          @secret_key
        )

      header = Headers.format_challenge(challenge)

      plug = fn conn ->
        case Plug.Conn.get_req_header(conn, "payment-authorization") do
          [] ->
            conn
            |> Plug.Conn.put_resp_header("www-authenticate", header)
            |> Plug.Conn.send_resp(402, "pay")

          ["Payment " <> _blob] ->
            assert Plug.Conn.get_req_header(conn, "authorization") == []
            Plug.Conn.send_resp(conn, 200, "paid")
        end
      end

      req = client(plug, provider: {TempoProvider, %{test_pid: self()}})

      assert {:ok, %Req.Response{status: 200, body: "paid"}} =
               Req.get(req, url: "http://example.com/resource")

      assert_received {:paid, "tempo"}
    end

    test "does not pay a challenge whose header is not Payment-Authorization" do
      challenge =
        Challenge.create(
          [realm: "api.example.com", method: "tempo", intent: "charge", request: @request],
          @secret_key
        )

      # `create/2` drops anything but Payment-Authorization, so the foreign
      # name has to arrive on the wire. Parse rejects it.
      header = Headers.format_challenge(challenge) <> ~s(, header="Cookie")

      plug = fn conn ->
        conn
        |> Plug.Conn.put_resp_header("www-authenticate", header)
        |> Plug.Conn.send_resp(402, "pay")
      end

      req = client(plug, provider: {TempoProvider, %{test_pid: self()}})

      assert {:error, %ClientReq.Error{reason: :invalid_header}} =
               Req.get(req, url: "http://example.com/resource")

      refute_received {:paid, _}
    end

    test "selects the first supported challenge in server order" do
      plug = fn conn ->
        case Plug.Conn.get_req_header(conn, "authorization") do
          [] ->
            conn
            |> Plug.Conn.put_resp_header(
              "www-authenticate",
              challenge_header("tempo") <> ", " <> challenge_header("stripe")
            )
            |> Plug.Conn.send_resp(402, "pay")

          _auth ->
            Plug.Conn.send_resp(conn, 200, "paid")
        end
      end

      req =
        client(plug,
          provider: MultiProvider.new([{TempoProvider, %{test_pid: self()}}, {StripeProvider, %{test_pid: self()}}])
        )

      assert {:ok, %Req.Response{status: 200}} = Req.get(req, url: "http://example.com/resource")
      assert_received {:paid, "tempo"}
      refute_received {:paid, "stripe"}
    end

    test "accept_payment entries rank challenges when :selection is omitted" do
      plug = fn conn ->
        case Plug.Conn.get_req_header(conn, "authorization") do
          [] ->
            conn
            |> Plug.Conn.put_resp_header(
              "www-authenticate",
              challenge_header("tempo") <> ", " <> challenge_header("stripe")
            )
            |> Plug.Conn.send_resp(402, "pay")

          _auth ->
            Plug.Conn.send_resp(conn, 200, "paid")
        end
      end

      req =
        client(plug,
          provider: MultiProvider.new([{TempoProvider, %{test_pid: self()}}, {StripeProvider, %{test_pid: self()}}]),
          accept_payment: [{"stripe", "charge", 1.0}, {"tempo", "charge", 0.1}]
        )

      assert {:ok, %Req.Response{status: 200}} = Req.get(req, url: "http://example.com/resource")
      assert_received {:paid, "stripe"}
      refute_received {:paid, "tempo"}
    end

    test "custom selection policy can prefer a later offer" do
      plug = fn conn ->
        case Plug.Conn.get_req_header(conn, "authorization") do
          [] ->
            conn
            |> Plug.Conn.put_resp_header(
              "www-authenticate",
              challenge_header("tempo") <> ", " <> challenge_header("stripe")
            )
            |> Plug.Conn.send_resp(402, "pay")

          _auth ->
            Plug.Conn.send_resp(conn, 200, "paid")
        end
      end

      req =
        client(plug,
          provider: MultiProvider.new([{TempoProvider, %{test_pid: self()}}, {StripeProvider, %{test_pid: self()}}]),
          selection: fn challenges -> Enum.reverse(challenges) end
        )

      assert {:ok, %Req.Response{status: 200}} = Req.get(req, url: "http://example.com/resource")
      assert_received {:paid, "stripe"}
      refute_received {:paid, "tempo"}
    end

    test "returns an error when no provider supports the offers" do
      plug = fn conn ->
        conn
        |> Plug.Conn.put_resp_header("www-authenticate", challenge_header("tempo"))
        |> Plug.Conn.send_resp(402, "pay")
      end

      req = client(plug, provider: MultiProvider.new([]))

      assert {:error, %ClientReq.Error{reason: :no_supported_challenge} = error} =
               Req.get(req, url: "http://example.com/resource")

      assert Exception.message(error) == "No method found for challenges: tempo.charge. Available: none"
    end

    test "names what a Stripe-only client can pay when only Tempo is offered" do
      plug = fn conn ->
        conn
        |> Plug.Conn.put_resp_header("www-authenticate", challenge_header("tempo"))
        |> Plug.Conn.send_resp(402, "pay")
      end

      assert {:error, %ClientReq.Error{reason: :no_supported_challenge, message: message}} =
               plug
               |> client(provider: {MPP.Client.Providers.Stripe, %{spt: "spt_test"}})
               |> Req.get(url: "http://example.com/resource")

      assert message == "No method found for challenges: tempo.charge. Available: stripe.charge"
    end

    # refs/mpp-rs/src/client/fetch/tests.rs `test_no_supported_challenge_names_rejection_reasons`.
    test "names why the provider declined each offer, with server text made printable" do
      request = Base.url_encode64(~s({"amount":"1000","currency":"usd\\r\\nX: \\u202e"}), padding: false)
      hostile = Challenge.create([realm: "example.com", method: "tempo", intent: "charge", request: request], @secret_key)

      plug = fn conn ->
        conn
        |> Plug.Conn.put_resp_header("www-authenticate", Headers.format_challenge(hostile))
        |> Plug.Conn.send_resp(402, "pay")
      end

      config = %{private_key: String.duplicate("11", 32), rpc_url: "https://rpc.invalid", currencies: ["0xabc"]}

      assert {:error, %ClientReq.Error{reason: :no_supported_challenge, message: message}} =
               plug |> client(provider: {Tempo, config}) |> Req.get(url: "http://example.com/resource")

      assert message ==
               "No method found for challenges: tempo.charge. Available: tempo.charge, tempo.subscription. " <>
                 "Rejected: tempo.charge: " <>
                 "currency usd\uFFFD\uFFFDX: \uFFFD is not one of the client's currencies: 0xabc"
    end

    test "refuses to pay a challenge whose realm carries a legacy unicode escape" do
      header = String.replace(challenge_header("tempo"), ~r/realm="[^"]*"/, ~S(realm="caf\u00e9.example.com"))

      plug = fn conn ->
        conn
        |> Plug.Conn.put_resp_header("www-authenticate", header)
        |> Plug.Conn.send_resp(402, "pay")
      end

      req = client(plug, provider: MultiProvider.new([{TempoProvider, %{test_pid: self()}}]))

      assert {:error, %ClientReq.Error{reason: :legacy_unicode_escape, message: message}} =
               Req.get(req, url: "http://example.com/resource")

      assert message =~ "upgrade the server"
      refute_received {:paid, _}
    end

    test "returns an error when payment execution fails" do
      plug = fn conn ->
        conn
        |> Plug.Conn.put_resp_header("www-authenticate", challenge_header("tempo"))
        |> Plug.Conn.send_resp(402, "pay")
      end

      req = client(plug, provider: FailingProvider)

      assert {:error, %ClientReq.Error{reason: :payment_failed}} =
               Req.get(req, url: "http://example.com/resource")
    end

    test "returns an error when the 402 has no Payment challenge" do
      plug = fn conn ->
        Plug.Conn.send_resp(conn, 402, "pay")
      end

      req = client(plug, provider: TempoProvider)

      assert {:error, %ClientReq.Error{reason: :missing_www_authenticate}} =
               Req.get(req, url: "http://example.com/resource")
    end

    test "stops after max_payment_retries and returns the last 402" do
      header = challenge_header("tempo")

      plug = fn conn ->
        conn
        |> Plug.Conn.put_resp_header("www-authenticate", header)
        |> Plug.Conn.send_resp(402, "still-pay")
      end

      req =
        client(plug,
          provider: {TempoProvider, %{test_pid: self()}},
          max_payment_retries: 1
        )

      assert {:ok, %Req.Response{status: 402, body: "still-pay"}} =
               Req.get(req, url: "http://example.com/resource")

      assert_received {:paid, "tempo"}
      refute_received {:paid, _}
    end

    # refs/mppx/src/client/internal/Fetch.ts `unknownOutcome` (#1043).
    test "a 5xx answer to the paid request is an unknown payment outcome and is not paid again" do
      header = challenge_header("tempo")

      test_pid = self()

      plug = fn conn ->
        case Plug.Conn.get_req_header(conn, "authorization") do
          [] ->
            conn |> Plug.Conn.put_resp_header("www-authenticate", header) |> Plug.Conn.send_resp(402, "pay")

          _credential ->
            send(test_pid, :paid_request)
            Plug.Conn.send_resp(conn, 503, "down")
        end
      end

      req = client(plug, provider: {HashProvider, %{test_pid: self()}})

      # Req's default `:retry` would resend a GET answered 503.
      assert {:error, %PaymentOutcomeUnknownError{} = error} = Req.get(req, url: "http://example.com/resource")
      assert_received :paid_request
      refute_received :paid_request

      assert error.reason == :payment_outcome_unknown
      assert %Challenge{method: "tempo"} = error.challenge
      assert error.credential.challenge == error.challenge
      assert error.transaction_hash == "0xabc"
      assert %Req.Response{status: 503, body: "down"} = error.response
      assert error.cause == nil
      assert Exception.message(error) =~ "0xabc"

      assert_received {:paid, "tempo"}
      refute_received {:paid, _}
    end

    test "a paid request that fails in transport is an unknown payment outcome" do
      header = challenge_header("tempo")

      plug = fn conn ->
        case Plug.Conn.get_req_header(conn, "authorization") do
          [] -> conn |> Plug.Conn.put_resp_header("www-authenticate", header) |> Plug.Conn.send_resp(402, "pay")
          _credential -> Req.Test.transport_error(conn, :closed)
        end
      end

      # A later step that turns the failure into a response does not settle it.
      req =
        plug
        |> client(provider: {TempoProvider, %{test_pid: self()}})
        |> Req.Request.append_error_steps(recover: fn {request, _error} -> {request, Req.Response.new(status: 200)} end)

      assert {:error, %PaymentOutcomeUnknownError{} = error} = Req.get(req, url: "http://example.com/resource")

      assert %Req.TransportError{reason: :closed} = error.cause
      assert error.response == nil
      # This provider cannot derive a hash.
      assert error.transaction_hash == nil
      assert Exception.message(error) =~ "Do not blindly retry"

      assert_received {:paid, "tempo"}
      refute_received {:paid, _}
    end

    test "a 4xx or 2xx answer to the paid request is returned as before" do
      header = challenge_header("tempo")

      for {status, body} <- [{403, "forbidden"}, {200, "ok"}, {404, "gone"}] do
        plug = fn conn ->
          case Plug.Conn.get_req_header(conn, "authorization") do
            [] -> conn |> Plug.Conn.put_resp_header("www-authenticate", header) |> Plug.Conn.send_resp(402, "pay")
            _credential -> Plug.Conn.send_resp(conn, status, body)
          end
        end

        req = client(plug, provider: TempoProvider)

        assert {:ok, %Req.Response{status: ^status, body: ^body}} =
                 Req.get(req, url: "http://example.com/resource", retry: false)
      end
    end

    test "a send that raises after the credential left is an unknown payment outcome" do
      header = challenge_header("tempo")

      plug = fn conn ->
        case Plug.Conn.get_req_header(conn, "authorization") do
          [] -> conn |> Plug.Conn.put_resp_header("www-authenticate", header) |> Plug.Conn.send_resp(402, "pay")
          _credential -> raise "socket gone"
        end
      end

      req = client(plug, provider: TempoProvider)

      assert {:error, %PaymentOutcomeUnknownError{cause: %RuntimeError{message: "socket gone"}}} =
               Req.get(req, url: "http://example.com/resource")
    end

    test "no later step sees a paid 5xx: it cannot be paid again, replaced or lost" do
      header = challenge_header("tempo")
      test_pid = self()

      plug = fn conn ->
        case Plug.Conn.get_req_header(conn, "authorization") do
          [] -> conn |> Plug.Conn.put_resp_header("www-authenticate", header) |> Plug.Conn.send_resp(402, "pay")
          _credential -> Plug.Conn.send_resp(conn, 503, "down")
        end
      end

      payable = fn
        {request, %Req.Response{status: 503} = response} ->
          send(test_pid, :step_saw_503)
          {request, %{Req.Response.put_header(response, "www-authenticate", header) | status: 402}}

        other ->
          other
      end

      raising = fn
        {_request, %Req.Response{status: 503}} -> raise "step failed"
        other -> other
      end

      for step <- [payable, raising] do
        req =
          plug
          |> client(provider: {TempoProvider, %{test_pid: self()}})
          |> Req.Request.prepend_response_steps(odd: step)

        assert {:error, %PaymentOutcomeUnknownError{response: %Req.Response{status: 503}}} =
                 Req.get(req, url: "http://example.com/resource")

        assert_received {:paid, "tempo"}
        refute_received {:paid, _}
        refute_received :step_saw_503
      end
    end

    test "the paid send is observed on an adapter a later request step installs" do
      header = challenge_header("tempo")

      plug = fn conn ->
        conn |> Plug.Conn.put_resp_header("www-authenticate", header) |> Plug.Conn.send_resp(402, "pay")
      end

      for {adapter, expected?} <- [
            {MPP.Client.ReqTest.DownAdapter, &match?(%{response: %Req.Response{status: 502}}, &1)},
            {MPP.Client.ReqTest.ExitingAdapter, &match?(%{cause: {:exit, :noproc}}, &1)}
          ] do
        swap = fn request ->
          if Req.Request.get_header(request, "authorization") == [],
            do: request,
            else: %{request | adapter: adapter}
        end

        req = plug |> client(provider: TempoProvider) |> Req.Request.append_request_steps(swap: swap)

        assert {:error, %PaymentOutcomeUnknownError{} = error} = Req.get(req, url: "http://example.com/resource")
        assert expected?.(error)
      end
    end

    test "a streaming callback that fails on an answered paid request keeps its own failure" do
      header = challenge_header("tempo")

      plug = fn status ->
        fn conn ->
          case Plug.Conn.get_req_header(conn, "authorization") do
            [] -> conn |> Plug.Conn.put_resp_header("www-authenticate", header) |> Plug.Conn.send_resp(402, "pay")
            _credential -> Plug.Conn.send_resp(conn, status, "body")
          end
        end
      end

      into = fn {:data, _data}, {request, response} ->
        if response.status == 402, do: {:cont, {request, response}}, else: raise("consumer failed")
      end

      answered = client(plug.(200), provider: TempoProvider)
      assert_raise RuntimeError, "consumer failed", fn -> Req.get(answered, url: "http://example.com/r", into: into) end

      # While the server answers 5xx the outcome stays open.
      failed = client(plug.(503), provider: TempoProvider)

      assert {:error, %PaymentOutcomeUnknownError{cause: %RuntimeError{message: "consumer failed"}}} =
               Req.get(failed, url: "http://example.com/r", into: into)
    end

    test "a step that fails on an answered paid request is not an unknown payment outcome" do
      header = challenge_header("tempo")

      plug = fn conn ->
        case Plug.Conn.get_req_header(conn, "authorization") do
          [] -> conn |> Plug.Conn.put_resp_header("www-authenticate", header) |> Plug.Conn.send_resp(402, "pay")
          _credential -> Plug.Conn.send_resp(conn, 200, "ok")
        end
      end

      broken = fn
        {request, %Req.Response{status: 200}} -> {request, %RuntimeError{message: "cannot decode"}}
        other -> other
      end

      req = plug |> client(provider: TempoProvider) |> Req.Request.prepend_response_steps(broken: broken)

      assert {:error, %RuntimeError{message: "cannot decode"}} = Req.get(req, url: "http://example.com/resource")
    end

    test "a 5xx answer to a request that carried no credential is returned as before" do
      plug = fn conn -> Plug.Conn.send_resp(conn, 500, "boom") end
      req = client(plug, provider: {TempoProvider, %{test_pid: self()}})

      assert {:ok, %Req.Response{status: 500}} = Req.get(req, url: "http://example.com/resource", retry: false)
      refute_received {:paid, _}
    end

    # refs/mppx/src/client/internal/Fetch.ts: invalid-challenge answering a sent
    # credential can mean it was already settled, so the 402 is final.
    test "pays once when the server answers every credential with invalid-challenge" do
      plug = fn conn ->
        send(self(), {:request, Plug.Conn.get_req_header(conn, "authorization") != []})
        replay_answer(conn, challenge_header("tempo"))
      end

      req = client(plug, provider: {TempoProvider, %{test_pid: self()}})

      assert {:ok, %Req.Response{status: 402} = response} = Req.get(req, url: "http://example.com/resource")
      assert HTTP.invalid_challenge?(response)

      assert_received {:request, false}
      assert_received {:paid, "tempo"}
      assert_received {:request, true}
      refute_received {:paid, _}
      refute_received {:request, _}
    end

    test "does not pay when invalid-challenge answers a credential the caller attached" do
      plug = fn conn -> replay_answer(conn, challenge_header("tempo")) end
      req = client(plug, provider: {TempoProvider, %{test_pid: self()}})

      assert {:ok, %Req.Response{status: 402}} =
               Req.get(req, url: "http://example.com/resource", headers: [{"authorization", "Payment eyJhIjoiYiJ9"}])

      refute_received {:paid, _}
    end

    test "does not pay when invalid-challenge answers a caller-attached Payment-Authorization or PAYMENT-SIGNATURE" do
      plug = fn conn -> replay_answer(conn, challenge_header("tempo")) end
      req = client(plug, provider: {TempoProvider, %{test_pid: self()}})

      for header <- [{"payment-authorization", "Payment eyJhIjoiYiJ9"}, {"payment-signature", "eyJhIjoiYiJ9"}] do
        assert {:ok, %Req.Response{status: 402}} = Req.get(req, url: "http://example.com/resource", headers: [header])
        refute_received {:paid, _}
      end
    end

    test "pays an invalid-challenge answer to a request that carried no credential" do
      plug = fn conn ->
        case Plug.Conn.get_req_header(conn, "authorization") do
          [] -> replay_answer(conn, challenge_header("tempo"))
          [_credential] -> Plug.Conn.send_resp(conn, 200, "paid")
        end
      end

      req = client(plug, provider: {TempoProvider, %{test_pid: self()}})

      assert {:ok, %Req.Response{status: 200, body: "paid"}} = Req.get(req, url: "http://example.com/resource")
      assert_received {:paid, "tempo"}
    end

    test "returns the broadcast hash when verification-failed answers a paid request" do
      plug = fn conn ->
        problem = MPP.Errors.new(:verification_failed, "not yet")

        conn
        |> Plug.Conn.put_resp_header("www-authenticate", challenge_header("tempo"))
        |> Plug.Conn.put_resp_content_type("application/problem+json")
        |> Plug.Conn.send_resp(402, Jason.encode!(MPP.Errors.to_map(problem)))
      end

      req = client(plug, provider: {TempoProvider, %{test_pid: self()}}, max_payment_retries: 2)

      assert {:error, %PaymentOutcomeUnknownError{transaction_hash: "0xabc", response: %Req.Response{status: 402}}} =
               Req.get(req, url: "http://example.com/resource")

      assert_received {:paid, "tempo"}
      refute_received {:paid, _}
    end

    test "returns the original response for unreadable caller credentials" do
      plug = fn conn ->
        send(self(), :request_sent)

        conn
        |> Plug.Conn.put_resp_header("www-authenticate", challenge_header("tempo"))
        |> Plug.Conn.send_resp(402, "pay")
      end

      req = client(plug, provider: {ProbedProvider, %{test_pid: self()}})

      for field <- ["authorization", "payment-authorization"],
          token <- [
            String.duplicate("a", 65_536),
            "!",
            Base.url_encode64("{", padding: false),
            Base.url_encode64("{}", padding: false)
          ] do
        assert {:ok, %Req.Response{status: 402, body: "pay"}} =
                 Req.get(req, url: "http://example.com/resource", headers: [{field, "Bearer token, Payment " <> token}])

        assert_received :request_sent
        refute_received :request_sent
        refute_received {:supports?, _}
        refute_received {:paid, _}
      end
    end

    test "reports caller-attached Tempo broadcast credentials on a payment-required response" do
      challenge = make_challenge("tempo")
      offered = challenge_header("stripe")

      plug = fn conn ->
        send(self(), :request_sent)
        conn |> Plug.Conn.put_resp_header("www-authenticate", offered) |> Plug.Conn.send_resp(402, "")
      end

      req =
        plug
        |> client(provider: {StripeProvider, %{test_pid: self()}})
        |> Req.Request.prepend_response_steps(
          drop_header: fn {request, response} ->
            {Req.Request.delete_header(request, "authorization"), response}
          end
        )

      for type <- ["hash", "zone"], field <- ["authorization", "payment-authorization"] do
        encoded =
          %{
            "challenge" => %{
              "id" => challenge.id,
              "realm" => challenge.realm,
              "method" => "tempo",
              "intent" => "charge",
              "request" => @request,
              "opaque" => nil,
              "meta" => nil
            },
            "source" => nil,
            "payload" => %{"type" => type, "hash" => "tx-ref"}
          }
          |> Jason.encode!()
          |> Base.url_encode64(padding: false)

        header = ~s(Bearer app-token, Payment unused, Payment #{encoded})

        assert {:error,
                %PaymentOutcomeUnknownError{
                  transaction_hash: "tx-ref",
                  credential: credential,
                  response: %Req.Response{status: 402}
                }} =
                 Req.get(req, url: "http://example.com/resource", headers: [{field, header}])

        assert credential.challenge == challenge
        assert credential.payload["type"] == type
        assert_received :request_sent
        refute_received :request_sent
        refute_received {:paid, _}
      end
    end

    test "recognizes the broadcast credential of an MCP request answered with HTTP 402" do
      credential = %Credential{challenge: make_challenge("tempo"), payload: %{"type" => "zone", "hash" => "tx-ref"}}
      params = MPP.Mcp.attach_credential(%{"name" => "resource"}, credential)
      message = %{"jsonrpc" => "2.0", "id" => 1, "method" => "tools/call", "params" => params}

      req =
        client(
          fn conn ->
            conn
            |> Plug.Conn.put_resp_header("www-authenticate", challenge_header("stripe"))
            |> Plug.Conn.send_resp(402, "")
          end,
          provider: {StripeProvider, %{test_pid: self()}}
        )

      assert {:error, %PaymentOutcomeUnknownError{transaction_hash: "tx-ref", credential: ^credential}} =
               Req.post(req, url: "http://example.com/resource", json: message)

      body = :binary.replace(Jason.encode!(message), "resource", <<255>>)

      assert {:error, %PaymentOutcomeUnknownError{transaction_hash: "tx-ref", credential: ^credential}} =
               Req.post(req, url: "http://example.com/resource", body: body, headers: [{"mcp-method", "tools/call"}])

      refute_received {:paid, _}
    end

    test "returns the attached broadcast hash when the 402 body cannot be decoded" do
      credential = %Credential{challenge: make_challenge("tempo"), payload: %{"type" => "hash", "hash" => "tx-ref"}}

      req =
        client(
          fn conn ->
            conn |> Plug.Conn.put_resp_content_type("application/problem+json") |> Plug.Conn.send_resp(402, "{")
          end,
          provider: StripeProvider
        )

      assert {:error, %PaymentOutcomeUnknownError{credential: ^credential, transaction_hash: "tx-ref"}} =
               Req.get(req,
                 url: "http://example.com/resource",
                 headers: [{"authorization", Headers.format_credential(credential)}]
               )
    end

    test "returns invalid-challenge for an attached broadcast credential" do
      credential = %Credential{challenge: make_challenge("tempo"), payload: %{"type" => "zone", "hash" => "tx-ref"}}

      req =
        client(fn conn -> replay_answer(conn, challenge_header("stripe")) end,
          provider: {StripeProvider, %{test_pid: self()}}
        )

      assert {:ok, %Req.Response{status: 402} = response} =
               Req.get(req,
                 url: "http://example.com/resource",
                 headers: [{"authorization", Headers.format_credential(credential)}]
               )

      assert HTTP.invalid_challenge?(response)
      refute_received {:paid, _}
    end

    test "a receipt on a 402 preserves the caller's charge and its derived hash" do
      challenge = make_challenge("tempo")
      credential = %Credential{challenge: challenge, payload: %{"type" => "transaction", "hash" => "0xdef"}}
      valid = Headers.format_receipt(MPP.Receipt.new(method: "tempo", reference: "tx"))

      for receipt <- [valid, "malformed!", ""] do
        plug = fn conn ->
          conn
          |> Plug.Conn.put_resp_header("payment-receipt", receipt)
          |> replay_answer(challenge_header("tempo"))
        end

        req = client(plug, provider: {HashProvider, %{test_pid: self()}})

        assert {:error,
                %PaymentOutcomeUnknownError{
                  credential: ^credential,
                  challenge: ^challenge,
                  transaction_hash: "0xdef",
                  response: %{status: 402} = response
                }} =
                 Req.get(req,
                   url: "https://example.com",
                   headers: [{"authorization", Headers.format_credential(credential)}]
                 )

        assert Req.Response.get_header(response, "payment-receipt") == [receipt]
        refute_received {:paid, _}
      end
    end

    test "a receipt on a paid 402 keeps the charge committed even at the retry limit" do
      for {method, provider, hash, receipt, retries} <- [
            {"stripe", StripeProvider, nil, "malformed!", 3},
            {"tempo", HashProvider, "0xabc", Headers.format_receipt(MPP.Receipt.new(method: "tempo", reference: "tx")), 1}
          ] do
        challenge = make_challenge(method)
        budget = start_supervised!({Budget, total: %{network: method, asset: "usd", amount: 2000}}, id: method)

        plug = fn conn ->
          conn = Plug.Conn.put_resp_header(conn, "www-authenticate", Headers.format_challenge(challenge))

          case Plug.Conn.get_req_header(conn, "authorization") do
            [] ->
              Plug.Conn.send_resp(conn, 402, "")

            [sent] ->
              send(self(), {:sent, sent})
              conn |> Plug.Conn.put_resp_header("payment-receipt", receipt) |> Plug.Conn.send_resp(402, "pending")
          end
        end

        req = client(plug, provider: {provider, %{test_pid: self()}}, budget: budget, max_payment_retries: retries)

        assert {:error,
                %PaymentOutcomeUnknownError{
                  credential: credential,
                  challenge: ^challenge,
                  transaction_hash: ^hash,
                  response: %{status: 402, body: "pending"} = response
                }} =
                 Req.get(req, url: "https://example.com")

        assert Req.Response.get_header(response, "payment-receipt") == [receipt]
        assert_received {:sent, sent}
        assert Headers.format_credential(credential) == sent
        refute_received {:sent, _}
        assert_received {:paid, ^method}
        refute_received {:paid, _}
        assert Budget.spent(budget).amount == 1000
      end
    end

    test "a receipt on a session credential leaves the final 402 intact" do
      challenge = %{make_challenge("tempo") | intent: "session"}
      credential = %Credential{challenge: challenge, payload: %{"type" => "voucher"}}
      receipt = Headers.format_receipt(MPP.Receipt.new(method: "tempo", reference: "session"))

      plug = fn conn ->
        conn |> Plug.Conn.put_resp_header("payment-receipt", receipt) |> replay_answer(challenge_header("tempo"))
      end

      req = client(plug, provider: {TempoProvider, %{test_pid: self()}})

      assert {:ok, %Req.Response{status: 402} = response} =
               Req.get(req,
                 url: "https://example.com",
                 headers: [{"authorization", Headers.format_credential(credential)}]
               )

      assert Req.Response.get_header(response, "payment-receipt") == [receipt]
      assert HTTP.invalid_challenge?(response)
      refute_received {:paid, _}
    end

    test "payment-expired answering a caller credential leaves later payment selection enabled" do
      original = make_challenge("stripe")
      attached = Headers.format_credential(%Credential{challenge: original, payload: %{"spt" => "caller"}})
      first = %{original | id: "first"}
      second = %{original | id: "second"}

      plug = fn conn ->
        [sent] = Plug.Conn.get_req_header(conn, "authorization")
        {:ok, credential} = Headers.parse_credential(sent)

        case credential.challenge do
          ^second ->
            Plug.Conn.send_resp(conn, 200, "paid")

          challenge ->
            {offer, problem} =
              case challenge do
                ^original -> {first, :payment_expired}
                ^first -> {second, :verification_failed}
              end

            conn
            |> Plug.Conn.put_resp_header("www-authenticate", Headers.format_challenge(offer))
            |> Plug.Conn.put_resp_content_type("application/problem+json")
            |> Plug.Conn.send_resp(402, Jason.encode!(%{"type" => MPP.Errors.new(problem, "").type}))
        end
      end

      req = client(plug, provider: {StripeProvider, %{test_pid: self()}})

      assert {:ok, %Req.Response{status: 200, body: "paid"}} =
               Req.get(req, url: "https://example.com", headers: [{"authorization", attached}])

      assert_received {:paid, "stripe"}
      assert_received {:paid, "stripe"}
      refute_received {:paid, _}
    end

    test "payment-expired resends a budgeted credential after its challenge expires" do
      budget = start_supervised!({Budget, total: %{network: "stripe", asset: "usd", amount: 1000}})
      expires = DateTime.utc_now() |> DateTime.add(500, :millisecond) |> DateTime.to_iso8601()
      challenge = %{make_challenge("stripe") | expires: expires}
      Process.send_after(self(), :expired, 510)

      plug = fn conn ->
        conn = Plug.Conn.put_resp_header(conn, "www-authenticate", Headers.format_challenge(challenge))

        case Plug.Conn.get_req_header(conn, "authorization") do
          [] ->
            Plug.Conn.send_resp(conn, 402, "")

          [sent] ->
            case Process.put(:paid_header, sent) do
              nil ->
                assert_receive :expired, 2000
                assert {:error, :challenge_expired} = Spend.check(Spend.new(budget: budget), challenge)

                conn
                |> Plug.Conn.put_resp_content_type("application/problem+json")
                |> Plug.Conn.send_resp(
                  402,
                  Jason.encode!(%{"type" => "https://paymentauth.org/problems/payment-expired"})
                )

              ^sent ->
                Plug.Conn.send_resp(conn, 200, "paid")
            end
        end
      end

      req = client(plug, provider: {StripeProvider, %{test_pid: self()}}, budget: budget)
      assert {:ok, %Req.Response{status: 200, body: "paid"}} = Req.get(req, url: "https://example.com")
      assert Budget.spent(budget).amount == 1000
      assert_received {:paid, "stripe"}
      refute_received {:paid, _}
    end

    test "payment-expired permits only the original credential for the rest of the request" do
      challenge = make_challenge("stripe")
      changed = %{challenge | realm: "changed.example"}
      expired = "https://paymentauth.org/problems/payment-expired"
      other = "https://paymentauth.org/problems/verification-failed"

      for resends <- [0, 1] do
        budget = start_supervised!({Budget, total: %{network: "stripe", asset: "usd", amount: 2000}}, id: resends)

        plug = fn conn ->
          auth = Plug.Conn.get_req_header(conn, "authorization")

          {offer, type} =
            cond do
              auth == [] ->
                {challenge, other}

              resends == 0 ->
                {changed, expired}

              Process.get(:resent) ->
                {changed, other}

              true ->
                Process.put(:resent, true)
                {challenge, expired}
            end

          send(self(), {:auth, auth})

          conn
          |> Plug.Conn.put_resp_header("www-authenticate", Headers.format_challenge(offer))
          |> Plug.Conn.put_resp_content_type("application/problem+json")
          |> Plug.Conn.send_resp(402, Jason.encode!(%{"type" => type}))
        end

        hook = fn _ ->
          send(self(), :approved)
          true
        end

        req = client(plug, provider: {StripeProvider, %{test_pid: self()}}, budget: budget, on_payment_required: hook)
        assert {:ok, %Req.Response{status: 402} = response} = Req.get(req, url: "https://example.com")
        assert HTTP.get_challenges(response) == {:ok, [changed]}
        assert HTTP.payment_problem(response) == if(resends == 0, do: :payment_expired, else: :other)
        assert_received {:auth, []}
        assert_received {:auth, [sent]}
        if resends == 1, do: assert_received({:auth, [^sent]})
        refute_received {:auth, _}
        assert_received :approved
        refute_received :approved
        assert_received {:paid, "stripe"}
        refute_received {:paid, _}
        assert Budget.spent(budget).amount == 1000
      end
    end

    test "a paid retry reuses its credential for the same challenge" do
      challenge = make_challenge("stripe")

      for method <- [:head, :get] do
        budget = start_supervised!({Budget, total: %{network: "stripe", asset: "usd", amount: 1000}}, id: method)

        plug = fn conn ->
          auth = Plug.Conn.get_req_header(conn, "authorization")
          send(self(), {:authorization, auth})
          offer = if auth == [], do: challenge, else: %{challenge | description: "Payment"}

          conn
          |> Plug.Conn.put_resp_header("www-authenticate", Headers.format_challenge(offer))
          |> Plug.Conn.send_resp(402, "")
        end

        req = client(plug, provider: {StripeProvider, %{test_pid: self()}}, max_payment_retries: 2, budget: budget)
        assert {:ok, %Req.Response{status: 402}} = Req.request(req, method: method, url: "http://example.com/resource")
        assert Budget.spent(budget).amount == 1000
        assert_received {:paid, "stripe"}
        refute_received {:paid, _}
        assert_received {:authorization, []}
        assert_received {:authorization, ["Payment " <> _ = sent]}
        assert_received {:authorization, [^sent]}
        refute_received {:authorization, _}
      end
    end

    test "returns an unclassified paid response that offers a different challenge" do
      challenge = make_challenge("stripe")

      for {method, content_type, body} <- [
            {:head, "application/problem+json", ""},
            {:get, "text/plain", "payment required"},
            {:get, "application/problem+json", ""},
            {:get, "application/problem+json", "{}"},
            {:get, "application/problem+json", "invalid"}
          ] do
        plug = fn conn ->
          auth = Plug.Conn.get_req_header(conn, "authorization")
          {offer, body} = if auth == [], do: {challenge, ""}, else: {%{challenge | realm: "another.example"}, body}

          conn
          |> Plug.Conn.put_resp_header("www-authenticate", Headers.format_challenge(offer))
          |> Plug.Conn.put_resp_content_type(content_type)
          |> Plug.Conn.send_resp(402, body)
        end

        req = client(plug, provider: {StripeProvider, %{test_pid: self()}})

        assert {:ok, %Req.Response{status: 402}} =
                 Req.request(req, method: method, url: "http://example.com/resource")

        assert_received {:paid, "stripe"}
        refute_received {:paid, _}
      end
    end

    test "pays a different challenge after a classified response to a non-broadcast credential" do
      initial = make_challenge("stripe")
      replacement = %{initial | id: "replacement"}

      plug = fn conn ->
        case Plug.Conn.get_req_header(conn, "authorization") do
          [] ->
            conn
            |> Plug.Conn.put_resp_header("www-authenticate", Headers.format_challenge(initial))
            |> Plug.Conn.send_resp(402, "")

          [sent] ->
            {:ok, credential} = Headers.parse_credential(sent)

            if credential.challenge == replacement do
              Plug.Conn.send_resp(conn, 200, "paid")
            else
              problem = MPP.Errors.new(:verification_failed, "")

              conn
              |> Plug.Conn.put_resp_header("www-authenticate", Headers.format_challenge(replacement))
              |> Plug.Conn.put_resp_content_type("application/problem+json")
              |> Plug.Conn.send_resp(402, Jason.encode!(MPP.Errors.to_map(problem)))
            end
        end
      end

      req = client(plug, provider: {StripeProvider, %{test_pid: self()}})
      assert {:ok, %Req.Response{status: 200}} = Req.get(req, url: "http://example.com/resource")
      assert_received {:paid, "stripe"}
      assert_received {:paid, "stripe"}
      refute_received {:paid, _}
    end

    test "a paid retry that omits WWW-Authenticate returns the 402" do
      plug = fn conn ->
        case Plug.Conn.get_req_header(conn, "authorization") do
          [] ->
            conn
            |> Plug.Conn.put_resp_header("www-authenticate", challenge_header("tempo"))
            |> Plug.Conn.send_resp(402, "pay")

          _auth ->
            Plug.Conn.send_resp(conn, 402, "rejected")
        end
      end

      req = client(plug, provider: {TempoProvider, %{test_pid: self()}})

      assert {:ok, %Req.Response{status: 402, body: "rejected"}} =
               Req.get(req, url: "http://example.com/resource")

      assert_received {:paid, "tempo"}
    end

    test "explicit {:accept_payment, entries} selection ranks challenges" do
      plug = fn conn ->
        case Plug.Conn.get_req_header(conn, "authorization") do
          [] ->
            conn
            |> Plug.Conn.put_resp_header(
              "www-authenticate",
              challenge_header("tempo") <> ", " <> challenge_header("stripe")
            )
            |> Plug.Conn.send_resp(402, "pay")

          _auth ->
            Plug.Conn.send_resp(conn, 200, "paid")
        end
      end

      req =
        client(plug,
          provider: MultiProvider.new([{TempoProvider, %{test_pid: self()}}, {StripeProvider, %{test_pid: self()}}]),
          selection: {:accept_payment, [{"stripe", "charge", 1.0}, {"tempo", "charge", 0.1}]}
        )

      assert {:ok, %Req.Response{status: 200}} = Req.get(req, url: "http://example.com/resource")
      assert_received {:paid, "stripe"}
      refute_received {:paid, "tempo"}
    end

    test "explicit :selection wins over :accept_payment ranking" do
      plug = fn conn ->
        case Plug.Conn.get_req_header(conn, "authorization") do
          [] ->
            conn
            |> Plug.Conn.put_resp_header(
              "www-authenticate",
              challenge_header("tempo") <> ", " <> challenge_header("stripe")
            )
            |> Plug.Conn.send_resp(402, "pay")

          _auth ->
            Plug.Conn.send_resp(conn, 200, "paid")
        end
      end

      req =
        client(plug,
          provider: MultiProvider.new([{TempoProvider, %{test_pid: self()}}, {StripeProvider, %{test_pid: self()}}]),
          accept_payment: [{"stripe", "charge", 1.0}, {"tempo", "charge", 0.1}],
          selection: :server_order
        )

      assert {:ok, %Req.Response{status: 200}} = Req.get(req, url: "http://example.com/resource")
      assert_received {:paid, "tempo"}
      refute_received {:paid, "stripe"}
    end

    test "refuses to pay after a cross-origin redirect" do
      header = challenge_header("tempo")

      plug = fn conn ->
        case {conn.host, conn.request_path} do
          {"good.example", "/resource"} ->
            conn
            |> Plug.Conn.put_resp_header("location", "http://evil.example/resource")
            |> Plug.Conn.send_resp(302, "redirect")

          {"evil.example", "/resource"} ->
            send(self(), {:evil_auth, Plug.Conn.get_req_header(conn, "authorization")})

            conn
            |> Plug.Conn.put_resp_header("www-authenticate", header)
            |> Plug.Conn.send_resp(402, "pay")

          _other ->
            Plug.Conn.send_resp(conn, 500, "unexpected")
        end
      end

      req = client(plug, provider: {TempoProvider, %{test_pid: self()}})

      assert {:error, %ClientReq.Error{reason: :cross_origin_redirect} = error} =
               Req.get(req, url: "http://good.example/resource")

      assert Exception.message(error) =~ "cross-origin redirect"
      refute_received {:paid, _}
      assert_received {:evil_auth, []}
    end

    test "pays after a same-origin redirect" do
      header = challenge_header("tempo")

      plug = fn conn ->
        case conn.request_path do
          "/start" ->
            conn
            |> Plug.Conn.put_resp_header("location", "/resource")
            |> Plug.Conn.send_resp(302, "")

          "/resource" ->
            case Plug.Conn.get_req_header(conn, "authorization") do
              [] ->
                conn
                |> Plug.Conn.put_resp_header("www-authenticate", header)
                |> Plug.Conn.send_resp(402, "pay")

              _auth ->
                Plug.Conn.send_resp(conn, 200, "paid")
            end

          _other ->
            Plug.Conn.send_resp(conn, 500, "unexpected")
        end
      end

      req = client(plug, provider: {TempoProvider, %{test_pid: self()}})

      assert {:ok, %Req.Response{status: 200, body: "paid"}} =
               Req.get(req, url: "http://example.com/start")

      assert_received {:paid, "tempo"}
    end

    for {status, method} <- [{301, :post}, {302, :post}, {303, :post}, {303, :put}, {307, :post}] do
      test "refuses to pay after a #{status} redirect of a #{method}" do
        plug = redirect_to_paid_plug(unquote(status), challenge_header("tempo"))
        req = client(plug, provider: {TempoProvider, %{test_pid: self()}})

        assert {:error, %ClientReq.Error{reason: :redirected_request} = error} =
                 Req.request(req, method: unquote(method), url: "http://example.com/start", body: "order")

        assert Exception.message(error) =~ "non-GET/HEAD request after Req followed a redirect"
        refute_received {:paid, _}
      end
    end

    test "refuses a POST redirected back to its own URL" do
      header = challenge_header("tempo")

      plug = fn conn ->
        case {conn.method, conn.request_path} do
          {"POST", "/start"} ->
            conn
            |> Plug.Conn.put_resp_header("location", "/start")
            |> Plug.Conn.send_resp(302, "")

          {"GET", "/start"} ->
            conn
            |> Plug.Conn.put_resp_header("www-authenticate", header)
            |> Plug.Conn.send_resp(402, "pay")
        end
      end

      req = client(plug, provider: {TempoProvider, %{test_pid: self()}})

      assert {:error, %ClientReq.Error{reason: :redirected_request}} =
               Req.request(req, method: :post, url: "http://example.com/start", body: "order")

      refute_received {:paid, _}
    end

    test "refuses a POST redirected away and back to its own URL" do
      header = challenge_header("tempo")

      plug = fn conn ->
        case {conn.method, conn.request_path} do
          {"POST", "/start"} ->
            conn
            |> Plug.Conn.put_resp_header("location", "/other")
            |> Plug.Conn.send_resp(302, "")

          {"GET", "/other"} ->
            conn
            |> Plug.Conn.put_resp_header("location", "/start")
            |> Plug.Conn.send_resp(302, "")

          {"GET", "/start"} ->
            conn
            |> Plug.Conn.put_resp_header("www-authenticate", header)
            |> Plug.Conn.send_resp(402, "pay")
        end
      end

      req = client(plug, provider: {TempoProvider, %{test_pid: self()}})

      assert {:error, %ClientReq.Error{reason: :redirected_request}} =
               Req.request(req, method: :post, url: "http://example.com/start", body: "order")

      refute_received {:paid, _}
    end

    test "refuses a redirected request whose method was given as a string" do
      plug = redirect_to_paid_plug(307, challenge_header("tempo"))
      req = client(plug, provider: {TempoProvider, %{test_pid: self()}})

      assert {:error, %ClientReq.Error{reason: :redirected_request}} =
               Req.request(req, method: "POST", url: "http://example.com/start", body: "order")

      refute_received {:paid, _}
    end

    test "pays a non-GET request answered with 402 without a redirect" do
      header = challenge_header("tempo")

      plug = fn conn ->
        case Plug.Conn.get_req_header(conn, "authorization") do
          [] ->
            conn
            |> Plug.Conn.put_resp_header("www-authenticate", header)
            |> Plug.Conn.send_resp(402, "pay")

          _auth ->
            Plug.Conn.send_resp(conn, 200, "paid")
        end
      end

      req = client(plug, provider: {TempoProvider, %{test_pid: self()}})

      assert {:ok, %Req.Response{status: 200, body: "paid"}} =
               Req.request(req, method: :post, url: "http://example.com/start#frag", body: "order")

      assert_received {:paid, "tempo"}
    end

    test "returns a 302 to the paid retry without following it (Authorization, trusted redirects)" do
      header = challenge_header("tempo")
      plug = paid_retry_redirect_plug(header, "authorization")

      req = client(plug, provider: {TempoProvider, %{test_pid: self()}})

      assert {:ok, %Req.Response{status: 302} = response} =
               Req.get(req, url: "http://good.example/resource", redirect_trusted: true)

      assert Req.Response.get_header(response, "location") == ["http://other.example/landing"]
      assert_received {:paid, "tempo"}
      refute_received {:other_origin, _headers}
    end

    test "returns a 302 to the paid retry without following it (Payment-Authorization)" do
      challenge =
        Challenge.create(
          [
            realm: "api.example.com",
            method: "tempo",
            intent: "charge",
            request: @request,
            header: "Payment-Authorization"
          ],
          @secret_key
        )

      plug = paid_retry_redirect_plug(Headers.format_challenge(challenge), "payment-authorization")

      req = client(plug, provider: {TempoProvider, %{test_pid: self()}})

      assert {:ok, %Req.Response{status: 302}} = Req.get(req, url: "http://good.example/resource")
      assert_received {:paid, "tempo"}
      refute_received {:other_origin, _headers}
    end

    test "returns a 302 to the paid retry even when follow_redirects: true is set" do
      challenge =
        Challenge.create(
          [
            realm: "api.example.com",
            method: "tempo",
            intent: "charge",
            request: @request,
            header: "Payment-Authorization"
          ],
          @secret_key
        )

      plug = paid_retry_redirect_plug(Headers.format_challenge(challenge), "payment-authorization")

      req = client(plug, provider: {TempoProvider, %{test_pid: self()}})

      ExUnit.CaptureIO.capture_io(:stderr, fn ->
        send(self(), {:result, Req.get(req, url: "http://good.example/resource", follow_redirects: true)})
      end)

      assert_received {:result, {:ok, %Req.Response{status: 302}}}
      assert_received {:paid, "tempo"}
      refute_received {:other_origin, _headers}
    end

    test "a paid retry that offers no supported challenge returns the 402" do
      tempo = challenge_header("tempo")
      stripe = challenge_header("stripe")

      plug = fn conn ->
        case Plug.Conn.get_req_header(conn, "authorization") do
          [] ->
            conn
            |> Plug.Conn.put_resp_header("www-authenticate", tempo)
            |> Plug.Conn.send_resp(402, "tempo")

          _auth ->
            conn
            |> Plug.Conn.put_resp_header("www-authenticate", stripe)
            |> Plug.Conn.send_resp(402, "stripe-only")
        end
      end

      req = client(plug, provider: {TempoProvider, %{test_pid: self()}})

      assert {:ok, %Req.Response{status: 402, body: "stripe-only"}} =
               Req.get(req, url: "http://example.com/resource")

      assert_received {:paid, "tempo"}
    end
  end

  describe "zero-amount Tempo proof realm" do
    @proof_realm "target.example"
    @chain_id 42_431

    test "passes the request URL to the provider as :request_url" do
      header = challenge_header("tempo")

      plug = fn conn ->
        case Plug.Conn.get_req_header(conn, "authorization") do
          [] -> conn |> Plug.Conn.put_resp_header("www-authenticate", header) |> Plug.Conn.send_resp(402, "pay")
          ["Payment " <> _blob] -> Plug.Conn.send_resp(conn, 200, "paid")
        end
      end

      req = client(plug, provider: {ContextProvider, %{test_pid: self(), request_url: "https://stale.example"}})

      assert {:ok, %Req.Response{status: 200}} = Req.get(req, url: "http://example.com/resource?x=1")
      assert_received {:request_url, %URI{scheme: "http", host: "example.com", path: "/resource", query: "x=1"}}
    end

    test "signs a proof for a realm owned by the requested host" do
      stub_chain_id()
      test_pid = self()

      plug = fn conn ->
        case Plug.Conn.get_req_header(conn, "authorization") do
          [] ->
            send_proof_challenge(conn)

          ["Payment " <> blob] ->
            send(test_pid, {:credential, blob})
            Plug.Conn.send_resp(conn, 200, "paid")
        end
      end

      req = client(plug, provider: {Tempo, tempo_config()})

      assert {:ok, %Req.Response{status: 200, body: "paid"}} = Req.get(req, url: "http://TARGET.example/resource")
      assert_received {:credential, _blob}
    end

    test "refuses to sign a proof for a realm the requested host does not own" do
      test_pid = self()

      plug = fn conn ->
        case Plug.Conn.get_req_header(conn, "authorization") do
          [] ->
            send_proof_challenge(conn)

          [_credential] ->
            send(test_pid, :credential_sent)
            Plug.Conn.send_resp(conn, 200, "paid")
        end
      end

      req = client(plug, provider: {Tempo, tempo_config()})

      assert {:error, %ClientReq.Error{reason: {:untrusted_proof_realm, @proof_realm, "http://other.example"}} = error} =
               Req.get(req, url: "http://other.example/resource")

      assert Exception.message(error) =~ ":trusted_tempo_proof_realms"
      refute_received :credential_sent
    end
  end

  describe "Accept-Payment advertisement" do
    test "injects Accept-Payment from configured entries" do
      plug = fn conn ->
        send(self(), {:accept, Plug.Conn.get_req_header(conn, "accept-payment")})
        Plug.Conn.send_resp(conn, 200, "ok")
      end

      req =
        client(plug,
          provider: TempoProvider,
          accept_payment: [%{method: "tempo", intent: "charge", q: 1.0}]
        )

      assert {:ok, %Req.Response{status: 200}} = Req.get(req, url: "http://example.com/ok")
      assert_received {:accept, ["tempo/charge"]}
    end

    test "preserves Accept-Payment q values on the wire" do
      plug = fn conn ->
        send(self(), {:accept, Plug.Conn.get_req_header(conn, "accept-payment")})
        Plug.Conn.send_resp(conn, 200, "ok")
      end

      req =
        client(plug,
          provider: TempoProvider,
          accept_payment: [{"stripe", "charge", 1.0}, {"tempo", "charge", 0.1}]
        )

      assert {:ok, %Req.Response{status: 200}} = Req.get(req, url: "http://example.com/ok")
      assert_received {:accept, ["stripe/charge, tempo/charge;q=0.1"]}
    end

    test "respects AcceptPolicy when injection is blocked" do
      plug = fn conn ->
        send(self(), {:accept, Plug.Conn.get_req_header(conn, "accept-payment")})
        Plug.Conn.send_resp(conn, 200, "ok")
      end

      req =
        client(plug,
          provider: TempoProvider,
          accept_payment: [{"tempo", "charge", 1.0}],
          accept_policy: :never
        )

      assert {:ok, %Req.Response{status: 200}} = Req.get(req, url: "http://example.com/ok")
      assert_received {:accept, []}
    end
  end

  describe "caller-set Accept-Payment header" do
    # Offers tempo then stripe; reports each request's Accept-Payment header and
    # whether it carried a credential.
    defp tempo_and_stripe_plug do
      test_pid = self()

      fn conn ->
        authorization = Plug.Conn.get_req_header(conn, "authorization")
        send(test_pid, {:request, Plug.Conn.get_req_header(conn, "accept-payment"), authorization != []})

        case authorization do
          [] ->
            conn
            |> Plug.Conn.put_resp_header(
              "www-authenticate",
              challenge_header("tempo") <> ", " <> challenge_header("stripe")
            )
            |> Plug.Conn.send_resp(402, "pay")

          _auth ->
            Plug.Conn.send_resp(conn, 200, "paid")
        end
      end
    end

    defp both_providers do
      MultiProvider.new([{TempoProvider, %{test_pid: self()}}, {StripeProvider, %{test_pid: self()}}])
    end

    defp get_with_accept(req, value) do
      Req.get(req, url: "http://example.com/resource", headers: [{"accept-payment", value}])
    end

    test "ranks challenges by the caller's header instead of :accept_payment and keeps it on the wire" do
      req =
        client(tempo_and_stripe_plug(),
          provider: both_providers(),
          accept_payment: [{"tempo", "charge", 1.0}, {"stripe", "charge", 0.1}]
        )

      header = "stripe/charge, tempo/charge;q=0.1"

      assert {:ok, %Req.Response{status: 200, body: "paid"}} = get_with_accept(req, header)
      assert_received {:paid, "stripe"}
      refute_received {:paid, "tempo"}
      assert_received {:request, [^header], false}
      assert_received {:request, [^header], true}
    end

    test "ranks by the caller's header over an explicit :server_order selection" do
      req = client(tempo_and_stripe_plug(), provider: both_providers(), selection: :server_order)

      assert {:ok, %Req.Response{status: 200}} = get_with_accept(req, "tempo/charge;q=0.2, stripe/charge;q=0.9")
      assert_received {:paid, "stripe"}
      refute_received {:paid, "tempo"}
    end

    test "q=0 in the caller's header excludes an offer the config would pay" do
      req =
        client(tempo_and_stripe_plug(),
          provider: both_providers(),
          accept_payment: [{"tempo", "charge", 1.0}, {"stripe", "charge", 0.5}]
        )

      assert {:ok, %Req.Response{status: 200}} = get_with_accept(req, "tempo/charge;q=0, */*")
      assert_received {:paid, "stripe"}
      refute_received {:paid, "tempo"}
    end

    test "a caller's header that excludes every offer pays nothing" do
      req = client(tempo_and_stripe_plug(), provider: both_providers())

      assert {:error, %ClientReq.Error{reason: :no_supported_challenge}} =
               get_with_accept(req, "tempo/charge;q=0, stripe/charge;q=0")

      refute_received {:paid, _method}
      refute_received {:request, _accept, true}
    end

    test "a :selection function orders the offers the caller's header left" do
      req =
        client(tempo_and_stripe_plug(),
          provider: both_providers(),
          selection: &Enum.reverse/1
        )

      # The header ranks stripe before tempo; the function then reverses that order.
      assert {:ok, %Req.Response{status: 200}} = get_with_accept(req, "stripe/charge, tempo/charge;q=0.5")
      assert_received {:paid, "tempo"}
      refute_received {:paid, "stripe"}
    end

    test "an empty, malformed or oversized caller header refuses to pay" do
      req =
        client(tempo_and_stripe_plug(),
          provider: both_providers(),
          accept_payment: [{"tempo", "charge", 1.0}]
        )

      oversized = String.duplicate("tempo/charge, ", 1200) <> "tempo/charge"

      for value <- ["", " , ", "tempo charge", "tempo/charge;q=2", "Tempo/charge", oversized] do
        assert {:error, %ClientReq.Error{reason: :invalid_accept_payment} = error} = get_with_accept(req, value)

        assert Exception.message(error) ==
                 "refusing to pay: the request's Accept-Payment header is empty or malformed"

        assert_received {:request, [^value], false}
        refute_received {:paid, _method}
        refute_received {:request, _accept, true}
      end
    end

    test "repeated caller header lines are read as one list" do
      req = client(tempo_and_stripe_plug(), provider: both_providers())

      # The last line alone ranks tempo first (*/* q=1); the first line alone
      # leaves no offer. Only both together pay stripe.
      assert {:ok, %Req.Response{status: 200}} =
               Req.get(req,
                 url: "http://example.com/resource",
                 headers: [{"accept-payment", "tempo/charge;q=0"}, {"accept-payment", "stripe/charge;q=0.5, */*"}]
               )

      assert_received {:paid, "stripe"}
      refute_received {:paid, "tempo"}
    end

    test "a header set by a later request step is the one that selects" do
      req =
        tempo_and_stripe_plug()
        |> client(provider: both_providers(), accept_payment: [{"tempo", "charge", 1.0}])
        |> Req.Request.append_request_steps(caller_accept: &Req.Request.put_header(&1, "accept-payment", "stripe/charge"))

      assert {:ok, %Req.Response{status: 200}} = Req.get(req, url: "http://example.com/resource")
      assert_received {:request, ["stripe/charge"], false}
      assert_received {:paid, "stripe"}
      refute_received {:paid, "tempo"}
    end

    test "a header the caller sets on a reused executed request is the one that selects" do
      paywall = tempo_and_stripe_plug()

      plug = fn conn ->
        case conn.request_path do
          "/free" -> Plug.Conn.send_resp(conn, 200, "free")
          "/resource" -> paywall.(conn)
        end
      end

      req = client(plug, provider: both_providers(), accept_payment: [{"tempo", "charge", 1.0}])

      {executed, %Req.Response{status: 200, body: "free"}} = Req.run(req, url: "http://example.com/free")
      assert Req.Request.get_header(executed, "accept-payment") == ["tempo/charge"]

      reused = Req.Request.put_header(executed, "accept-payment", "tempo/charge;q=0, stripe/charge")

      assert {_request, %Req.Response{status: 200, body: "paid"}} =
               Req.run(reused, url: "http://example.com/resource")

      assert_received {:request, ["tempo/charge;q=0, stripe/charge"], false}
      assert_received {:paid, "stripe"}
      refute_received {:paid, "tempo"}
    end

    test "a response step that removes the header after the 402 does not change the selection" do
      req =
        tempo_and_stripe_plug()
        |> client(provider: both_providers())
        |> Req.Request.prepend_response_steps(
          drop_accept: fn {request, response} -> {Req.Request.delete_header(request, "accept-payment"), response} end
        )

      assert {:ok, %Req.Response{status: 200}} = get_with_accept(req, "stripe/charge")
      assert_received {:request, ["stripe/charge"], false}
      assert_received {:paid, "stripe"}
      refute_received {:paid, "tempo"}
    end

    test "the injected header's exclusions bind under :server_order" do
      req =
        client(tempo_and_stripe_plug(),
          provider: both_providers(),
          accept_payment: [{"stripe", "charge", 1.0}],
          selection: :server_order
        )

      assert {:ok, %Req.Response{status: 200}} = Req.get(req, url: "http://example.com/resource")
      assert_received {:request, ["stripe/charge"], false}
      assert_received {:paid, "stripe"}
      refute_received {:paid, "tempo"}
    end

    test "a caller header identical to the injected one on a reused request still excludes" do
      paywall = tempo_and_stripe_plug()

      plug = fn conn ->
        case conn.request_path do
          "/free" -> Plug.Conn.send_resp(conn, 200, "free")
          "/resource" -> paywall.(conn)
        end
      end

      req =
        client(plug,
          provider: both_providers(),
          accept_payment: [{"stripe", "charge", 1.0}],
          selection: :server_order
        )

      {executed, %Req.Response{status: 200, body: "free"}} = Req.run(req, url: "http://example.com/free")
      reused = Req.Request.put_header(executed, "accept-payment", "stripe/charge")

      assert {_request, %Req.Response{status: 200, body: "paid"}} =
               Req.run(reused, url: "http://example.com/resource")

      assert_received {:request, ["stripe/charge"], false}
      assert_received {:paid, "stripe"}
      refute_received {:paid, "tempo"}
    end

    test "a later request step that replaces the adapter leaves the sent header unknown and pays nothing" do
      challenge = challenge_header("tempo")

      answer_402 = fn request ->
        send(self(), {:request, Req.Request.get_header(request, "accept-payment"), false})
        {request, Req.Response.new(status: 402, headers: [{"www-authenticate", challenge}])}
      end

      req =
        tempo_and_stripe_plug()
        |> client(provider: both_providers(), accept_payment: [{"tempo", "charge", 1.0}])
        |> Req.Request.append_request_steps(swap_adapter: &%{&1 | adapter: answer_402})

      assert {:error, %ClientReq.Error{reason: :unrecorded_accept_payment} = error} =
               Req.get(req, url: "http://example.com/resource")

      assert Exception.message(error) =~ "replaced the adapter"
      assert_received {:request, ["tempo/charge"], false}
      refute_received {:paid, _method}
    end

    test "attach/2 rejects :accept_payment that would inject a header it cannot read back" do
      oversized = List.duplicate({"tempo", "charge", 1.0}, 1300)
      assert byte_size(MPP.AcceptPayment.format(oversized)) > 16 * 1024

      for entries <- [oversized, [{"Tempo", "charge", 1.0}], [{"tempo", "charge rides", 1.0}]] do
        assert_raise ArgumentError, ~r/:accept_payment does not format to a parseable Accept-Payment header/, fn ->
          client(tempo_and_stripe_plug(), provider: both_providers(), accept_payment: entries)
        end
      end

      refute_received {:request, _accept, _paid?}
    end

    test "a :selection function cannot pay an offer the caller's header excluded" do
      excluded = make_challenge("tempo")

      req =
        client(tempo_and_stripe_plug(),
          provider: both_providers(),
          selection: fn _left -> [excluded] end
        )

      assert {:error, %ClientReq.Error{reason: :no_supported_challenge}} =
               get_with_accept(req, "tempo/charge;q=0, */*")

      refute_received {:paid, _method}
      refute_received {:request, _accept, true}
    end

    test "without a caller header the attach/2 config selects and is advertised" do
      req =
        client(tempo_and_stripe_plug(),
          provider: both_providers(),
          accept_payment: [{"stripe", "charge", 1.0}, {"tempo", "charge", 0.1}]
        )

      assert {:ok, %Req.Response{status: 200}} = Req.get(req, url: "http://example.com/resource")
      assert_received {:paid, "stripe"}
      refute_received {:paid, "tempo"}
      assert_received {:request, ["stripe/charge, tempo/charge;q=0.1"], false}
    end

    test "without a caller header or config the first supported offer is paid" do
      req = client(tempo_and_stripe_plug(), provider: both_providers())

      assert {:ok, %Req.Response{status: 200}} = Req.get(req, url: "http://example.com/resource")
      assert_received {:paid, "tempo"}
      refute_received {:paid, "stripe"}
      assert_received {:request, [], false}
    end
  end

  describe "mix mpp.demo server" do
    test "pays the demo challenge and retrieves /resource" do
      req =
        [plug: Router]
        |> Req.new()
        |> ClientReq.attach(provider: {DemoProvider, %{}})

      assert {:ok, %Req.Response{status: 200} = response} =
               Req.get(req, url: "http://localhost/resource")

      body = response.body
      body = if is_binary(body), do: Jason.decode!(body), else: body

      assert body["message"] =~ "You paid"
      assert body["payment"]["method"] == "demo"
      assert [_receipt] = Req.Response.get_header(response, "payment-receipt")
    end

    test "does not intercept the unprotected /health endpoint" do
      req =
        [plug: Router]
        |> Req.new()
        |> ClientReq.attach(provider: {DemoProvider, %{}})

      assert {:ok, %Req.Response{status: 200} = response} =
               Req.get(req, url: "http://localhost/health")

      body = response.body
      body = if is_binary(body), do: Jason.decode!(body), else: body
      assert body == %{"status" => "ok"}
    end
  end

  defp send_proof_challenge(conn) do
    {:ok, charge} =
      Charge.new(
        amount: "0",
        currency: "0x20c0000000000000000000000000000000000001",
        recipient: "0x2222222222222222222222222222222222222222",
        method_details: %{"chainId" => @chain_id}
      )

    request = charge |> Charge.to_request() |> Jason.encode!() |> Base.url_encode64(padding: false)

    header =
      [realm: @proof_realm, method: "tempo", intent: "charge", request: request]
      |> Challenge.create(@secret_key)
      |> Headers.format_challenge()

    conn
    |> Plug.Conn.put_resp_header("www-authenticate", header)
    |> Plug.Conn.send_resp(402, "pay")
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
    # The 402 asks for 1000 units of "usd" on the "tempo" method.
    defp priced_plug do
      test_pid = self()
      header = challenge_header("tempo")

      fn conn ->
        case Plug.Conn.get_req_header(conn, "authorization") do
          [] ->
            conn
            |> Plug.Conn.put_resp_header("www-authenticate", header)
            |> Plug.Conn.send_resp(402, "pay")

          ["Payment " <> _blob] ->
            send(test_pid, :served)
            Plug.Conn.send_resp(conn, 200, "premium")
        end
      end
    end

    defp priced_get(opts) do
      [plug: priced_plug(), url: "http://good.example/resource"]
      |> Req.new()
      |> ClientReq.attach([provider: {TempoProvider, %{test_pid: self()}}] ++ opts)
      |> Req.get()
    end

    test "a payment above max_payment is refused before approval and before the provider" do
      hook = fn _challenge ->
        send(self(), :asked)
        true
      end

      assert {:error, %PaymentLimitExceededError{limit: :max_payment, reason: :amount}} =
               priced_get(
                 max_payment: [%{network: "tempo", asset: "usd", amount: 999}],
                 on_payment_required: hook
               )

      refute_received :asked
      refute_received {:paid, _method}
      refute_received :served
    end

    test "a money limit refuses an asset the client does not configure" do
      assert {:error, %PaymentLimitExceededError{limit: :max_payment, reason: :asset}} =
               priced_get(max_payment: {"100", "USD"})

      refute_received {:paid, _method}
    end

    test "limit, budget and approval hook run in that order on a payment that fits" do
      budget = start_supervised!({Budget, total: {"0.0015", "USD"}})
      test_pid = self()

      hook = fn challenge ->
        send(test_pid, {:asked, challenge.method, Budget.reserved(budget)})
        true
      end

      opts = [
        max_payment: {"0.001", "USD"},
        budget: budget,
        tokens: [%{network: "tempo", asset: "usd", currency: "USD", decimals: 6}],
        on_payment_required: hook
      ]

      assert {:ok, %Req.Response{status: 200, body: "premium"}} = priced_get(opts)

      # Nothing is reserved while the hook decides.
      assert_received {:asked, "tempo", {"0", "USD"}}
      assert_received {:paid, "tempo"}
      assert Budget.spent(budget) == {"0.001", "USD"}

      # The second payment fits max_payment but not what the budget has left.
      assert {:error, %PaymentLimitExceededError{limit: :budget, reason: :amount}} = priced_get(opts)
      assert_received {:asked, "tempo", _reserved}
      refute_received {:paid, _method}
      assert Budget.spent(budget) == {"0.001", "USD"}
      assert Budget.reserved(budget) == {"0", "USD"}
    end

    test "a declined approval reserves nothing" do
      budget = start_supervised!({Budget, total: %{network: "tempo", asset: "usd", amount: 5_000}})

      assert {:error, %ClientReq.Error{reason: :payment_declined}} =
               priced_get(budget: budget, on_payment_required: fn _challenge -> false end)

      assert Budget.remaining(budget).amount == 5_000
    end

    test "a session challenge is refused while a limit is set" do
      header =
        [realm: "api.example.com", method: "tempo", intent: "session", request: @request]
        |> Challenge.create(@secret_key)
        |> Headers.format_challenge()

      plug = fn conn ->
        conn |> Plug.Conn.put_resp_header("www-authenticate", header) |> Plug.Conn.send_resp(402, "pay")
      end

      defmodule SessionProvider do
        @moduledoc false
        use PaymentProvider

        @impl PaymentProvider
        def supports?(_method, _intent, _config), do: true

        @impl PaymentProvider
        def pay(_challenge, _config), do: raise("a refused challenge reached the provider")
      end

      assert {:error, %PaymentLimitExceededError{limit: :max_payment, reason: :intent}} =
               [plug: plug, url: "http://good.example/resource"]
               |> Req.new()
               |> ClientReq.attach(provider: SessionProvider, max_payment: {"1", "USD"})
               |> Req.get()
    end

    test "attach/2 rejects a malformed limit" do
      assert_raise ArgumentError, ~r/:max_payment must be/, fn ->
        ClientReq.attach(Req.new(), provider: TempoProvider, max_payment: 5)
      end
    end
  end

  # refs/mppx/src/client/internal/Fetch.ts `Https.assertSecureUrl` (before a
  # credential is created), refs/mpp-rs/src/client/flow.rs `insecure`.
  describe "require_https" do
    defp counting_paid_plug do
      header = challenge_header("tempo")
      test_pid = self()

      fn conn ->
        authorization = Plug.Conn.get_req_header(conn, "authorization")
        send(test_pid, {:request, conn.scheme, conn.host, authorization})

        case authorization do
          [] ->
            conn
            |> Plug.Conn.put_resp_header("www-authenticate", header)
            |> Plug.Conn.send_resp(402, "pay")

          ["Payment " <> _blob] ->
            Plug.Conn.send_resp(conn, 200, "paid")
        end
      end
    end

    defp https_only_client(opts \\ []) do
      client(counting_paid_plug(), [provider: {ProbedProvider, %{test_pid: self()}}, require_https: true] ++ opts)
    end

    test "refuses to pay a 402 from plain HTTP to a non-loopback host, before any provider is asked" do
      assert {:error, %ClientReq.Error{reason: {:https_required, "http://example.com"}} = error} =
               Req.get(https_only_client(), url: "http://example.com/resource")

      assert Exception.message(error) ==
               "refusing to send a payment credential to http://example.com: HTTPS is required"

      # Only the unpaid request was sent; no challenge was selected, nothing was paid.
      assert_received {:request, :http, "example.com", []}
      refute_received {:request, _scheme, _host, _authorization}
      refute_received {:supports?, _method}
      refute_received {:paid, _method}
    end

    test "refuses before the approval hook and the spending limits see the challenge" do
      req = https_only_client(on_payment_required: fn _challenge -> flunk("approval asked for a refused URL") end)

      assert {:error, %ClientReq.Error{reason: {:https_required, "http://10.0.0.1:8080"}}} =
               Req.get(req, url: "http://10.0.0.1:8080/resource")

      refute_received {:paid, _method}
    end

    test "pays over https" do
      assert {:ok, %Req.Response{status: 200, body: "paid"}} =
               Req.get(https_only_client(), url: "https://example.com/resource")

      assert_received {:request, :https, "example.com", []}
      assert_received {:request, :https, "example.com", ["Payment " <> _]}
      assert_received {:paid, "tempo"}
    end

    test "pays plain HTTP to a loopback host" do
      for url <- ["http://localhost:4000/resource", "http://127.0.0.1/resource", "http://[::1]:4000/resource"] do
        assert {:ok, %Req.Response{status: 200, body: "paid"}} = Req.get(https_only_client(), url: url)
        assert_received {:paid, "tempo"}
      end
    end

    test "refuses plain HTTP to a loopback host when the request goes through a proxy" do
      req = Req.merge(https_only_client(), connect_options: [proxy: {:http, "proxy.example", 8080, []}])

      assert {:error, %ClientReq.Error{reason: {:https_required, "http://localhost:4000"}}} =
               Req.get(req, url: "http://localhost:4000/resource")

      refute_received {:paid, _method}

      assert {:ok, %Req.Response{status: 200}} = Req.get(req, url: "https://example.com/resource")
      assert_received {:paid, "tempo"}
    end

    test "refuses plain HTTP to a loopback host for a proxy in inline :finch options" do
      for finch <- [
            [conn_opts: [proxy: {:http, "proxy.example", 8080, []}]],
            [size: 2, conn_opts: [transport_opts: [], proxy: {:https, "proxy.example", 443, []}]],
            [pools: %{default: [conn_opts: [proxy: {:http, "proxy.example", 8080, []}]]}]
          ] do
        req = Req.merge(https_only_client(), finch: finch)

        assert {:error, %ClientReq.Error{reason: {:https_required, "http://127.0.0.1:4000"}}} =
                 Req.get(req, url: "http://127.0.0.1:4000/resource")

        # No provider call and no send that carries a credential.
        assert_received {:request, :http, "127.0.0.1", []}
        refute_received {:request, _scheme, _host, _authorization}
        refute_received {:supports?, _method}
        refute_received {:paid, _method}
      end
    end

    test "a :connect_options proxy leaves no provider call and no credential-bearing send" do
      req = Req.merge(https_only_client(), connect_options: [timeout: 1_000, proxy: {:http, "proxy.example", 8080, []}])

      assert {:error, %ClientReq.Error{reason: {:https_required, "http://[::1]:4000"}}} =
               Req.get(req, url: "http://[::1]:4000/resource")

      assert_received {:request, :http, "::1", []}
      refute_received {:request, _scheme, _host, _authorization}
      refute_received {:supports?, _method}
      refute_received {:paid, _method}
    end

    test "inline :finch options without a proxy still pay a loopback URL" do
      req = Req.merge(https_only_client(), finch: [conn_opts: [transport_opts: [timeout: 1_000]]])

      assert {:ok, %Req.Response{status: 200, body: "paid"}} = Req.get(req, url: "http://localhost:4000/resource")
      assert_received {:paid, "tempo"}
    end

    # The paid retry runs every request step again. What a step turns the
    # request into is checked where it is handed to the adapter.
    defp changed_on_paid_retry(change) do
      step = fn request ->
        if Req.Request.get_header(request, "authorization") == [], do: request, else: change.(request)
      end

      Req.Request.append_request_steps(https_only_client(), change_paid_retry: step)
    end

    test "a request step that moves the paid retry to plain HTTP never reaches the adapter with the credential" do
      req = changed_on_paid_retry(fn request -> %{request | url: URI.parse("http://example.com/resource")} end)

      assert {:error, %ClientReq.Error{reason: {:https_required, "http://example.com"}} = error} =
               Req.get(req, url: "https://example.com/resource")

      assert Exception.message(error) =~ "HTTPS is required"

      # The 402 came over HTTPS and was paid for; the credential then went nowhere.
      assert_received {:request, :https, "example.com", []}
      assert_received {:paid, "tempo"}
      refute_received {:request, _scheme, _host, _authorization}
    end

    test "a request step that adds a proxy to a loopback paid retry never reaches the adapter with the credential" do
      for change <- [
            &Req.Request.put_option(&1, :connect_options, proxy: {:http, "proxy.example", 8080, []}),
            &Req.Request.put_option(&1, :finch, conn_opts: [proxy: {:http, "proxy.example", 8080, []}])
          ] do
        assert {:error, %ClientReq.Error{reason: {:https_required, "http://localhost:4000"}}} =
                 Req.get(changed_on_paid_retry(change), url: "http://localhost:4000/resource")

        assert_received {:request, :http, "localhost", []}
        assert_received {:paid, "tempo"}
        refute_received {:request, _scheme, _host, _authorization}
      end
    end

    test "a request step that keeps the paid retry on an allowed URL is sent" do
      req = changed_on_paid_retry(fn request -> %{request | url: URI.parse("https://example.com/resource?paid=1")} end)

      assert {:ok, %Req.Response{status: 200, body: "paid"}} = Req.get(req, url: "https://example.com/resource")
      assert_received {:request, :https, "example.com", ["Payment " <> _]}
    end

    test "without require_https the paid retry is not checked at the adapter" do
      step = fn request ->
        if Req.Request.get_header(request, "authorization") == [],
          do: request,
          else: %{request | url: URI.parse("http://example.com/resource")}
      end

      req =
        counting_paid_plug()
        |> client(provider: {ProbedProvider, %{test_pid: self()}})
        |> Req.Request.append_request_steps(change_paid_retry: step)

      assert {:ok, %Req.Response{status: 200, body: "paid"}} = Req.get(req, url: "https://example.com/resource")
    end

    test "a non-402 answer over plain HTTP passes through" do
      plug = fn conn -> Plug.Conn.send_resp(conn, 200, "free") end
      req = client(plug, provider: {ProbedProvider, %{test_pid: self()}}, require_https: true)

      assert {:ok, %Req.Response{status: 200, body: "free"}} = Req.get(req, url: "http://example.com/free")
    end

    test "is off by default and when false" do
      for opts <- [[], [require_https: false]] do
        req = client(counting_paid_plug(), [provider: {ProbedProvider, %{test_pid: self()}}] ++ opts)
        assert {:ok, %Req.Response{status: 200, body: "paid"}} = Req.get(req, url: "http://example.com/resource")
        assert_received {:paid, "tempo"}
      end
    end

    test "raises on a value that is not a boolean" do
      assert_raise ArgumentError, ~r/MPP.Client.Req.attach\/2 :require_https must be a boolean/, fn ->
        ClientReq.attach(Req.new(), provider: TempoProvider, require_https: "true")
      end
    end
  end
end
