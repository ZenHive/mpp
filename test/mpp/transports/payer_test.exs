defmodule MPP.Transports.PayerTest do
  use ExUnit.Case, async: true

  alias MPP.Credential
  alias MPP.Headers
  alias MPP.Mcp
  alias MPP.Methods.Stripe
  alias MPP.PaymentSuccessContext
  alias MPP.Transports.JsonRpc
  alias MPP.Transports.WebSocket

  @request %{"jsonrpc" => "2.0", "id" => 1, "method" => "tools/call", "params" => %{}}
  @opts [
    secret_key: "transport-payer-test-secret-key-xx",
    realm: "rpc.example.com",
    method: Stripe,
    amount: "1000",
    currency: "usd",
    method_config: %{
      "stripe_secret_key" => "sk_test_abc123",
      "network_id" => "profile_1MqDcVKA5fEO2tZvKQm9g8Yj",
      "req_options" => [plug: {Req.Test, Stripe}]
    }
  ]

  defp credential(challenge) do
    %Credential{challenge: challenge, payload: %{"spt" => "spt_test"}, source: "cus_forged"}
  end

  defp payment_intent(status, customer) do
    Req.Test.stub(Stripe, fn conn ->
      Req.Test.json(conn, %{"id" => "pi_paid", "status" => status, "customer" => customer})
    end)
  end

  defp paid_request(transport, config) do
    unpaid = transport.call(@request, config, fn _, _ -> flunk("unpaid") end)
    assert {:ok, [challenge]} = transport.extract_challenges(unpaid)

    case transport do
      Mcp -> Map.update!(@request, "params", &Mcp.attach_credential(&1, credential(challenge)))
      JsonRpc -> JsonRpc.attach_credential(@request, credential(challenge))
    end
  end

  for transport <- [Mcp, JsonRpc] do
    @transport transport

    test "#{inspect(transport)} keeps the verified customer in the handler context only" do
      config = @transport.init(@opts)

      for customer <- ["cus_verified", nil] do
        payment_intent("succeeded", customer)
        request = paid_request(@transport, config)

        response =
          @transport.call(request, config, fn ^request, context ->
            assert %PaymentSuccessContext{payer: ^customer, method: Stripe, realm: "rpc.example.com"} = context
            assert context.transport == if(@transport == Mcp, do: :mcp, else: :json_rpc)
            assert context.intent.amount == "1000"
            assert context.receipt.reference == "pi_paid"
            assert context.credential.source == "cus_forged"
            refute :erlang.term_to_binary(context) =~ "sk_test_abc123"
            %{"paid" => true}
          end)

        assert response["result"]["paid"]
        refute Jason.encode!(response) =~ "cus_"
      end
    end

    test "#{inspect(transport)} does not invoke the handler on payment failure" do
      payment_intent("requires_action", "cus_failed")
      config = @transport.init(@opts)
      request = paid_request(@transport, config)
      response = @transport.call(request, config, fn _, _ -> flunk("payment failed") end)
      assert response["error"]["code"] == -32_043
      refute Jason.encode!(response) =~ "cus_"
    end
  end

  test "WebSocket keeps the verified customer through message dispatch and clears it on reopen" do
    payment_intent("succeeded", "cus_verified")

    handler = fn @request, %PaymentSuccessContext{payer: "cus_verified", transport: :websocket} = context ->
      assert context.intent.currency == "usd"
      assert context.receipt.reference == "pi_paid"
      "paid"
    end

    {session, [_]} = @opts |> Keyword.put(:handler, handler) |> WebSocket.init() |> WebSocket.open()
    frame = %{"type" => "credential", "credential" => Headers.format_credential(credential(session.challenge))}

    assert {authorized, [%{"type" => "receipt"} = receipt]} = WebSocket.handle_frame(frame, session)
    assert authorized.payer == "cus_verified"
    refute Jason.encode!(receipt) =~ "cus_"

    assert {_, [%{"type" => "message", "data" => data}]} =
             WebSocket.handle_frame(WebSocket.message_frame(@request), authorized)

    assert Jason.decode!(data)["result"] == "paid"
    assert {%{payer: nil, payment: nil}, [_]} = WebSocket.open(authorized)
  end
end
