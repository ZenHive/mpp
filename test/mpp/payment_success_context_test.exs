defmodule MPP.PaymentSuccessContextTest do
  use ExUnit.Case, async: true

  alias MPP.Credential
  alias MPP.Headers
  alias MPP.Plug, as: PaymentPlug
  alias MPP.Transports.JsonRpc

  defmodule LostClaim do
    @moduledoc false
    def get(_key), do: :not_found
    def put(_key, _value), do: raise("expected atomic claim")
    def check_and_mark(_key, _value), do: {:error, :already_exists}
  end

  test "a lost atomic claim releases neither the payment nor the handler" do
    config =
      PaymentPlug.init(
        secret_key: "test-secret-key-for-claim-conflict",
        realm: "example.com",
        method: MPP.Demo.Method,
        amount: "1000",
        currency: "usd",
        store: LostClaim
      )

    challenge = PaymentPlug.generate_challenge(config, hd(config.method_entries))
    credential = %Credential{challenge: challenge, payload: %{"token" => "demo-token"}}

    conn =
      :get
      |> Plug.Test.conn("/")
      |> Plug.Conn.put_req_header("authorization", Headers.format_credential(credential))
      |> PaymentPlug.call(config)

    assert conn.halted
    assert conn.status == 402
    assert Jason.decode!(conn.resp_body)["detail"] == "Payment credential already used"
    refute Map.has_key?(conn.assigns, :mpp_payment)
    refute Map.has_key?(conn.assigns, :mpp_receipt)
    refute Map.has_key?(conn.assigns, :mpp_payer)

    request = JsonRpc.attach_credential(%{"jsonrpc" => "2.0", "id" => 1, "method" => "paid"}, credential)
    response = JsonRpc.call(request, config, fn _, _ -> flunk("claim failed") end)
    assert response["error"]["data"]["problem"]["detail"] == "Payment credential already used"
  end
end
