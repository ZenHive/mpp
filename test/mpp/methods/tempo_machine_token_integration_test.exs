defmodule MPP.Methods.TempoMachineTokenIntegrationTest do
  @moduledoc """
  Live Moderato pins for first-party machine-token charge verification.

  The historical swap paid the merchant but its memo cannot bind a new
  challenge. The public Moderato RPC supplies the transaction and receipt.
  A faucet-funded direct payment exercises a bound credential on a
  machine-token-enabled route. The faucet does not issue machine credits.
  """

  use ExUnit.Case, async: false

  alias MPP.Client.Providers.Tempo, as: TempoProvider
  alias MPP.Errors
  alias MPP.Intents.Charge
  alias MPP.Methods.Tempo.MachineToken
  alias MPP.Receipt
  alias MPP.Test.FaucetWallet
  alias MPP.Test.TempoTestHelpers
  alias Onchain.Tempo.RPC
  alias Onchain.Tempo.Transfer

  @moduletag :integration

  @default_rpc_url "https://rpc.moderato.tempo.xyz"
  @chain_id 42_431

  # Live Moderato push settlement observed 2026-08-19:
  # tx 0x6b1cdd6740dfe19c4a3e5e92cf7001b609fe21e845474cf1133b86338e5cd2f0
  # swapper 0x07f1FE0467Ae01DE340024aa4b7DD9729b1c169b, input MPPC, target pathUSD sibling.
  @tx_hash "0x6b1cdd6740dfe19c4a3e5e92cf7001b609fe21e845474cf1133b86338e5cd2f0"
  @payer "0x1f8836f4478743d61230467881edd51599b08969"
  @merchant "0x967fa869a1f124770f93d48cc900255936de641a"
  @currency "0x20c0000000000000000000000000000000000001"
  @amount "10000000"
  @memo "0x1b9389b6b5448148fbf008ef525dbb5107467f234586b4fad360b7aff3509dde"
  @path_usd "0x20c0000000000000000000000000000000000000"

  setup_all do
    rpc_url = System.get_env("TEMPO_RPC_URL") || @default_rpc_url
    receipt = ping_machine_token_settlement!(rpc_url, @tx_hash)
    {:ok, rpc_url: rpc_url, logs: RPC.parse_receipt(receipt).logs}
  end

  test "the historical swap paid the merchant with an unbound memo", %{logs: logs, rpc_url: rpc_url} do
    assert {:ok, %Req.Response{status: 200, body: %{"result" => tx}}} =
             Req.post(rpc_url, json: %{jsonrpc: "2.0", id: 1, method: "eth_getTransactionByHash", params: [@tx_hash]})

    assert tx["from"] == @payer
    assert [%{"to" => swapper}] = tx["calls"]
    assert swapper == "0x07f1fe0467ae01de340024aa4b7dd9729b1c169b"

    assert [%{token: @currency, memo: @memo} = transfer] = Transfer.parse_transfer_with_memo_logs(logs)
    assert String.downcase(transfer.to) == @merchant
    assert transfer.amount == String.to_integer(@amount)
    assert String.downcase(transfer.from) == swapper
    assert MachineToken.funding_token(@chain_id, transfer.from) == MachineToken.token(@chain_id)
  end

  test "the original payer cannot count the swap toward a new challenge", %{rpc_url: rpc_url} do
    {:ok, charge} = Charge.new(amount: @amount, currency: @currency, recipient: @merchant)

    details = %{
      "rpc_url" => rpc_url,
      "chain_id" => @chain_id,
      "machine_token_enabled" => true,
      "store" => false,
      "credential_source" => "did:pkh:eip155:#{@chain_id}:#{@payer}",
      "realm" => "machine-token.integration.test",
      "challenge_id" => Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)
    }

    assert {:error, %Errors{type: type, detail: "No matching Transfer event found in transaction"}} =
             TempoTestHelpers.verify_nonced(%{"type" => "hash", "hash" => @tx_hash}, %{charge | method_details: details})

    assert type =~ "verification-failed"
  end

  test "a bound direct payment on a machine-token-enabled route requires the correct payer", %{rpc_url: rpc_url} do
    sender = FaucetWallet.tempo!(rpc_url)
    {:ok, merchant} = Faucet.EVM.fresh_wallet()

    {:ok, charge} =
      Charge.new(
        amount: @amount,
        currency: @path_usd,
        recipient: merchant.address_hex,
        method_details: %{"chainId" => @chain_id, "machineTokenEnabled" => true}
      )

    request = charge |> Charge.to_request() |> MPP.JCS.canonicalize() |> Base.url_encode64(padding: false)

    challenge =
      MPP.Challenge.create(
        [method: "tempo", intent: "charge", realm: "machine-token.integration.test", request: request, nonce: true],
        :crypto.strong_rand_bytes(32)
      )

    assert {:ok, credential} =
             TempoProvider.pay(challenge, %{
               private_key: sender.private_key,
               rpc_url: rpc_url,
               expected_chain_id: @chain_id,
               spend_checked: true
             })

    raw = credential.payload["signature"]
    assert {:ok, hash, %{status: 1}} = RPC.broadcast_sync(raw, rpc_url)
    assert hash == TempoTestHelpers.keccak256_hex(raw)
    payload = %{"type" => "hash", "hash" => hash}

    details = %{
      "rpc_url" => rpc_url,
      "chain_id" => @chain_id,
      "machine_token_enabled" => true,
      "store" => false,
      "realm" => challenge.realm,
      "challenge_id" => challenge.id,
      "credential_source" => credential.source
    }

    assert {:ok, %Receipt{method: "tempo", status: "success", reference: ^hash, funding_currency: @path_usd} = receipt} =
             TempoTestHelpers.verify_nonced(payload, %{charge | method_details: details})

    assert {:ok, ^receipt} = receipt |> Receipt.encode() |> Receipt.decode()

    wrong = %{details | "credential_source" => "did:pkh:eip155:#{@chain_id}:#{merchant.address_hex}"}

    assert {:error, %Errors{detail: "No matching Transfer event found in transaction"}} =
             TempoTestHelpers.verify_nonced(payload, %{charge | method_details: wrong})
  end

  defp ping_machine_token_settlement!(rpc_url, tx_hash) do
    body =
      Jason.encode!(%{
        "jsonrpc" => "2.0",
        "method" => "eth_getTransactionReceipt",
        "params" => [tx_hash],
        "id" => 1
      })

    case Req.post(rpc_url, headers: [{"content-type", "application/json"}], body: body) do
      {:ok, %Req.Response{status: status, body: %{"result" => receipt}}}
      when status in 200..299 and is_map(receipt) ->
        if receipt["status"] != "0x1" do
          flunk("Pinned machine-token settlement reverted on-chain (tx: #{tx_hash})")
        end

        assert receipt["transactionHash"] == tx_hash
        receipt

      {:ok, %Req.Response{status: status, body: %{"result" => nil}}} when status in 200..299 ->
        flunk("""
        Pinned machine-token settlement was not found on Moderato.

        Tx hash: #{tx_hash}
        RPC URL: #{rpc_url}

        export TEMPO_RPC_URL="https://rpc.moderato.tempo.xyz"
        """)

      {:ok, %Req.Response{status: status, body: resp_body}} ->
        flunk("""
        Failed to fetch pinned machine-token settlement from Moderato.

        Tx hash: #{tx_hash}
        RPC URL: #{rpc_url}
        HTTP status: #{status}
        Body: #{inspect(resp_body)}

        export TEMPO_RPC_URL="https://rpc.moderato.tempo.xyz"
        """)

      {:error, exception} ->
        flunk("""
        Tempo Moderato RPC is unreachable — cannot pin machine-token settlement.

        Tx hash: #{tx_hash}
        RPC URL: #{rpc_url}
        Error: #{Exception.message(exception)}

        export TEMPO_RPC_URL="https://rpc.moderato.tempo.xyz"
        """)
    end
  end
end
