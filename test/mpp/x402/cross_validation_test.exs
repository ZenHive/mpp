defmodule MPP.X402.CrossValidationTest do
  @moduledoc """
  SDK-compatibility checks against `refs/mppx/src/x402`.

  The Tempo facilitator's nonce-v1 wire format is defined by mppx.
  """

  use ExUnit.Case, async: true

  alias MPP.X402.Nonce

  @moduletag :cross_validation

  @types "refs/mppx/src/internal/x402/Types.ts"
  @exact "refs/mppx/src/x402/client/Exact.ts"
  @tempo_settlement "refs/mppx/src/x402/internal/TempoSettlement.ts"
  @transport "refs/mppx/src/client/Transport.ts"
  @x402_protocol "refs/mppx/src/client/internal/protocols/X402.ts"

  test "mppx ships scheme exact with random and route-bound nonce inputs" do
    types = read!(@types)
    exact = read!(@exact)

    assert types =~ "export const schemes = ['exact'] as const"
    assert types =~ "export const paymentMethod = 'evm' as const"
    assert types =~ "export const exactIntent = 'charge' as const"
    assert types =~ "syntheticChallengeIdPrefix = 'x402:'"
    assert exact =~ "randomAuthorizationNonce()"
    assert exact =~ "RouteBinding.nonce("
    refute exact =~ "challengeHash"
  end

  test "Tempo recipient-bound nonces match the mppx implementation in QuickBEAM" do
    rt = start_supervised!({QuickBEAM, apis: :browser})

    {bundle, status} =
      System.cmd("npx", [
        "esbuild",
        @tempo_settlement,
        "--bundle",
        "--format=iife",
        "--target=es2020",
        "--global-name=TempoSettlement"
      ])

    assert status == 0, "Failed to bundle #{@tempo_settlement} with esbuild"
    assert {:ok, _} = QuickBEAM.eval(rt, bundle <> "\nglobalThis.tempoNonce = TempoSettlement.nonce; void 0")

    for {chain_id, recipient, salt} <- [
          {84_532, "0x5555555555555555555555555555555555555555", "0x" <> String.duplicate("11", 32)},
          {8453, "0x5aAeb6053F3E94C9b9A09f33669435E7Ef1BeAed", "0x" <> String.duplicate("00", 31) <> "fe"}
        ] do
      assert {:ok, expected} = QuickBEAM.call(rt, "tempoNonce", [%{chainId: chain_id, recipient: recipient, salt: salt}])
      assert {:ok, ^expected} = Nonce.tempo_bound(chain_id, recipient, salt)
    end
  end

  test "mppx HTTP transport collects native Payment and x402 offers together" do
    transport = read!(@transport)
    x402 = read!(@x402_protocol)

    assert transport =~ "protocols/X402"
    assert x402 =~ "PAYMENT-REQUIRED" or x402 =~ "paymentRequiredHeader" or x402 =~ "payment-required"
  end

  defp read!(path) do
    if File.exists?(path) do
      File.read!(path)
    else
      flunk("""
      Missing #{path}. Clone wevm/mppx into refs/mppx for SDK-compatibility evidence:

        git clone --depth 1 https://github.com/wevm/mppx.git refs/mppx

      Then re-run:
        mix test test/mpp/x402/cross_validation_test.exs --include cross_validation
      """)
    end
  end
end
