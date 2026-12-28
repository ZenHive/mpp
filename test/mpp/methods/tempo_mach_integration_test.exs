defmodule MPP.Methods.TempoMachIntegrationTest do
  @moduledoc """
  Live Moderato pins for MACH charge verification.

  The historical swap paid the merchant but its memo cannot bind a new
  challenge. The public Moderato RPC supplies the transaction and receipt.
  """

  use ExUnit.Case, async: false

  alias MPP.Errors
  alias MPP.Intents.Charge
  alias MPP.Methods.Tempo.MachineToken
  alias MPP.Test.TempoTestHelpers
  alias Onchain.Tempo.RPC
  alias Onchain.Tempo.Transfer

  @moduletag :integration

  @default_rpc_url "https://rpc.moderato.tempo.xyz"
  @chain_id 42_431

  # Live swapTo calldata and receipt checked on 2026-10-02 (block 33_878_504).
  @tx_hash "0xce5ea421fbc52b6de951c658ca574e9eff4d5601fcdd5526f15b78895629725b"
  @payer "0x65977729bbeaeec090a55db10b04a537fa96e373"
  @merchant "0xa74666cd3aab591a2628e3efa160530ec13f2f15"
  @currency "0x20c00000000000000000000077c462cfbb6d61cf"
  @amount "100000"
  @memo "0x" <> String.duplicate("00", 32)

  setup_all do
    rpc_url = System.get_env("TEMPO_RPC_URL") || @default_rpc_url
    receipt = ping_machine_token_settlement!(rpc_url, @tx_hash)
    {:ok, rpc_url: rpc_url, logs: RPC.parse_receipt(receipt).logs}
  end

  test "live swapTo input agrees with the charge route ABI", %{rpc_url: rpc_url} do
    assert {:ok, %Req.Response{status: 200, body: %{"result" => tx}}} =
             Req.post(rpc_url,
               json: %{jsonrpc: "2.0", id: 1, method: "eth_getTransactionByHash", params: [@tx_hash]}
             )

    assert tx["from"] == @payer
    assert [%{"to" => swapper, "input" => input}] = tx["calls"]
    assert swapper == "0xd05f8edfbb54da0d765c9fe9b2b3f7d2e3a8c466"

    assert {:ok, [_approve, swap]} =
             MachineToken.settlement_calls(
               @chain_id,
               @currency,
               @amount,
               @merchant,
               <<0::256>>,
               :mach
             )

    assert input == "0x" <> Base.encode16(swap.input, case: :lower)
  end

  test "the historical swap paid the merchant with an unbound memo", %{logs: logs} do
    assert [%{token: @currency, memo: @memo} = transfer] = Transfer.parse_transfer_with_memo_logs(logs)
    assert String.downcase(transfer.to) == @merchant
    assert transfer.amount == String.to_integer(@amount)
    assert String.downcase(transfer.from) == "0xd05f8edfbb54da0d765c9fe9b2b3f7d2e3a8c466"
    assert MachineToken.funding_token(@chain_id, transfer.from) == "0x20c000000000000000000000f37de3740ADec032"
  end

  test "the original payer cannot count the swap toward a new challenge", %{rpc_url: rpc_url} do
    {:ok, charge} = Charge.new(amount: @amount, currency: @currency, recipient: @merchant)

    details = %{
      "rpc_url" => rpc_url,
      "chain_id" => @chain_id,
      "machine_token_enabled" => true,
      "store" => false,
      "credential_source" => "did:pkh:eip155:#{@chain_id}:#{@payer}",
      "realm" => "mach.integration.test",
      "challenge_id" => Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)
    }

    assert {:error, %Errors{type: type, detail: "No matching Transfer event found in transaction"}} =
             TempoTestHelpers.verify_nonced(%{"type" => "hash", "hash" => @tx_hash}, %{charge | method_details: details})

    assert type =~ "verification-failed"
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
          flunk("Pinned MACH settlement reverted on-chain (tx: #{tx_hash})")
        end

        assert receipt["transactionHash"] == tx_hash
        receipt

      {:ok, %Req.Response{status: status, body: %{"result" => nil}}} when status in 200..299 ->
        flunk("""
        Pinned MACH settlement was not found on Moderato.

        Tx hash: #{tx_hash}
        RPC URL: #{rpc_url}

        export TEMPO_RPC_URL="https://rpc.moderato.tempo.xyz"
        """)

      {:ok, %Req.Response{status: status, body: resp_body}} ->
        flunk("""
        Failed to fetch pinned MACH settlement from Moderato.

        Tx hash: #{tx_hash}
        RPC URL: #{rpc_url}
        HTTP status: #{status}
        Body: #{inspect(resp_body)}

        export TEMPO_RPC_URL="https://rpc.moderato.tempo.xyz"
        """)

      {:error, exception} ->
        flunk("""
        Tempo Moderato RPC is unreachable — cannot pin MACH settlement.

        Tx hash: #{tx_hash}
        RPC URL: #{rpc_url}
        Error: #{Exception.message(exception)}

        export TEMPO_RPC_URL="https://rpc.moderato.tempo.xyz"
        """)
    end
  end
end
