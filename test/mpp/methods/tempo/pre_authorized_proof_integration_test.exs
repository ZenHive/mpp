defmodule MPP.Methods.Tempo.PreAuthorizedProofIntegrationTest do
  use ExUnit.Case, async: true

  alias MPP.Intents.Charge
  alias MPP.Receipt
  alias MPP.Test.TempoTestHelpers

  @moduletag :integration
  @chain_id 42_431
  @realm "pre-authorized.example"

  # viem signs with a pending access key and verifies against the live Moderato keychain.
  @fixture """
  import { createPublicClient, http } from 'viem'
  import { generatePrivateKey } from 'viem/accounts'
  import { tempoTestnet } from 'viem/chains'
  import { Account, Actions } from 'viem/tempo'
  import { SignatureEnvelope, SignaturePreAuthorized } from 'ox/tempo'

  const { rpcUrl, challengeId, realm } = JSON.parse(process.argv[1])
  const client = createPublicClient({ chain: tempoTestnet, transport: http(rpcUrl) })
  const chainId = await client.getChainId()
  const root = Account.fromSecp256k1(generatePrivateKey())
  const key = generatePrivateKey()
  const access = Account.fromSecp256k1(key, { access: root })
  const expiry = Number((await client.getBlock()).timestamp) + 3600
  const keyAuthorization = await root.signKeyAuthorization(access, { chainId: BigInt(chainId), expiry })
  const pending = Account.fromSecp256k1(key, { access: root, keyAuthorization })
  const typedData = {
    domain: { name: 'MPP', version: '3', chainId },
    types: { Proof: [
      { name: 'account', type: 'address' },
      { name: 'challengeId', type: 'string' },
      { name: 'realm', type: 'string' },
    ] },
    primaryType: 'Proof',
    message: { account: root.address, challengeId, realm },
  }
  const wrapped = await pending.signTypedData(typedData)
  const bare = SignatureEnvelope.serialize(SignaturePreAuthorized.unwrap(wrapped).signature)
  const verified = await client.verifyTypedData({
    ...typedData,
    address: root.address,
    signature: wrapped,
    mode: 'allowAccessKey',
  })
  const metadata = await Actions.accessKey.getMetadata(client, { account: root.address, accessKey: pending })
  console.log(JSON.stringify({
    chainId, account: root.address, bare, wrapped, verified,
    registeredKey: metadata.address, revoked: metadata.isRevoked,
  }))
  """

  test "Moderato accepts the pending access key's proof only with its signed authorization" do
    rpc_url = System.get_env("TEMPO_RPC_URL") || "https://rpc.moderato.tempo.xyz"
    challenge_id = MPP.Test.SubscriptionHelpers.unique_challenge_id()
    input = Jason.encode!(%{rpcUrl: rpc_url, challengeId: challenge_id, realm: @realm})
    {output, status} = System.cmd("node", ["--input-type=module", "-e", @fixture, input], stderr_to_stdout: true)
    assert status == 0, "Moderato viem fixture failed: #{output}"
    fixture = Jason.decode!(output)
    assert fixture["chainId"] == @chain_id
    assert fixture["registeredKey"] == "0x0000000000000000000000000000000000000000"
    assert fixture["revoked"] == false
    assert fixture["verified"] == true

    charge = %Charge{
      amount: "0",
      currency: "0x20c0000000000000000000000000000000000000",
      recipient: fixture["account"],
      method_details: %{
        "rpc_url" => rpc_url,
        "chain_id" => @chain_id,
        "challenge_id" => challenge_id,
        "realm" => @realm,
        "credential_source" => "did:pkh:eip155:#{@chain_id}:#{fixture["account"]}"
      }
    }

    assert {:error, error} = TempoTestHelpers.verify_nonced(%{"type" => "proof", "signature" => fixture["bare"]}, charge)
    assert error.detail == "Proof signature does not match source"

    assert {:ok, %Receipt{reference: ^challenge_id}} =
             TempoTestHelpers.verify_nonced(%{"type" => "proof", "signature" => fixture["wrapped"]}, charge)
  end
end
