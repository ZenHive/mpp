defmodule MPP.Methods.SolanaIntegrationTest do
  @moduledoc """
  Integration tests for the Solana payment method against a live cluster.

  Requires two environment variables:
    * `SOLANA_RPC_URL` (or `SOLANA_DEVNET_RPC_URL`) — JSON-RPC endpoint
    * `SOLANA_PRIVATE_KEY` — funded Ed25519 seed as hex, base58, or Solana CLI JSON

  Confidential-transfer tests additionally require the live Token-2022 mint,
  recipient, recipient ElGamal key, and fresh signed bundles listed in their
  setup failure message.

  Run with: `mix test test/mpp/methods/solana_integration_test.exs --include integration`
  """

  use ExUnit.Case, async: false

  alias MPP.Intents.Charge
  alias MPP.Methods.Solana
  alias MPP.Receipt
  alias Onchain.Solana.Base58
  alias Onchain.Solana.Keys
  alias Onchain.Solana.RPC
  alias Onchain.Solana.SystemProgram
  alias Onchain.Solana.Transaction

  @moduletag :integration

  # A System transfer that leaves a fresh account below the rent-exempt minimum
  # (getMinimumBalanceForRentExemption(0), 650_240 lamports on devnet 2026-09)
  # fails with InsufficientFundsForRent, so every recipient gets at least that.
  @lamports 1_000_000
  @fee_payer_lamports 2_000_000
  @confirmation_timeout_ms 30_000
  @token_2022_program "TokenzQdBNbLqP5VEhdkAS6EPFLC1PHnBqCXEpPxuEb"

  setup_all do
    rpc_url = System.get_env("SOLANA_RPC_URL") || System.get_env("SOLANA_DEVNET_RPC_URL")
    private_key = System.get_env("SOLANA_PRIVATE_KEY")

    if is_nil(rpc_url) or is_nil(private_key) do
      flunk("""
      Missing Solana testnet credentials!

      Set these environment variables:
        export SOLANA_RPC_URL="https://api.devnet.solana.com"
        export SOLANA_PRIVATE_KEY="<hex seed, base58 seed, or Solana CLI JSON keypair>"

      Fund the key on Solana devnet (https://faucet.solana.com) so it can pay
      transaction fees and a 1000-lamport transfer. Then run:
        mix test test/mpp/methods/solana_integration_test.exs --include integration
      """)
    end

    seed = decode_seed!(private_key)
    {payer, ^seed} = Keys.from_seed(seed)
    rpc_opts = [solana_node: rpc_url, commitment: :confirmed, preflight_commitment: :confirmed]

    Faucet.ensure_min_balance!(Faucet.Source.Solana, Keys.to_address(payer), @lamports * 10 + 1, rpc_url: rpc_url)

    {recipient, _} = Keys.generate_keypair()
    {fee_payer, fee_payer_seed} = Keys.generate_keypair()

    {:ok,
     rpc_url: rpc_url,
     rpc_opts: rpc_opts,
     payer: payer,
     payer_seed: seed,
     recipient: recipient,
     fee_payer: fee_payer,
     fee_payer_seed: fee_payer_seed}
  end

  test "pull mode broadcasts a signed SOL transfer and confirms it", context do
    charge = sol_charge(context, context.recipient)
    {:ok, %{blockhash: blockhash}} = RPC.get_latest_blockhash(context.rpc_opts)

    ix = SystemProgram.transfer(context.payer, context.recipient, @lamports)
    message = Transaction.build_message(context.payer, [ix], blockhash)
    tx = Transaction.sign(message, [context.payer_seed])
    encoded = Base.encode64(Transaction.serialize(tx))

    assert {:ok, %Receipt{} = receipt} =
             Solana.verify(%{"type" => "transaction", "transaction" => encoded}, charge)

    assert receipt.method == "solana"
    assert is_binary(receipt.reference)
    assert {:ok, <<_::binary-64>>} = Base58.decode(receipt.reference)
  end

  test "push mode verifies a confirmed SOL transfer signature", context do
    {recipient, _} = Keys.generate_keypair()
    charge = sol_charge(context, recipient)
    {:ok, %{blockhash: blockhash}} = RPC.get_latest_blockhash(context.rpc_opts)

    ix = SystemProgram.transfer(context.payer, recipient, @lamports)
    message = Transaction.build_message(context.payer, [ix], blockhash)
    tx = Transaction.sign(message, [context.payer_seed])

    assert {:ok, signature} =
             RPC.send_and_confirm(tx, Keyword.put(context.rpc_opts, :timeout, @confirmation_timeout_ms))

    assert {:ok, %Receipt{} = receipt} =
             Solana.verify(%{"type" => "signature", "signature" => signature}, charge)

    assert receipt.reference == signature
  end

  test "push mode rejects a confirmed transfer to the wrong recipient", context do
    {wrong, _} = Keys.generate_keypair()
    {expected, _} = Keys.generate_keypair()
    charge = sol_charge(context, expected)
    {:ok, %{blockhash: blockhash}} = RPC.get_latest_blockhash(context.rpc_opts)

    ix = SystemProgram.transfer(context.payer, wrong, @lamports)
    message = Transaction.build_message(context.payer, [ix], blockhash)
    tx = Transaction.sign(message, [context.payer_seed])

    assert {:ok, signature} =
             RPC.send_and_confirm(tx, Keyword.put(context.rpc_opts, :timeout, @confirmation_timeout_ms))

    assert {:error, %MPP.Errors{} = error} =
             Solana.verify(%{"type" => "signature", "signature" => signature}, charge)

    assert error.detail =~ "No matching transfer"
  end

  test "challenge_memo push accepts a confirmed transfer carrying the challenge memo", context do
    {recipient, _} = Keys.generate_keypair()
    charge = memo_bound_charge(context, recipient, "live-challenge-owner")
    signature = send_with_memo!(context, recipient, Solana.push_memo("live-challenge-owner"))

    assert {:ok, %Receipt{reference: ^signature}} =
             Solana.verify(%{"type" => "signature", "signature" => signature}, charge)
  end

  test "challenge_memo push rejects a confirmed transfer bound to another challenge", context do
    {recipient, _} = Keys.generate_keypair()
    charge = memo_bound_charge(context, recipient, "live-challenge-other")
    signature = send_with_memo!(context, recipient, Solana.push_memo("live-challenge-owner"))

    assert {:error, %MPP.Errors{} = error} =
             Solana.verify(%{"type" => "signature", "signature" => signature}, charge)

    assert error.detail =~ "memo"
  end

  test "pull mode co-signs as fee payer", context do
    {recipient, _} = Keys.generate_keypair()
    fund_fee_payer!(context)

    charge =
      context
      |> sol_charge(recipient)
      |> put_fee_payer(context)

    {:ok, %{blockhash: blockhash}} = RPC.get_latest_blockhash(context.rpc_opts)
    ix = SystemProgram.transfer(context.payer, recipient, @lamports)
    message = Transaction.build_message(context.fee_payer, [ix], blockhash)
    partial = Transaction.sign_partial(message, %{1 => context.payer_seed})
    encoded = Base.encode64(Transaction.serialize(partial))

    assert {:ok, %Receipt{} = receipt} =
             Solana.verify(%{"type" => "transaction", "transaction" => encoded}, charge)

    assert is_binary(receipt.reference)
  end

  describe "confidential bundle profile" do
    setup :put_confidential_context

    test "settles a real Token-2022 confidential transfer bundle", context do
      charge = confidential_charge(context)

      assert {:ok, %Receipt{} = receipt} =
               Solana.verify(
                 %{"type" => "bundle", "transactions" => context.confidential_success_bundle},
                 charge
               )

      assert receipt.method == "solana"
      assert receipt.extensions == %{"delivery" => "pending"}
      assert {:ok, <<_::binary-64>>} = Base58.decode(receipt.reference)
    end

    test "rejects a real confidential bundle whose credited amount differs", context do
      charge = confidential_charge(context)

      assert {:error, %MPP.Errors{} = error} =
               Solana.verify(
                 %{"type" => "bundle", "transactions" => context.confidential_wrong_amount_bundle},
                 charge
               )

      assert error.detail =~ "recipient account balance delta"
    end
  end

  defp sol_charge(context, recipient) do
    {:ok, charge} =
      Charge.new(
        amount: Integer.to_string(@lamports),
        currency: "sol",
        recipient: Keys.to_address(recipient)
      )

    %{
      charge
      | method_details: %{
          "rpc_url" => context.rpc_url,
          "network" => "devnet",
          "store" => false,
          "push" => "unbound"
        }
    }
  end

  defp memo_bound_charge(context, recipient, challenge_id) do
    charge = sol_charge(context, recipient)

    %{
      charge
      | method_details: Map.merge(charge.method_details, %{"push" => "challenge_memo", "challenge_id" => challenge_id})
    }
  end

  defp send_with_memo!(context, recipient, memo) do
    {:ok, %{blockhash: blockhash}} = RPC.get_latest_blockhash(context.rpc_opts)
    {:ok, memo_program} = Base58.decode("MemoSq4gqABAXKb96qnH8TysNcWxMyWCqXgDLGmfcHr")

    ixs = [
      SystemProgram.transfer(context.payer, recipient, @lamports),
      %Transaction.Instruction{program_id: memo_program, accounts: [], data: memo}
    ]

    message = Transaction.build_message(context.payer, ixs, blockhash)
    tx = Transaction.sign(message, [context.payer_seed])

    {:ok, signature} =
      RPC.send_and_confirm(tx, Keyword.put(context.rpc_opts, :timeout, @confirmation_timeout_ms))

    signature
  end

  defp put_fee_payer(charge, context) do
    %{
      charge
      | method_details:
          Map.merge(charge.method_details, %{
            "fee_payer" => true,
            "fee_payer_private_key" => Base.encode16(context.fee_payer_seed, case: :lower)
          })
    }
  end

  defp put_confidential_context(context) do
    refresh_bundles!()

    names = ~w(
      SOLANA_CONFIDENTIAL_MINT
      SOLANA_CONFIDENTIAL_RECIPIENT
      SOLANA_CONFIDENTIAL_ELGAMAL_SECRET_KEY
      SOLANA_CONFIDENTIAL_AMOUNT
      SOLANA_CONFIDENTIAL_DECIMALS
      SOLANA_CONFIDENTIAL_SUCCESS_BUNDLE_JSON
      SOLANA_CONFIDENTIAL_WRONG_AMOUNT_BUNDLE_JSON
    )

    values = Map.new(names, &{&1, System.get_env(&1)})

    if Enum.any?(values, fn {_name, value} -> is_nil(value) or value == "" end) do
      flunk(confidential_setup_message())
    end

    {:ok,
     Map.merge(context, %{
       confidential_mint: values["SOLANA_CONFIDENTIAL_MINT"],
       confidential_recipient: values["SOLANA_CONFIDENTIAL_RECIPIENT"],
       confidential_secret: values["SOLANA_CONFIDENTIAL_ELGAMAL_SECRET_KEY"],
       confidential_amount: values["SOLANA_CONFIDENTIAL_AMOUNT"],
       confidential_decimals: parse_confidential_decimals!(values["SOLANA_CONFIDENTIAL_DECIMALS"]),
       confidential_success_bundle:
         decode_bundle!(values["SOLANA_CONFIDENTIAL_SUCCESS_BUNDLE_JSON"], "SOLANA_CONFIDENTIAL_SUCCESS_BUNDLE_JSON"),
       confidential_wrong_amount_bundle:
         decode_bundle!(
           values["SOLANA_CONFIDENTIAL_WRONG_AMOUNT_BUNDLE_JSON"],
           "SOLANA_CONFIDENTIAL_WRONG_AMOUNT_BUNDLE_JSON"
         )
     })}
  end

  # A bundle dies with its blockhash (~60 s on devnet), which is shorter than a
  # full run of this file, so the two confidential tests cannot share one set of
  # exported bundles. `SOLANA_CONFIDENTIAL_BUNDLE_CMD` names a command that
  # reprints both bundles as a JSON object of env names to values; each test
  # then submits bundles minted seconds earlier.
  @bundle_names ~w(SOLANA_CONFIDENTIAL_SUCCESS_BUNDLE_JSON SOLANA_CONFIDENTIAL_WRONG_AMOUNT_BUNDLE_JSON)

  defp refresh_bundles! do
    case System.get_env("SOLANA_CONFIDENTIAL_BUNDLE_CMD") do
      nil ->
        :ok

      command ->
        case System.cmd("sh", ["-c", command]) do
          {output, 0} -> put_refreshed_bundles!(output)
          {output, status} -> flunk("SOLANA_CONFIDENTIAL_BUNDLE_CMD exited #{status}: #{output}")
        end
    end
  end

  defp put_refreshed_bundles!(output) do
    with {:ok, values} when is_map(values) <- Jason.decode(output),
         true <- Enum.all?(values, &fixture_export?/1),
         true <- Enum.all?(@bundle_names, &Map.has_key?(values, &1)) do
      Enum.each(values, fn {name, value} -> System.put_env(name, value) end)
    else
      _other ->
        flunk(
          "SOLANA_CONFIDENTIAL_BUNDLE_CMD must print a JSON object of SOLANA_CONFIDENTIAL_* string exports " <>
            "including both #{Enum.join(@bundle_names, " and ")}, got: #{output}"
        )
    end
  end

  defp fixture_export?({"SOLANA_CONFIDENTIAL_" <> _, value}), do: is_binary(value)
  defp fixture_export?(_other), do: false

  defp confidential_charge(context) do
    {:ok, charge} =
      Charge.new(
        amount: context.confidential_amount,
        currency: context.confidential_mint,
        recipient: context.confidential_recipient
      )

    %{
      charge
      | method_details: %{
          "rpc_url" => context.rpc_url,
          "network" => "devnet",
          "decimals" => context.confidential_decimals,
          "token_program" => @token_2022_program,
          "confidential" => true,
          "recipient_elgamal_secret_key" => context.confidential_secret,
          "fee_payer" => true,
          "fee_payer_private_key" => Base.encode16(context.payer_seed, case: :lower),
          "store" => false
        }
    }
  end

  defp decode_bundle!(encoded, name) do
    case Jason.decode(encoded) do
      {:ok, transactions} when is_list(transactions) and transactions != [] and is_binary(hd(transactions)) ->
        transactions

      _other ->
        flunk("#{name} must be a non-empty JSON array of base64 signed transactions")
    end
  end

  defp parse_confidential_decimals!(value) do
    case Integer.parse(value) do
      {decimals, ""} when decimals in 0..9 -> decimals
      _other -> flunk("SOLANA_CONFIDENTIAL_DECIMALS must be an integer from 0 to 9")
    end
  end

  defp confidential_setup_message do
    """
    Missing Solana confidential-transfer devnet fixtures!

    scripts/solana-confidential-fixtures.sh generates every fixture below from
    the funded devnet keypair:

      op run --environment <ENV_ID> -- ./scripts/solana-confidential-fixtures.sh setup         # one-off devnet state
      ./scripts/solana-confidential-fixtures.sh secrets                                        # print stable exports for 1Password Environment
      op run --environment <ENV_ID> -- ./scripts/solana-confidential-fixtures.sh confidential  # regenerate the bundles and run these two tests

    To configure it by hand instead: create a Token-2022 confidential-transfer
    mint and recipient account, then export the recipient's own ElGamal secret
    and two fresh fee-sponsored bundles. The second bundle must transfer a
    different amount than the challenged SOLANA_CONFIDENTIAL_AMOUNT:

      export SOLANA_CONFIDENTIAL_MINT="<Token-2022 confidential mint>"
      export SOLANA_CONFIDENTIAL_RECIPIENT="<recipient wallet address>"
      export SOLANA_CONFIDENTIAL_ELGAMAL_SECRET_KEY="<base64 32-byte recipient secret>"
      export SOLANA_CONFIDENTIAL_AMOUNT="<success amount in base units>"
      export SOLANA_CONFIDENTIAL_DECIMALS="<mint decimals, 0-9>"
      export SOLANA_CONFIDENTIAL_SUCCESS_BUNDLE_JSON='["<base64 setup tx>","<base64 transfer tx>"]'
      export SOLANA_CONFIDENTIAL_WRONG_AMOUNT_BUNDLE_JSON='["<base64 setup tx>","<base64 transfer tx>"]'

    Both bundles must use the SOLANA_PRIVATE_KEY public key as fee payer, leave
    its signature slot empty, return all proof-account rent to it, and use a
    current devnet blockhash. A bundle dies with its blockhash (~60 s), which is
    shorter than a full run of this file, so either run the two tests separately
    against freshly generated bundles, or have each test mint its own pair:

      export SOLANA_CONFIDENTIAL_BUNDLE_CMD="./scripts/solana-confidential-fixtures.sh bundles-json"

    Setup guide:
      https://solana.com/docs/tokens/extensions/confidential-transfer

    Then run:
      op run --environment <ENV_ID> -- mix test test/mpp/methods/solana_integration_test.exs --include integration
    """
  end

  defp fund_fee_payer!(context) do
    {:ok, %{blockhash: blockhash}} = RPC.get_latest_blockhash(context.rpc_opts)
    ix = SystemProgram.transfer(context.payer, context.fee_payer, @fee_payer_lamports)
    message = Transaction.build_message(context.payer, [ix], blockhash)
    tx = Transaction.sign(message, [context.payer_seed])

    case RPC.send_and_confirm(tx, Keyword.put(context.rpc_opts, :timeout, @confirmation_timeout_ms)) do
      {:ok, _sig} ->
        :ok

      {:error, reason} ->
        flunk("Failed to fund fee-payer account for pull-mode co-sign: #{inspect(reason)}")
    end
  end

  defp decode_seed!(key) do
    trimmed = String.trim(key)

    cond do
      String.starts_with?(trimmed, "[") ->
        case Keys.from_json(trimmed) do
          {:ok, {_pub, seed}} -> seed
          {:error, reason} -> flunk("SOLANA_PRIVATE_KEY JSON keypair is invalid: #{inspect(reason)}")
        end

      hex_seed?(trimmed) ->
        decode_hex_seed!(trimmed)

      true ->
        case Base58.decode(trimmed) do
          {:ok, <<seed::binary-32>>} -> seed
          {:ok, <<seed::binary-32, _pub::binary-32>>} -> seed
          other -> flunk("SOLANA_PRIVATE_KEY is not a valid hex, base58, or JSON key: #{inspect(other)}")
        end
    end
  end

  defp hex_seed?(value) do
    hex = String.replace_prefix(value, "0x", "")
    Regex.match?(~r/\A[0-9a-fA-F]+\z/, hex) and byte_size(hex) in [64, 128]
  end

  defp decode_hex_seed!(value) do
    hex = String.replace_prefix(value, "0x", "")

    case Base.decode16(hex, case: :mixed) do
      {:ok, <<seed::binary-32>>} -> seed
      {:ok, <<seed::binary-32, _pub::binary-32>>} -> seed
      _other -> flunk("SOLANA_PRIVATE_KEY hex seed is not 32 or 64 bytes")
    end
  end
end
