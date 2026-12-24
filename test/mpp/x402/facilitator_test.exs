defmodule MPP.X402.FacilitatorTest do
  use ExUnit.Case, async: true

  alias MPP.X402.Facilitator

  @network "eip155:84532"
  @kind %{"x402Version" => 2, "scheme" => "exact", "network" => @network}
  @signer "0xd407e409E34E0b9afb99EcCeb609bDbcD5e7f1bf"
  @supported %{
    "kinds" => [@kind, %{"x402Version" => 1, "scheme" => "exact", "network" => "base-sepolia"}],
    "extensions" => ["builder-code", "eip2612GasSponsoring", "erc20ApprovalGasSponsoring"],
    "signers" => %{"eip155:*" => [@signer]}
  }

  test "endpoint credentials override shared headers only on the named path" do
    parent = self()

    headers = fn ->
      send(parent, :auth)

      %{
        verify: [{"authorization", "verify"}],
        settle: [{"authorization", "settle"}],
        supported: [{"authorization", "supported"}]
      }
    end

    options = [plug: {Req.Test, __MODULE__}, headers: [{"authorization", "shared"}, {"x-common", "all"}]]
    client = Facilitator.http("https://facilitator.test/", headers: headers, req_options: options)

    for {action, response} <- [
          {:verify, %{"isValid" => true}},
          {:settle, %{"success" => true, "network" => @network, "transaction" => "tx"}},
          {:supported, @supported}
        ] do
      Req.Test.expect(__MODULE__, fn conn ->
        assert conn.method == if(action == :supported, do: "GET", else: "POST")
        assert conn.request_path == "/#{action}"
        assert Plug.Conn.get_req_header(conn, "authorization") == [to_string(action)]
        assert Plug.Conn.get_req_header(conn, "x-common") == ["all"]
        Req.Test.json(conn, response)
      end)

      args = if action == :supported, do: [client], else: [client, %{}, %{}]
      assert {:ok, ^response} = apply(Facilitator, action, args)
      assert_received :auth
    end

    Req.Test.expect(__MODULE__, fn conn ->
      assert Plug.Conn.get_req_header(conn, "authorization") == ["shared"]
      Req.Test.json(conn, @supported)
    end)

    partial =
      Facilitator.http("https://facilitator.test", headers: [verify: [authorization: "private"]], req_options: options)

    assert {:ok, @supported} = Facilitator.supported(partial)
    Req.Test.verify!()
  end

  test "unknown endpoint keys are rejected without exposing credentials" do
    secret = "private-endpoint-token"

    for headers <- [
          [verify: [authorization: secret], setle: [authorization: secret]],
          %{"supported" => %{"authorization" => secret}},
          [authorization: secret]
        ] do
      error = assert_raise ArgumentError, fn -> Facilitator.http("https://facilitator.test", headers: headers) end
      assert error.message =~ ":supported"
      refute error.message =~ secret

      client = Facilitator.http("https://facilitator.test", headers: fn -> headers end)
      assert_raise ArgumentError, error.message, fn -> Facilitator.supported(client) end
    end
  end

  test "endpoint authorization overrides Req auth only for that request" do
    client =
      Facilitator.http("https://facilitator.test",
        req_options: [plug: {Req.Test, __MODULE__}, auth: {:bearer, "shared"}],
        headers: [supported: [{"AuThOrIzAtIoN", "Bearer endpoint"}]]
      )

    Req.Test.expect(__MODULE__, fn conn ->
      assert Plug.Conn.get_req_header(conn, "authorization") == ["Bearer endpoint"]
      Req.Test.json(conn, @supported)
    end)

    assert {:ok, @supported} = Facilitator.supported(client)

    Req.Test.expect(__MODULE__, fn conn ->
      assert Plug.Conn.get_req_header(conn, "authorization") == ["Bearer shared"]
      Req.Test.json(conn, %{"isValid" => true})
    end)

    assert {:ok, %{"isValid" => true}} = Facilitator.verify(client, %{}, %{})
    Req.Test.verify!()
  end

  test "supported rejects malformed responses and preserves failures" do
    assert {:error, :unsupported} = Facilitator.supported(%{})
    assert {:error, :offline} = Facilitator.supported(%{supported: fn -> {:error, :offline} end})

    for body <- [
          %{},
          %{"kinds" => nil},
          %{"kinds" => [%{}]},
          %{"kinds" => [Map.put(@kind, "extra", nil)]},
          %{@supported | "extensions" => [false]},
          %{@supported | "signers" => %{"eip155:*" => "bad"}}
        ] do
      assert {:error, :invalid_supported_response} = Facilitator.supported(%{supported: fn -> {:ok, body} end})
    end
  end

  test "pay_to requires one matching v2 kind and never infers a recipient from signers" do
    client = fn kinds ->
      Map.put(Facilitator.http("https://facilitator.test"), :supported, fn -> {:ok, %{@supported | "kinds" => kinds}} end)
    end

    kind = Map.put(@kind, "extra", %{"payTo" => String.downcase(@signer)})
    other = %{kind | "scheme" => "upto"}
    assert {:ok, @signer} = Facilitator.pay_to(client.([other, %{kind | "x402Version" => 1}, kind]), @network)
    assert {:ok, @signer} = Facilitator.pay_to(client.([other]), @network, "upto")
    assert {:error, :missing_pay_to} = Facilitator.pay_to(client.([kind]), "eip155:1")
    assert {:error, :missing_pay_to} = Facilitator.pay_to(client.([@kind]), @network)
    assert {:error, :missing_pay_to} = Facilitator.pay_to(client.([put_in(kind, ["extra", "payTo"], "0x1234")]), @network)

    assert {:error, :ambiguous_pay_to} =
             Facilitator.pay_to(
               client.([kind, put_in(kind, ["extra", "payTo"], "0x" <> String.duplicate("1", 40))]),
               @network
             )
  end

  # Transport regression tests only; provider semantics are exercised by
  # facilitator_integration_test.exs against the live facilitator.
  test "HTTP client sends the envelope to each action and parses the response" do
    client = Facilitator.resolve("http://facilitator.test/", req_options: [plug: {Req.Test, __MODULE__}])

    for {action, response} <- [
          {"verify", %{"isValid" => false, "invalidReason" => "declined"}},
          {"settle", %{"success" => false, "network" => "eip155:1", "transaction" => ""}}
        ] do
      Req.Test.expect(__MODULE__, fn conn ->
        assert conn.method == "POST"
        assert conn.request_path == "/" <> action
        {:ok, body, conn} = Plug.Conn.read_body(conn)

        assert Jason.decode!(body) == %{
                 "x402Version" => 2,
                 "paymentPayload" => %{"payload" => "sentinel"},
                 "paymentRequirements" => %{"amount" => "1"}
               }

        Req.Test.json(conn, response)
      end)

      assert {:ok, ^response} =
               apply(Facilitator, String.to_existing_atom(action), [
                 client,
                 %{"payload" => "sentinel"},
                 %{"amount" => "1"}
               ])
    end

    Req.Test.verify!()
  end

  test "HTTP status, non-object success bodies and transport errors propagate without retries" do
    client = Facilitator.http("http://facilitator.test", req_options: [plug: {Req.Test, __MODULE__}])

    for {status, body} <- [{503, %{"error" => "unavailable"}}, {200, ["unexpected"]}] do
      Req.Test.expect(__MODULE__, fn conn -> conn |> Plug.Conn.put_status(status) |> Req.Test.json(body) end)
      assert {:error, {:facilitator_http, ^status, ^body}} = Facilitator.verify(client, %{}, %{})
    end

    Req.Test.expect(__MODULE__, fn conn -> Req.Test.transport_error(conn, :timeout) end)

    assert {:error, {:facilitator_request, %Req.TransportError{reason: :timeout}}} =
             Facilitator.settle(client, %{}, %{})

    Req.Test.verify!()
  end

  test "HTTP client built without options reports a refused connection as a request error" do
    client = Facilitator.http("http://127.0.0.1:1/")

    assert {:error, {:facilitator_request, %Req.TransportError{reason: :econnrefused}}} =
             Facilitator.verify(client, %{}, %{})
  end

  test "function clients preserve errors and response validation" do
    client = %{verify: fn _, _ -> {:error, :offline} end, settle: fn _, _ -> {:ok, %{}} end}
    assert Facilitator.resolve(client) == client
    assert {:error, :offline} = Facilitator.verify(client, %{}, %{})
    assert {:error, :invalid_settle_response} = Facilitator.settle(client, %{}, %{})

    for invalid <- [nil, "", %{}, %{verify: fn _ -> :ok end, settle: fn _ -> :ok end}] do
      assert_raise ArgumentError, fn -> Facilitator.resolve(invalid) end
    end
  end
end
