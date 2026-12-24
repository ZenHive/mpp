defmodule MPP.Client.Providers.TempoMachineTokenIntegrationTest do
  @moduledoc """
  Live Moderato pins for built-in Tempo provider machine-token construction.

  The faucet funds pathUSD and AlphaUSD, not MPP Credits, so these tests pin
  the pre-signing simulation and chain pinning through
  `MPP.Client.Providers.Tempo` rather than a broadcast settlement. A failed RPC or faucet call flunks with the exact `export`
  needed to point at another endpoint.
  """

  use ExUnit.Case, async: false

  alias MPP.Client.Providers.Tempo, as: TempoProvider
  alias MPP.Headers
  alias MPP.Methods.Tempo
  alias MPP.Test.FaucetWallet

  @moduletag :integration

  @default_rpc_url "https://rpc.moderato.tempo.xyz"
  @chain_id 42_431
  # Supported by the machine-token route, so the RPC chain check is what refuses it.
  @mainnet_chain_id 4217
  @alpha_usd "0x20c0000000000000000000000000000000000001"
  @hmac_secret "test-hmac-secret-for-tempo-machine-token-client"
  @realm "tempo-machine-token-client.example.com"
  @transfer_amount 1_000_000
  @gas_limit 1_000_000
  @client_id "mpp-elixir-machine-token"

  setup_all do
    rpc_url = System.get_env("TEMPO_RPC_URL") || @default_rpc_url
    ping_moderato!(rpc_url)
    recipient = FaucetWallet.tempo!(rpc_url)

    {:ok, rpc_url: rpc_url, recipient: recipient.address_hex}
  end

  # The faucet wallet holds no MPP Credits, so neither machine-token route can
  # settle: the swapper reverts in the pre-signing simulation and the provider
  # signs nothing rather than a transaction that reverts on chain.
  test "refuses a machineTokenEnabled charge whose route reverts in the live pre-signing simulation", %{
    rpc_url: rpc_url,
    recipient: recipient
  } do
    config = machine_token_config(recipient, rpc_url)
    challenge = request_challenge!(config)
    assert challenge_request(challenge)["methodDetails"]["machineTokenEnabled"] == true
    refute get_in(challenge_request(challenge), ["methodDetails", "memo"])

    sender = FaucetWallet.tempo!(rpc_url)

    for deployment <- [:mach, :machine_usd] do
      assert {:error, {:simulation_failed, %{"code" => 3, "data" => "0x" <> selector}}} =
               TempoProvider.pay(challenge, %{
                 private_key: sender.private_key,
                 rpc_url: rpc_url,
                 expected_chain_id: @chain_id,
                 client_id: @client_id,
                 nonce: 0,
                 gas_limit: @gas_limit,
                 machine_token_deployment: deployment
               })

      # Neither typed revert: those are returned as their own errors.
      refute String.starts_with?(selector, ["8a9e71ea", "832f98b5"])
    end
  end

  test "refuses a charge the payer cannot fund in the live pre-signing simulation", %{
    rpc_url: rpc_url,
    recipient: recipient
  } do
    {:ok, unfunded} = Faucet.EVM.fresh_wallet()
    challenge = recipient |> charge_config(rpc_url, %{}) |> request_challenge!()

    assert {:error, {:insufficient_balance, shortfall}} =
             TempoProvider.pay(challenge, %{
               private_key: unfunded.private_key,
               rpc_url: rpc_url,
               expected_chain_id: @chain_id,
               nonce: 0,
               gas_limit: @gas_limit
             })

    assert shortfall.available == 0
    assert shortfall.required == @transfer_amount
    assert shortfall.token == @alpha_usd

    assert shortfall.reason ==
             "#{unfunded.address_hex} holds 0 of token #{@alpha_usd}, but the payment requires #{@transfer_amount}"
  end

  test "rejects a machineTokenEnabled challenge whose chain disagrees with live Moderato", %{
    rpc_url: rpc_url,
    recipient: recipient
  } do
    challenge =
      recipient
      |> machine_token_config(rpc_url)
      |> request_challenge!()
      |> put_challenge_chain_id(@mainnet_chain_id)

    assert {:error, {:rpc_chain_id_mismatch, @mainnet_chain_id, @chain_id}} =
             TempoProvider.pay(challenge, %{
               private_key: String.duplicate("11", 32),
               rpc_url: rpc_url
             })
  end

  defp machine_token_config(recipient, rpc_url) do
    charge_config(recipient, rpc_url, %{"machine_token_enabled" => true})
  end

  defp charge_config(recipient, rpc_url, method_config) do
    MPP.Plug.init(
      secret_key: @hmac_secret,
      realm: @realm,
      method: Tempo,
      amount: Integer.to_string(@transfer_amount),
      currency: @alpha_usd,
      recipient: recipient,
      method_config: Map.merge(%{"rpc_url" => rpc_url, "chain_id" => @chain_id, "store" => false}, method_config)
    )
  end

  defp request_challenge!(config) do
    conn =
      :get
      |> Plug.Test.conn("/api/data")
      |> MPP.Plug.call(config)

    assert conn.status == 402
    assert [challenge_header] = Plug.Conn.get_resp_header(conn, "www-authenticate")
    assert {:ok, challenge} = Headers.parse_challenge(challenge_header)
    challenge
  end

  defp challenge_request(challenge) do
    {:ok, json} = Base.url_decode64(challenge.request, padding: false)
    Jason.decode!(json)
  end

  defp put_challenge_chain_id(challenge, chain_id) do
    request = challenge |> challenge_request() |> put_in(["methodDetails", "chainId"], chain_id)
    encoded = request |> Jason.encode!() |> Base.url_encode64(padding: false)
    %{challenge | request: encoded}
  end

  defp ping_moderato!(rpc_url) do
    body = Jason.encode!(%{"jsonrpc" => "2.0", "method" => "eth_chainId", "params" => [], "id" => 1})

    case Req.post(rpc_url, headers: [{"content-type", "application/json"}], body: body) do
      {:ok, %Req.Response{status: status, body: %{"result" => "0xa5bf"}}} when status in 200..299 ->
        :ok

      {:ok, %Req.Response{status: status, body: resp_body}} ->
        flunk("""
        Tempo Moderato RPC did not return chain ID 42431.

        RPC URL: #{rpc_url}
        HTTP status: #{status}
        Body: #{inspect(resp_body)}

        export TEMPO_RPC_URL="https://rpc.moderato.tempo.xyz"
        """)

      {:error, exception} ->
        flunk("""
        Tempo Moderato RPC is unreachable — cannot pin machine-token client construction.

        RPC URL: #{rpc_url}
        Error: #{Exception.message(exception)}

        export TEMPO_RPC_URL="https://rpc.moderato.tempo.xyz"
        """)
    end
  end
end
