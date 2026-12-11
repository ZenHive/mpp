defmodule MPP.Methods.Tempo.AccountConfigIntegrationTest do
  use ExUnit.Case, async: true

  alias MPP.Methods.Tempo.AccountConfig

  @moduletag :integration

  test "reads the Moderato account commitment before and after its configuration was registered" do
    opts = [rpc_url: System.get_env("TEMPO_RPC_URL") || "https://rpc.moderato.tempo.xyz"]
    assert {:ok, 42_431} = Onchain.RPC.chain_id(opts)

    # ConfigurableAccountConfigUpdated in Moderato block 48_375_429.
    account = "0xf225cc670980e9f28957dce80d639842b8e5daf7"
    commitment = Base.decode16!("f1592dd8049de0ab814b0cf935b3fa71d2ad6ff0f59d84a689d039815cb356d4", case: :lower)

    assert {:ok, <<0::256>>} = AccountConfig.get_config_commitment(account, Keyword.put(opts, :block, "0x2e22684"))
    assert {:ok, ^commitment} = AccountConfig.get_config_commitment(account, Keyword.put(opts, :block, "0x2e22685"))
  end
end
