defmodule MPP.Client.Providers.X402ExactTest do
  use ExUnit.Case, async: true

  alias MPP.Challenge
  alias MPP.Client.Providers.X402Exact
  alias MPP.Test.EVMAuthorization
  alias MPP.X402
  alias MPP.X402.Headers

  @asset "0x036CbD53842c5426634e7929541eC2318f3dCF7e"
  @other "0x70997970C51812dc3A010C7d01b50e0d17dc79C8"
  @accept %{
    "scheme" => "exact",
    "network" => "eip155:84532",
    "amount" => "10000",
    "asset" => @asset,
    "payTo" => @other,
    "maxTimeoutSeconds" => 300,
    "extra" => %{"name" => "USDC", "version" => "2"}
  }
  @config %{private_key: EVMAuthorization.private_key()}

  describe "rejection_reason/2" do
    test "is nil for an offer the config can sign" do
      assert X402Exact.rejection_reason(offer(), @config) == nil
    end

    test "names a challenge that is not an x402 offer" do
      native =
        Challenge.create(
          [realm: "api.example.com", method: "evm", intent: "charge", request: "eyJhbW91bnQiOiIxIn0"],
          "test-secret-key-of-at-least-32-bytes"
        )

      assert X402Exact.rejection_reason(native, @config) == "evm.charge is not an x402 exact offer"

      assert X402Exact.rejection_reason(%{native | method: "stripe"}, @config) ==
               "stripe.charge is not an x402 exact offer"
    end

    test "names the network, currency or amount that does not fit" do
      for {accept, policy, reason} <- [
            {@accept, %{networks: [8453]}, "network eip155:84532 is not one of the client's networks: [8453]"},
            {@accept, %{currencies: [@other]},
             "currency #{@asset} is not one of the client's currencies: #{inspect([@other])}"},
            {@accept, %{assets: [@other]},
             "currency #{@asset} is not one of the client's currencies: #{inspect([@other])}"},
            {@accept, %{max_atomic_amount: 9999}, "amount 10000 exceeds the client's max atomic amount 9999"},
            {%{@accept | "extra" => %{}}, %{}, "the x402 offer cannot be signed: missing_eip3009_domain"}
          ] do
        assert X402Exact.rejection_reason(offer(accept), Map.merge(@config, policy)) == reason
      end
    end
  end

  defp offer(accept \\ @accept) do
    {:ok, header} =
      Headers.encode_payment_required(%{
        "x402Version" => 2,
        "resource" => %{"url" => "https://api.example.com/resource"},
        "accepts" => [accept]
      })

    assert {:ok, [challenge]} = X402.challenges_from_header(header)
    challenge
  end
end
