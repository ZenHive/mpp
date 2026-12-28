defmodule MPP.Session.ChannelTest do
  use ExUnit.Case, async: true

  alias MPP.Session.Channel

  @payer "0x3d6885f89100445ca9869d1b0a49c97cfdbafeee"
  @recipient "0xda2390fEE8d9744b39A8A855675649e95617aCd8"
  @operator "0x0000000000000000000000000000000000000000"
  @token "0x20C0000000000000000000000000000000000000"
  @salt "0xfb05173ba9285aef8a91f275930f68ad3565a491edb810c07baa60b643fdd378"
  @authorized_signer "0xFE9d3D9cBb5f6FBe495b03f7Ec90d4Adc22126f5"
  @expiring_nonce_hash "0x4e40183cda8c676032af4f7b038178505d877ae1c36b374239fe20ac3485c3ab"
  @escrow_contract "0x4d50500000000000000000000000000000000000"
  @chain_id 42_431

  # refs/mpp-rs/src/protocol/methods/tempo/precompile_voucher.rs
  # compute_precompile_channel_id_matches_mppx_golden.
  @tip1034_channel_id "0xb3946b996bd166db3b61fba0f6af2918b6687bc054e2f4bae979edffc7bd0b4d"

  describe "compute_id/1" do
    test "matches the mpp-rs TIP-1034 golden vector" do
      assert {:ok, @tip1034_channel_id} = Channel.compute_id(id_params())
      assert Channel.compute_id!(Map.to_list(id_params())) == @tip1034_channel_id
    end

    test "binds every channel identity input" do
      replacements = %{
        payer: "0xaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
        payee: "0xbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
        operator: "0x9999999999999999999999999999999999999999",
        token: "0xcccccccccccccccccccccccccccccccccccccccc",
        salt: "0x0000000000000000000000000000000000000000000000000000000000000002",
        authorized_signer: "0xdddddddddddddddddddddddddddddddddddddddd",
        expiring_nonce_hash: "0x" <> String.duplicate("88", 32),
        escrow_contract: "0xeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee",
        chain_id: 1
      }

      for {field, replacement} <- replacements do
        assert {:ok, changed_id} = Channel.compute_id(Map.put(id_params(), field, replacement))
        refute changed_id == @tip1034_channel_id
      end
    end

    test "rejects malformed identity fields" do
      assert {:error, {:invalid_address, :payer}} =
               Channel.compute_id(Map.put(id_params(), :payer, "0xdead"))

      assert {:error, :invalid_salt} =
               Channel.compute_id(Map.put(id_params(), :salt, "0x01"))

      assert {:error, :invalid_expiring_nonce_hash} =
               Channel.compute_id(Map.put(id_params(), :expiring_nonce_hash, "0x01"))

      assert {:error, :invalid_chain_id} =
               Channel.compute_id(Map.put(id_params(), :chain_id, -1))

      assert {:error, :invalid_channel_id_parameters} = Channel.compute_id(%{})
      assert {:error, {:invalid_channel_id, nil}} = Channel.normalize_id(nil)

      assert_raise ArgumentError, fn ->
        Channel.compute_id!(Map.put(id_params(), :chain_id, -1))
      end
    end
  end

  describe "retained vouchers" do
    test "keeps superseded vouchers above the settled amount, ascending" do
      channel = accept_vouchers([10, 20, 30])
      assert channel.proof.amount == 30
      assert Enum.map(channel.retained_proofs, & &1.amount) == [10, 20]

      {:ok, channel} = accept_voucher(%{channel | settled: 10}, 40, retain_superseded: true)
      assert Enum.map(channel.retained_proofs, & &1.amount) == [20, 30]
      assert hd(channel.retained_proofs).signature == "sig-20"
    end

    test "drops the most crowded voucher beyond sixteen" do
      # refs/mppx/src/tempo/session/server/ChannelStore.ts:601-615: 35 sits between
      # 30 and 40, so its neighbours are closest once 17 vouchers are superseded.
      amounts = Enum.sort([35 | Enum.map(1..16, &(&1 * 10))])
      channel = accept_vouchers(amounts ++ [1_000])
      assert Enum.map(channel.retained_proofs, & &1.amount) == Enum.map(1..16, &(&1 * 10))
    end

    test "settleable_proof/1 picks the largest within spent and above settled" do
      channel = accept_vouchers([100, 200, 300])

      for {spent, settled, amount} <- [{99, 0, nil}, {100, 0, 100}, {299, 0, 200}, {300, 0, 300}, {299, 200, nil}] do
        proof = Channel.settleable_proof(%{channel | spent: spent, settled: settled})
        assert (proof && proof.amount) == amount
      end
    end

    test "keeps no earlier signature by default, nor without an escrow contract" do
      for {overrides, opts} <- [
            {[], []},
            {[], [retain_superseded: false]},
            {[escrow: nil, chain_id: nil], [retain_superseded: true]}
          ] do
        channel = accept_vouchers([100, 200, 300], opts, overrides)
        assert %Channel{proof: %{amount: 300}, retained_proofs: []} = channel
        refute inspect(channel, limit: :infinity) =~ "sig-200"
      end
    end

    test "finalize_onchain/3 empties the deposit and clears the close request" do
      channel = %{accept_vouchers([100]) | spent: 100, close_requested: true, close_requested_at: 1, closing: true}

      assert %Channel{
               status: :closed,
               deposit: 0,
               close_requested: false,
               close_requested_at: nil,
               closing: false,
               settled: 100,
               spent: 100
             } = closed = Channel.finalize_onchain(channel, 100)

      assert Channel.remaining_deposit(closed) == 0
    end

    defp accept_vouchers(amounts, opts \\ [retain_superseded: true], overrides \\ []) do
      defaults = [
        chain_id: 42_431,
        escrow: "0x4d50500000000000000000000000000000000000",
        deposit: 2_000,
        cumulative_amount: 0,
        spent: 0,
        settled: 0
      ]

      channel = channel_opts() |> Keyword.merge(defaults) |> Keyword.merge(overrides) |> Channel.new!()

      Enum.reduce(amounts, channel, fn amount, channel ->
        {:ok, channel} = accept_voucher(channel, amount, opts)
        channel
      end)
    end

    defp accept_voucher(channel, amount, opts),
      do: Channel.apply_voucher(channel, amount, Channel.new_proof(amount, "sig-#{amount}", nil), opts)
  end

  describe "channel lifecycle" do
    test "transitions open to active to closed" do
      assert {:ok, open} = Channel.new(channel_opts())
      assert open.status == :open
      assert open.cumulative_amount == 0

      assert {:ok, active} = Channel.activate(open)
      assert active.status == :active

      assert {:ok, closed} = Channel.close(active)
      assert closed.status == :closed
    end

    test "rejects invalid transitions" do
      open = Channel.new!(channel_opts())

      assert {:error, {:invalid_transition, :open, :closed}} = Channel.close(open)
      assert {:ok, active} = Channel.activate(open)
      assert {:error, {:invalid_transition, :active, :active}} = Channel.activate(active)
      assert {:ok, closed} = Channel.close(active)
      assert {:error, {:invalid_transition, :closed, :closed}} = Channel.close(closed)
    end

    test "validates channel state amounts and identifiers" do
      assert {:error, {:invalid_channel_id, "0xdead"}} =
               Channel.new(Keyword.put(channel_opts(), :channel_id, "0xdead"))

      assert {:error, {:invalid_amount, :deposit}} =
               Channel.new(Keyword.put(channel_opts(), :deposit, -1))

      assert {:error, {:invalid_amount, :cumulative_amount}} =
               Channel.new(Keyword.put(channel_opts(), :cumulative_amount, "1"))

      assert {:error, :cumulative_amount_exceeds_deposit} =
               Channel.new(Keyword.merge(channel_opts(), deposit: 1, cumulative_amount: 2))

      assert {:error, :spent_exceeds_cumulative} =
               Channel.new(Keyword.merge(channel_opts(), cumulative_amount: 1, spent: 2))

      assert_raise ArgumentError, fn ->
        Channel.new!(Keyword.put(channel_opts(), :payer, "invalid"))
      end
    end
  end

  describe "verified_payer" do
    test "is nil by default and kept when a voucher replaces the proof" do
      assert Channel.new!(channel_opts()).verified_payer == nil

      open = %{Channel.new!(channel_opts()) | verified_payer: @payer}
      proof = Channel.new_proof(250, "sig-a", nil)
      assert {:ok, %Channel{verified_payer: @payer, proof: ^proof}} = Channel.apply_voucher(open, 250, proof)
    end

    test "upgrade/1 moves the payer that 0.29.0 stored in the proof" do
      proof = Channel.new_proof(250, "sig-a", nil)

      # 0.29.0 structs have no `verified_payer` key, as a store decodes them.
      stored =
        channel_opts()
        |> Channel.new!()
        |> Map.from_struct()
        |> Map.delete(:verified_payer)
        |> Map.merge(%{__struct__: Channel, proof: Map.put(proof, :verified_payer, @payer)})
        |> :erlang.term_to_binary()
        |> :erlang.binary_to_term()

      assert %Channel{verified_payer: @payer, proof: ^proof} = upgraded = Channel.upgrade(stored)
      assert Channel.upgrade(upgraded) == upgraded
    end

    test "upgrade/1 drops a proof payer that conflicts with the channel payer or the field" do
      proof = Channel.new_proof(250, "sig-a", nil)
      channel = Channel.new!(channel_opts())

      for {field, legacy, expected} <- [
            {nil, @recipient, nil},
            {@payer, @recipient, @payer},
            {@recipient, @payer, @recipient}
          ] do
        stored = %{channel | verified_payer: field, proof: Map.put(proof, :verified_payer, legacy)}
        assert %Channel{verified_payer: ^expected, proof: ^proof} = Channel.upgrade(stored)
      end
    end
  end

  describe "balance tracking" do
    test "tracks available voucher balance and remaining deposit" do
      channel = Channel.new!(Keyword.merge(channel_opts(), cumulative_amount: 400, spent: 150))

      assert Channel.available_balance(channel) == 250
      assert Channel.remaining_deposit(channel) == 999_600
    end

    test "apply_voucher raises the ceiling and activates an open channel" do
      open = Channel.new!(channel_opts())

      assert {:ok, active} = Channel.apply_voucher(open, 250)
      assert active.status == :active
      assert active.cumulative_amount == 250

      assert {:ok, ^active} = Channel.apply_voucher(active, 250)
      assert {:error, :voucher_not_monotonic} = Channel.apply_voucher(active, 100)
      assert {:error, :amount_exceeds_deposit} = Channel.apply_voucher(active, 2_000_000)
    end

    test "proof is nil by default and only a strictly higher claim replaces it" do
      open = Channel.new!(channel_opts())
      assert is_nil(open.proof)

      first = %{amount: 250, signature: "sig-a", public_key: "key-a"}
      assert {:ok, active} = Channel.apply_voucher(open, 250, first)
      assert active.proof == first

      assert {:ok, same} = Channel.apply_voucher(active, 250, %{amount: 250, signature: "sig-b", public_key: "key-b"})
      assert same.proof == first

      higher = %{amount: 400, signature: "sig-c", public_key: "key-c"}
      assert {:ok, raised} = Channel.apply_voucher(active, 400, higher)
      assert raised.proof == higher
      assert {:error, :voucher_not_monotonic} = Channel.apply_voucher(raised, 300, first)
      assert raised.proof == higher
    end

    test "apply_verified_deposit raises the ceiling to the verified total and apply_spend consumes authorized balance" do
      {:ok, channel} = channel_opts() |> Channel.new!() |> Channel.apply_voucher(200)

      assert {:error, :deposit_not_increased} = Channel.apply_verified_deposit(channel, channel.deposit)
      assert {:error, :deposit_not_increased} = Channel.apply_verified_deposit(channel, channel.deposit - 1)
      assert {:ok, topped} = Channel.apply_verified_deposit(channel, 1_000_050)
      assert topped.deposit == 1_000_050

      assert {:ok, spent} = Channel.apply_spend(topped, 80)
      assert spent.spent == 80
      assert spent.units == 1
      assert Channel.available_balance(spent) == 120
      assert {:error, :insufficient_balance} = Channel.apply_spend(spent, 121)
    end

    test "apply_verified_deposit folds in settled without consuming accepted credit" do
      {:ok, channel} = channel_opts() |> Channel.new!() |> Channel.apply_voucher(200)
      {:ok, channel} = Channel.apply_spend(channel, 50)

      assert {:ok, topped} = Channel.apply_verified_deposit(channel, 1_000_100, 120)
      assert {topped.settled, topped.spent, topped.cumulative_amount} == {120, 50, 200}
      assert Channel.available_balance(topped) == 150

      # Settled never decreases, and an already-counted settlement is not re-added.
      assert {:ok, again} = Channel.apply_verified_deposit(topped, 1_000_200, 60)
      assert {again.settled, again.spent, again.cumulative_amount} == {120, 50, 200}

      assert {:ok, beyond} = Channel.apply_verified_deposit(again, 1_000_300, 250)
      assert {beyond.settled, beyond.spent, beyond.cumulative_amount} == {250, 250, 250}

      assert {:error, {:invalid_amount, :settled}} = Channel.apply_verified_deposit(channel, 1_000_100, 1_000_101)
      assert {:error, {:invalid_amount, :settled}} = Channel.apply_verified_deposit(channel, 1_000_100, -1)
    end

    test "new/1 records settled funds and requires them to be spent" do
      channel = Channel.new!(Keyword.merge(channel_opts(), cumulative_amount: 90, spent: 40, settled: 40))
      assert channel.settled == 40
      assert Channel.new!(channel_opts()).settled == 0

      assert {:error, :settled_exceeds_spent} =
               Channel.new(Keyword.merge(channel_opts(), cumulative_amount: 90, spent: 30, settled: 40))

      assert {:error, {:invalid_amount, :settled}} = Channel.new(Keyword.put(channel_opts(), :settled, -1))
    end

    test "rejects balance mutations on a closed channel" do
      {:ok, closed} = channel_opts() |> Channel.new!() |> Channel.activate() |> elem(1) |> Channel.close()

      assert {:error, {:invalid_transition, :closed, :active}} = Channel.apply_voucher(closed, 1)
      assert {:error, {:invalid_transition, :closed, :active}} = Channel.apply_verified_deposit(closed, 10_000_000)
      assert {:error, {:invalid_transition, :closed, :active}} = Channel.apply_spend(closed, 1)
    end

    test "a pending close blocks balance mutations and competing closes until released or closed" do
      {:ok, active} = channel_opts() |> Channel.new!() |> Channel.activate()
      {:ok, closing} = Channel.mark_closing(active)

      assert {:error, :channel_closing} = Channel.mark_closing(closing)
      assert {:error, :channel_closing} = Channel.apply_voucher(closing, 1)
      assert {:error, :channel_closing} = Channel.apply_verified_deposit(closing, 10_000_000)
      assert {:error, :channel_closing} = Channel.apply_spend(closing, 0)
      assert {:error, {:invalid_transition, :open, :closed}} = channel_opts() |> Channel.new!() |> Channel.mark_closing()

      assert {:error, :channel_closing} = Channel.close(closing)
      assert Channel.clear_closing(closing) == active
      assert {:ok, %Channel{status: :closed, closing: false}} = closing |> Channel.clear_closing() |> Channel.close()
    end

    test "rejects non-integer balance mutations and treats a zero spend as a no-op" do
      channel = Channel.new!(channel_opts())

      assert {:error, {:invalid_amount, :cumulative_amount}} = Channel.apply_voucher(channel, "1")
      assert {:error, {:invalid_amount, :deposit}} = Channel.apply_verified_deposit(channel, "2000000")
      assert {:error, {:invalid_amount, :spent}} = Channel.apply_spend(channel, -1)
      assert {:ok, ^channel} = Channel.apply_spend(channel, 0)
    end
  end

  describe "on-chain state" do
    test "apply_onchain_state replaces the deposit and folds in settled" do
      {:ok, channel} = Channel.activate(Channel.new!(Keyword.merge(channel_opts(), cumulative_amount: 400, spent: 100)))

      assert {:ok, %Channel{deposit: 500, settled: 0, spent: 100, cumulative_amount: 400}} =
               Channel.apply_onchain_state(channel, 500, 0)

      assert {:ok, %Channel{settled: 200, spent: 100, cumulative_amount: 400}} =
               Channel.apply_onchain_state(channel, 500, 200)

      assert {:ok, %Channel{settled: 400, spent: 100, cumulative_amount: 400}} =
               Channel.apply_onchain_state(channel, 500, 400)

      assert {:ok, %Channel{settled: 450, spent: 450, cumulative_amount: 450}} =
               Channel.apply_onchain_state(channel, 500, 450)

      settled = %{channel | settled: 300, spent: 300}
      assert {:ok, %Channel{settled: 300}} = Channel.apply_onchain_state(settled, 500, 100)
    end

    test "apply_onchain_state rejects a deposit below the accepted amount and invalid input" do
      {:ok, channel} = Channel.activate(Channel.new!(Keyword.put(channel_opts(), :cumulative_amount, 400)))

      assert {:error, :deposit_below_cumulative} = Channel.apply_onchain_state(channel, 399, 0)
      assert {:error, {:invalid_amount, :deposit}} = Channel.apply_onchain_state(channel, 500, 600)
      assert {:error, {:invalid_amount, :deposit}} = Channel.apply_onchain_state(channel, 500, -1)
      assert {:error, {:invalid_amount, :deposit}} = Channel.apply_onchain_state(channel, nil, 0)
    end

    test "a channel with a recorded close accepts no vouchers, spends, top-ups or state refreshes" do
      {:ok, channel} = Channel.activate(Channel.new!(Keyword.put(channel_opts(), :cumulative_amount, 400)))
      marked = Channel.mark_close_requested(channel)

      assert marked.close_requested
      assert {:error, :channel_close_requested} = Channel.apply_voucher(marked, 500)
      assert {:error, :channel_close_requested} = Channel.apply_spend(marked, 10)
      assert {:error, :channel_close_requested} = Channel.apply_verified_deposit(marked, 2_000_000)
      assert {:error, :channel_close_requested} = Channel.apply_onchain_state(marked, 2_000_000, 0)
      assert {:ok, %Channel{status: :closed}} = Channel.close(marked)
    end

    test "apply_onchain_state rejects closed and closing channels" do
      {:ok, channel} = Channel.activate(Channel.new!(channel_opts()))
      {:ok, closed} = Channel.close(channel)
      {:ok, closing} = Channel.mark_closing(channel)

      assert {:error, {:invalid_transition, :closed, :active}} = Channel.apply_onchain_state(closed, 10, 0)
      assert {:error, :channel_closing} = Channel.apply_onchain_state(closing, 10, 0)
    end
  end

  describe "XRPL identity" do
    @xrpl_payer "rnuh5j7ZarfCymLtgrGuBnPzTWdZ9SXHjQ"
    @xrpl_payee "rsGNsDhce3dugGQt9hfawTmDtr76nqTz8D"
    @xrpl_fixture "test/fixtures/xrpl/session.json" |> File.read!() |> Jason.decode!()

    test "accepts classic addresses and XRP as the channel token" do
      assert {:ok, channel} =
               Channel.new(
                 channel_id: @xrpl_fixture["channelId"],
                 payer: @xrpl_payer,
                 recipient: @xrpl_payee,
                 token: "XRP",
                 deposit: 1_000_000
               )

      assert channel.payer == @xrpl_payer
      assert channel.token == "XRP"
      assert {:ok, String.upcase(@xrpl_fixture["channelId"])} == Channel.to_xrpl_id(channel.channel_id)
    end

    test "compute_xrpl_id matches xrpl.js hashPaymentChannel" do
      vector = @xrpl_fixture["hashPaymentChannel"]

      assert {:ok, "0x" <> hex} =
               Channel.compute_xrpl_id(vector["account"], vector["destination"], vector["sequence"])

      assert String.upcase(hex) == vector["channelId"]

      assert {:ok, "0x" <> fixture_hex} =
               Channel.compute_xrpl_id(@xrpl_payer, @xrpl_payee, @xrpl_fixture["sequence"])

      assert String.upcase(fixture_hex) == @xrpl_fixture["channelId"]

      assert {:error, :invalid_channel_id_parameters} =
               Channel.compute_xrpl_id(@xrpl_payer, @xrpl_payee, 0x1_0000_0000)
    end
  end

  describe "action wire values" do
    test "uses camelCase only at the JSON boundary" do
      mappings = [open: "open", top_up: "topUp", voucher: "voucher", close: "close"]

      for {action, wire_value} <- mappings do
        assert Channel.action_to_wire(action) == wire_value
        assert Channel.action_from_wire(wire_value) == {:ok, action}
      end

      assert {:error, :invalid_action} = Channel.action_from_wire("top_up")
      assert {:error, :invalid_action} = Channel.action_from_wire(:top_up)
    end
  end

  defp id_params do
    %{
      payer: @payer,
      payee: @recipient,
      operator: @operator,
      token: @token,
      salt: @salt,
      authorized_signer: @authorized_signer,
      expiring_nonce_hash: @expiring_nonce_hash,
      escrow_contract: @escrow_contract,
      chain_id: @chain_id
    }
  end

  defp channel_opts do
    [
      channel_id: @tip1034_channel_id,
      payer: @payer,
      recipient: @recipient,
      token: @token,
      deposit: 1_000_000
    ]
  end
end
