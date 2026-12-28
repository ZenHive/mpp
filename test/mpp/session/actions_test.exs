defmodule MPP.Session.ActionsTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias MPP.Errors
  alias MPP.Intents.Session
  alias MPP.Receipt
  alias MPP.Session.Actions
  alias MPP.Session.Channel
  alias MPP.Session.ETSStore
  alias MPP.Session.Payload
  alias MPP.Session.Store
  alias MPP.Test.InternalPaymentError
  alias MPP.Test.SessionChainState
  alias MPP.Test.SessionSigning
  alias MPP.Test.SubscriptionHelpers
  alias Onchain.Address

  @channel_id "0x5db832ef1f06a767e0561f2fe53231240f8804895a21d5804ddb15b329c73c5e"
  @payer "0x1111111111111111111111111111111111111111"
  @recipient "0x2222222222222222222222222222222222222222"
  @token "0x3333333333333333333333333333333333333333"
  @transaction "0x76abcd"
  @signature "0x729359a3e060a6822af39785f1c806d820f6fb25bf94cb075038c60dc33fb37262db7e618685db686c2f870ead2e955ae0d907dde5739607d15ef1dafc65a31b1c"
  @signer "0xf39Fd6e51aad88F6F4ce6aB8827279cffFb92266"
  @tip1034_channel_id "0x57e629663a75a0a49f8dc65c9f62ee38ab5dfa9124d7316d160766e4ecbc1227"
  @tip1034_escrow "0x4d50500000000000000000000000000000000000"
  @tip1034_signature "0x543a3c0d8484f2f0e2a6f190c87e07803cf96b9abdd6d15337455469c003861f40ef9cbf9411ef324692c1bfbc384efee9fd0476d1cd46743afcd6c82638b3b11b"
  @tip1034_amount 50
  @zero_address "0x0000000000000000000000000000000000000000"
  @close_tx_hash "0x" <> String.duplicate("ab", 32)

  defmodule FailingStore do
    @moduledoc false
    @behaviour Store

    @impl true
    def get(_channel_id), do: {:error, :unavailable}
    @impl true
    def put(_channel), do: {:error, :unavailable}
    @impl true
    def update(_channel_id, _fun), do: {:error, :unavailable}
    @impl true
    def delete(_channel_id), do: {:error, :unavailable}
  end

  setup do
    name = unique_store_name()
    start_supervised!(ETSStore.child_spec(name: name))
    {:ok, store: {ETSStore, [name: name]}, opts: base_opts({ETSStore, [name: name]})}
  end

  describe "action lifecycle" do
    test "open → voucher → topUp → close tracks channel balance", %{opts: opts, store: store} do
      assert {:ok, open_receipt} = Actions.dispatch(open_payload(100), opts)
      assert open_receipt.reference == @channel_id
      assert open_receipt.extensions["action"] == "open"
      assert open_receipt.extensions["intent"] == "session"
      assert open_receipt.extensions["challengeId"] == "challenge-1"
      assert open_receipt.extensions["acceptedCumulative"] == "100"
      assert open_receipt.extensions["spent"] == "10"
      assert open_receipt.extensions["units"] == 1
      refute Map.has_key?(open_receipt.extensions, "txHash")

      assert {:ok, channel} = Store.get(store, @channel_id)
      assert channel.status == :active
      assert channel.deposit == 1_000
      assert channel.cumulative_amount == 100
      assert channel.spent == 10
      assert channel.proof == Channel.new_proof(100, sign(@channel_id, 100), nil)
      assert Channel.available_balance(channel) == 90
      assert Channel.remaining_deposit(channel) == 900

      assert {:ok, voucher_receipt} = Actions.dispatch(voucher_payload(250), opts)
      assert voucher_receipt.extensions["action"] == "voucher"
      assert voucher_receipt.extensions["intent"] == "session"
      assert voucher_receipt.extensions["challengeId"] == "challenge-1"
      assert voucher_receipt.extensions["acceptedCumulative"] == "250"
      assert voucher_receipt.extensions["spent"] == "20"
      refute Map.has_key?(voucher_receipt.extensions, "txHash")

      top_up_opts = Keyword.put(opts, :verify_top_up, fn _payload, _channel, _opts -> {:ok, state(%{deposit: 1_400})} end)
      assert {:ok, top_up_receipt} = Actions.dispatch(top_up_payload(400), top_up_opts)
      assert top_up_receipt.extensions["action"] == "topUp"
      assert top_up_receipt.extensions["intent"] == "session"
      assert top_up_receipt.extensions["challengeId"] == "challenge-1"
      refute Map.has_key?(top_up_receipt.extensions, "txHash")
      assert {:ok, topped} = Store.get(store, @channel_id)
      assert topped.deposit == 1_400
      assert topped.cumulative_amount == 250

      assert {:ok, close_receipt} = Actions.dispatch(close_payload(250), opts)
      assert close_receipt.extensions["action"] == "close"
      assert close_receipt.extensions["intent"] == "session"
      assert close_receipt.extensions["challengeId"] == "challenge-1"
      assert close_receipt.reference == @channel_id
      assert close_receipt.extensions["txHash"] == @close_tx_hash
      assert {:ok, closed} = Store.get(store, @channel_id)
      assert closed.status == :closed
      assert closed.proof.tx_hash == @close_tx_hash
      assert closed.cumulative_amount == 250
      assert closed.spent == 20
    end

    test "verify/2 reads store and identity from the session intent", %{store: store} do
      {:ok, session} =
        Session.new(
          amount: "10",
          currency: @token,
          recipient: @recipient,
          suggested_deposit: "1000",
          method_details: %{
            "session_store" => store,
            "verify_open" => funded(1_000),
            "payer" => @payer,
            "token" => @token,
            "method" => "mocksession",
            "escrowContract" => @tip1034_escrow,
            "chainId" => 42_431,
            "authorizedSigner" => @signer,
            "challenge_id" => "challenge-1"
          }
        )

      assert {:ok, receipt} = Actions.verify(open_payload(50), session)
      assert receipt.method == "mocksession"
      assert receipt.extensions["spent"] == "10"
      assert receipt.extensions["intent"] == "session"
      assert receipt.extensions["challengeId"] == "challenge-1"
    end

    test "verify/2 honors the server-only request amount override", %{store: store} do
      {:ok, session} =
        Session.new(
          amount: "10",
          currency: @token,
          recipient: @recipient,
          suggested_deposit: "1000",
          method_details: %{
            "session_store" => store,
            "verify_open" => funded(1_000),
            "payer" => @payer,
            "token" => @token,
            "method" => "mocksession",
            "escrowContract" => @tip1034_escrow,
            "chainId" => 42_431,
            "authorizedSigner" => @signer,
            "request_amount" => 0
          }
        )

      assert {:ok, receipt} = Actions.verify(open_payload(50), session)
      assert receipt.extensions["spent"] == "0"
      assert receipt.extensions["units"] == 0
    end
  end

  describe "session binding" do
    test "all actions bind a supplied credential source to the channel payer and chain", %{opts: opts, store: store} do
      details = %{
        "session_store" => store,
        "verify_open" => funded(1_000),
        "verify_channel_state" => &SessionChainState.mirror/2,
        "verify_top_up" => fn _, _, _ -> flunk("unexpected topUp") end,
        "settle_close" => fn _, _, _ -> flunk("unexpected settlement") end,
        "payer" => @payer,
        "authorizedSigner" => @signer,
        "escrowContract" => @tip1034_escrow,
        "chainId" => 42_431
      }

      {:ok, session} = Session.new(amount: "10", currency: @token, recipient: @recipient, method_details: details)

      verify = fn payload, source ->
        Actions.verify(payload, %{session | method_details: Map.put(details, "credential_source", source)})
      end

      for source <- [MPP.DID.evm_did(@signer, 42_431), MPP.DID.evm_did(@payer, 4217), "invalid"] do
        assert {:error, %Errors{detail: "credential source does not match channel payer and chain"}} =
                 verify.(open_payload(50), source)

        assert :not_found = Store.get(store, @channel_id)
      end

      assert {:error, %Errors{detail: detail}} = verify.(open_payload(50), MPP.DID.evm_did(@payer, 42_431))
      assert detail =~ "not authenticated"
      assert :not_found = Store.get(store, @channel_id)
      assert {:ok, _} = verify.(open_payload(50), nil)

      assert {:ok, %Channel{chain_id: 42_431, escrow: @tip1034_escrow, opening_commitment: <<0::256>>} = channel} =
               Store.get(store, @channel_id)

      for payload <- [voucher_payload(80), top_up_payload(50), close_payload(50)],
          source <- [MPP.DID.evm_did(@signer, 42_431), MPP.DID.evm_did(@payer, 4217), "invalid"] do
        assert {:error, %Errors{detail: "credential source does not match channel payer and chain"}} =
                 verify.(payload, source)

        assert {:ok, ^channel} = Store.get(store, @channel_id)
      end

      assert {:ok, _} = Actions.dispatch(voucher_payload(80), opts)
    end

    test "a valid signature from a different account cannot attest a configured payer", %{opts: opts, store: store} do
      payload = Map.put(open_payload(50), "transaction", keychain_transaction([]))

      sourced =
        Keyword.merge(opts,
          credential_source: MPP.DID.evm_did(@payer, 42_431),
          verify_open: fn _, _ -> flunk("funded before payer authentication") end
        )

      assert {:error, %Errors{detail: "credential source does not match channel payer and chain"}} =
               Actions.dispatch(payload, sourced)

      assert :not_found = Store.get(store, @channel_id)

      assert {:ok, receipt} = Actions.dispatch(payload, opts)
      refute Actions.verified_payer(payer_session(opts), receipt)

      assert {:ok, voucher} =
               Actions.dispatch(voucher_payload(80), Keyword.put(opts, :credential_source, sourced[:credential_source]))

      refute Actions.verified_payer(payer_session(opts), voucher)
    end

    test "a descriptor open with a delegated voucher signer authenticates the payer's inline access key", %{opts: opts} do
      payer = SubscriptionHelpers.root_address()
      signer = SessionSigning.other_signer_address()
      {id, descriptor} = bound_descriptor(signer, %{"payer" => payer})

      payload =
        id
        |> descriptor_open(descriptor, 50)
        |> Map.put("signature", SessionSigning.sign_voucher_as_other(id, 50, @tip1034_escrow, 42_431))
        |> Map.put("transaction", keychain_transaction([]))

      opts =
        Keyword.merge(opts,
          payer: payer,
          authorized_signer: signer,
          credential_source: MPP.DID.evm_did(payer, 42_431)
        )

      session = payer_session(opts)
      assert {:ok, open} = Actions.dispatch(payload, opts)
      assert Actions.verified_payer(session, open) == payer
      assert {:ok, voucher} = Actions.dispatch(other_voucher("voucher", id, 80), opts)
      assert Actions.verified_payer(session, voucher) == payer
      refute Actions.verified_payer(session, %{voucher | reference: @channel_id})
      refute Actions.verified_payer(payer_session(Keyword.put(opts, :chain_id, 4217)), voucher)
    end

    test "the attested payer is stored outside the settlement proof", %{opts: opts, store: store} do
      payer = SubscriptionHelpers.root_address()
      payload = Map.put(open_payload(50), "transaction", keychain_transaction([]))
      opts = Keyword.put(opts, :payer, payer)

      assert {:ok, _receipt} = Actions.dispatch(payload, opts)
      assert {:ok, channel} = Store.get(store, @channel_id)
      assert channel.verified_payer == payer
      assert channel.proof == Channel.new_proof(50, payload["signature"], nil)
    end

    test "a stored attestation that differs from the channel payer attests nobody", %{opts: opts, store: store} do
      payer = SubscriptionHelpers.root_address()
      opts = Keyword.put(opts, :payer, payer)
      payload = Map.put(open_payload(50), "transaction", keychain_transaction([]))

      assert {:ok, receipt} = Actions.dispatch(payload, opts)
      assert Actions.verified_payer(payer_session(opts), receipt) == payer
      assert {:ok, channel} = Store.get(store, @channel_id)

      for conflicting <- [
            %{channel | verified_payer: @payer},
            %{channel | verified_payer: @payer, proof: Map.put(channel.proof, :verified_payer, payer)},
            %{channel | verified_payer: nil, proof: Map.put(channel.proof, :verified_payer, @payer)}
          ] do
        assert :ok = Store.put(store, conflicting)
        assert Actions.verified_payer(payer_session(opts), receipt) == nil
      end
    end

    test "an open without a settlement proof still attests the payer", %{opts: opts, store: store} do
      payer = SubscriptionHelpers.root_address()
      opts = Keyword.put(opts, :payer, payer)
      {:ok, payload} = Payload.parse(Map.put(open_payload(50), "transaction", keychain_transaction([])))

      assert {:ok, receipt} = Actions.handle(%{payload | signature: nil}, opts)
      assert {:ok, %Channel{proof: nil}} = Store.get(store, @channel_id)
      assert Actions.verified_payer(payer_session(opts), receipt) == payer
    end

    test "an inline key authorization bound to another account does not authenticate the payer", %{
      opts: opts,
      store: store
    } do
      payer = SubscriptionHelpers.root_address()
      {:ok, payer_bytes} = Address.validate(payer)
      {:ok, other_bytes} = Address.validate(@payer)
      # Optional trailing fields in wire order: witness, isAdmin, account.
      bound_to = &Map.put(open_payload(50), "transaction", keychain_transaction(extra_trailing: [<<>>, &1]))

      sourced =
        Keyword.merge(opts,
          payer: payer,
          credential_source: MPP.DID.evm_did(payer, 42_431),
          rpc_url: "https://moderato.invalid",
          req_options: [plug: {Req.Test, __MODULE__}]
        )

      # The inline authorization is refused, and the key is not active on chain either.
      stub_access_key(1)
      preflight = Keyword.put(sourced, :verify_open, fn _, _ -> flunk("funded before payer authentication") end)

      assert {:error, %Errors{detail: "credential source is not authenticated by the opening transaction"}} =
               Actions.dispatch(bound_to.(other_bytes), preflight)

      assert :not_found = Store.get(store, @channel_id)

      Req.Test.stub(__MODULE__, fn _conn -> flunk("looked up a key the inline authorization covers") end)
      assert {:ok, receipt} = Actions.dispatch(bound_to.(payer_bytes), sourced)
      assert Actions.verified_payer(payer_session(sourced), receipt) == payer
    end

    test "a sourceless keychain open without an RPC URL succeeds without attesting a payer", %{opts: opts} do
      payload = Map.put(open_payload(50), "transaction", keychain_transaction(nil))
      opts = Keyword.put(opts, :payer, SubscriptionHelpers.root_address())

      assert {:ok, receipt} = Actions.dispatch(payload, opts)
      assert Actions.verified_payer(payer_session(opts), receipt) == nil
    end

    test "a sourceless keychain open succeeds without a payer when the RPC lookup fails", %{opts: opts} do
      payload = Map.put(open_payload(50), "transaction", keychain_transaction(nil))

      opts =
        Keyword.merge(opts,
          payer: SubscriptionHelpers.root_address(),
          rpc_url: "https://moderato.invalid",
          req_options: [plug: {Req.Test, __MODULE__}]
        )

      caller = self()

      Req.Test.stub(__MODULE__, fn conn ->
        send(caller, :keychain_lookup)
        Req.Test.json(conn, %{"jsonrpc" => "2.0", "error" => %{"code" => -32_000, "message" => "unavailable"}, "id" => 1})
      end)

      assert {:ok, receipt} = Actions.dispatch(payload, opts)
      assert_received :keychain_lookup
      assert Actions.verified_payer(payer_session(opts), receipt) == nil
    end

    test "a different authorization signer requires an active on-chain key before legacy funding", %{
      opts: opts,
      store: store
    } do
      payer = SubscriptionHelpers.root_address()

      payload =
        Map.put(
          open_payload(50),
          "transaction",
          keychain_transaction(root_private_key: SubscriptionHelpers.fee_payer_private_key())
        )

      opts =
        Keyword.merge(opts,
          payer: payer,
          credential_source: MPP.DID.evm_did(payer, 42_431),
          rpc_url: "https://moderato.invalid",
          req_options: [plug: {Req.Test, __MODULE__}]
        )

      preflight = Keyword.put(opts, :verify_open, fn _, _ -> flunk("funded before payer authentication") end)

      Req.Test.stub(__MODULE__, fn conn ->
        Req.Test.json(conn, %{"jsonrpc" => "2.0", "error" => %{"code" => -32_000, "message" => "unavailable"}, "id" => 1})
      end)

      assert {:error, %Errors{status: 503}} = Actions.dispatch(payload, preflight)
      assert :not_found = Store.get(store, @channel_id)
      stub_access_key(1)
      assert {:error, %Errors{detail: detail}} = Actions.dispatch(payload, preflight)
      assert detail =~ "not authenticated"
      assert :not_found = Store.get(store, @channel_id)

      for authorization <- [nil, [access_key: SubscriptionHelpers.fee_payer_address()]] do
        other = Map.put(payload, "transaction", keychain_transaction(authorization))
        assert {:error, %Errors{detail: ^detail}} = Actions.dispatch(other, preflight)
      end

      stub_access_key(0)
      assert {:ok, receipt} = Actions.dispatch(payload, opts)
      assert Actions.verified_payer(payer_session(opts), receipt) == payer
    end

    test "open checks the source against the payer confirmed by the funding verifier", %{opts: opts, store: store} do
      payload = Map.put(open_payload(50), "transaction", keychain_transaction([]))

      opts =
        opts
        |> Keyword.delete(:payer)
        |> Keyword.put(:verify_open, fn _, _ -> {:ok, state(%{deposit: 1_000, payer: @payer})} end)
        |> Keyword.put(:credential_source, MPP.DID.evm_did(@signer, 42_431))

      assert {:error, %Errors{detail: "credential source does not match channel payer and chain"}} =
               Actions.dispatch(payload, opts)

      assert :not_found = Store.get(store, @channel_id)
    end

    test "voucher, topUp and close require the stored chain and escrow", %{opts: opts, store: store} do
      assert {:ok, _} = Actions.dispatch(open_payload(50), opts)
      assert {:ok, channel} = Store.get(store, @channel_id)

      opts =
        Keyword.merge(opts,
          verify_channel_state: fn _, _ -> flunk("unexpected channel read") end,
          verify_top_up: fn _, _, _ -> flunk("unexpected topUp") end,
          settle_close: fn _, _, _ -> flunk("unexpected settlement") end
        )

      for payload <- [voucher_payload(80), top_up_payload(50), close_payload(50)],
          {key, value, detail} <- [
            {:chain_id, 4217, "session chain does not match channel"},
            {:escrow_contract, @recipient, "session escrow does not match channel"},
            {:recipient, @payer, "session recipient does not match channel"},
            {:token, @recipient, "session currency does not match channel"}
          ] do
        assert {:error, %Errors{detail: ^detail}} = Actions.dispatch(payload, Keyword.put(opts, key, value))
        assert {:ok, ^channel} = Store.get(store, @channel_id)
      end
    end
  end

  describe "session account commitments" do
    test "the open voucher requires a confirmed zero opening commitment", %{opts: opts, store: store} do
      for {commitment, detail} <- [
            {nil, "channel opening commitment is required"},
            {Onchain.Hex.encode(<<1::256>>), "opening commitment does not authorize a primitive voucher signature"}
          ] do
        verify = fn _, _ -> {:ok, state(%{deposit: 1_000, opening_commitment: commitment})} end

        assert {:error, %Errors{detail: ^detail}} =
                 Actions.dispatch(open_payload(50), Keyword.put(opts, :verify_open, verify))

        assert :not_found = Store.get(store, @channel_id)
      end
    end

    test "primitive vouchers and signer closes use the opening commitment", %{opts: opts, store: store} do
      assert {:ok, _} = Actions.dispatch(open_payload(50), opts)

      {:ok, channel} =
        Store.update(store, @channel_id, fn stored -> {:ok, %{stored | opening_commitment: <<1::256>>}} end)

      for payload <- [voucher_payload(80), close_payload(50)],
          verify <- [:default, :already_verified] do
        assert {:error, %Errors{detail: "opening commitment does not authorize a primitive voucher signature"}} =
                 Actions.dispatch(payload, Keyword.put(opts, :verify_signature, verify))

        assert {:ok, ^channel} = Store.get(store, @channel_id)
      end
    end

    test "a distinct payer close requires a successful zero latest commitment read", %{opts: opts, store: store} do
      payer = SessionSigning.other_signer_address()
      opts = Keyword.put(opts, :payer, payer)
      assert {:ok, _} = Actions.dispatch(open_payload(50), opts)
      assert {:ok, channel} = Store.get(store, @channel_id)

      payload = %{
        close_payload(50)
        | "closeSignature" => SessionSigning.sign_close_authorization_as_other(@channel_id, 50, @tip1034_escrow, 42_431)
      }

      for {configured, detail} <- [
            {opts, "could not verify payer account commitment"},
            {payer_commitment_rpc(opts, payer, :error), "could not verify payer account commitment"}
          ] do
        assert {:error, %Errors{detail: ^detail}} = Actions.dispatch(payload, configured)
        assert {:ok, ^channel} = Store.get(store, @channel_id)
      end

      configured = payer_commitment_rpc(opts, payer, {:ok, <<1::256>>})
      assert {:error, %Errors{detail: "invalid close authorization signature"}} = Actions.dispatch(payload, configured)
      assert {:ok, ^channel} = Store.get(store, @channel_id)
    end
  end

  describe "open" do
    test "rejects a second open of the same channel", %{opts: opts} do
      assert {:ok, _receipt} = Actions.dispatch(open_payload(50), opts)

      assert {:error, %Errors{} = error} = Actions.dispatch(open_payload(60), opts)
      assert error.status == 402
      assert error.detail =~ "already exists"
    end

    test "rejects an open whose voucher exceeds the deposit", %{opts: opts} do
      assert {:error, %Errors{} = error} = Actions.dispatch(open_payload(2_000), opts)
      assert String.contains?(error.type, "amount-exceeds-deposit")
    end

    test "rejects an open that does not cover the request amount", %{opts: opts} do
      opts = Keyword.put(opts, :request_amount, 200)

      assert {:error, %Errors{} = error} = Actions.dispatch(open_payload(50), opts)
      assert String.contains?(error.type, "verification-failed")
      assert error.detail =~ "less than request amount"
    end
  end

  describe "voucher" do
    test "rejects a voucher against an unknown or closed channel", %{opts: opts} do
      assert {:error, %Errors{} = error} = Actions.dispatch(voucher_payload(50), opts)
      assert error.status == 410
      assert String.contains?(error.type, "channel-not-found")

      assert {:ok, _} = Actions.dispatch(open_payload(50), opts)
      assert {:ok, _} = Actions.dispatch(close_payload(10), opts)

      assert {:error, %Errors{} = closed} = Actions.dispatch(voucher_payload(80), opts)
      assert closed.status == 410
      assert String.contains?(closed.type, "channel-finalized")
    end

    test "rejects a non-monotonic or too-small voucher delta", %{opts: opts} do
      assert {:ok, _} = Actions.dispatch(open_payload(50), Keyword.put(opts, :min_voucher_delta, 20))

      assert {:error, %Errors{} = small} =
               Actions.dispatch(voucher_payload(55), Keyword.put(opts, :min_voucher_delta, 20))

      assert String.contains?(small.type, "delta-too-small")

      assert {:error, %Errors{} = rewind} = Actions.dispatch(voucher_payload(40), opts)
      assert String.contains?(rewind.type, "invalid-payload")
      assert rewind.detail =~ "monotonic"

      assert {:error, %Errors{} = over} = Actions.dispatch(voucher_payload(2_000), opts)
      assert String.contains?(over.type, "amount-exceeds-deposit")
    end

    test "rejects an equal cumulative voucher even with a zero minimum delta", %{opts: opts, store: store} do
      assert {:ok, _} = Actions.dispatch(open_payload(50), opts)
      assert {:ok, before} = Store.get(store, @channel_id)

      for minimum <- [0, "0", 1, 20] do
        assert {:error, %Errors{} = error} =
                 Actions.dispatch(voucher_payload(50), Keyword.put(opts, :min_voucher_delta, minimum))

        assert error.type == "https://paymentauth.org/problems/session/delta-too-small"
        assert error.status == 402
        assert {:ok, ^before} = Store.get(store, @channel_id)
      end
    end

    test "concurrent identical vouchers have exactly one winner", %{opts: opts, store: store} do
      assert {:ok, _} = Actions.dispatch(open_payload(100), opts)
      opts = Keyword.put(opts, :min_voucher_delta, 0)
      payload = voucher_payload(200)

      results = concurrent_vouchers([payload, payload], opts, store)
      assert [{:ok, receipt}] = Enum.filter(results, &match?({:ok, _}, &1))
      assert [{:error, %Errors{} = error}] = Enum.filter(results, &match?({:error, _}, &1))
      assert error.type == "https://paymentauth.org/problems/session/delta-too-small"
      assert receipt.extensions["spent"] == "20"
      assert {:ok, channel} = Store.get(store, @channel_id)
      assert channel.cumulative_amount == 200
      assert channel.spent == 20
      assert channel.units == 2
      assert channel.deposit == 1_000
    end

    test "concurrent increasing vouchers check the minimum delta atomically", %{opts: opts, store: store} do
      assert {:ok, _} = Actions.dispatch(open_payload(100), opts)
      opts = Keyword.put(opts, :min_voucher_delta, 100)

      assert [{:ok, receipt}, {:error, %Errors{} = error}] =
               concurrent_vouchers([voucher_payload(200), voucher_payload(250)], opts, store)

      assert error.type == "https://paymentauth.org/problems/session/delta-too-small"
      assert receipt.extensions["acceptedCumulative"] == "200"
      assert {:ok, channel} = Store.get(store, @channel_id)
      assert channel.cumulative_amount == 200
      assert channel.spent == 20
      assert channel.units == 2
      assert channel.deposit == 1_000
    end
  end

  describe "live channel state" do
    test "a voucher fails closed without a channel-state verifier", %{opts: opts, store: store} do
      assert {:ok, _} = Actions.dispatch(open_payload(50), opts)

      for verifier <- [nil, :other, fn _channel -> :ok end] do
        assert {:error, %Errors{} = error} =
                 Actions.dispatch(voucher_payload(80), Keyword.put(opts, :verify_channel_state, verifier))

        assert String.contains?(error.type, "verification-failed")
        assert error.detail =~ "verify_channel_state"
      end

      assert {:ok, %Channel{cumulative_amount: 50}} = Store.get(store, @channel_id)
    end

    test "a voucher is rejected when the channel-state read fails", %{opts: opts, store: store} do
      assert {:ok, _} = Actions.dispatch(open_payload(50), opts)
      rpc_down = Errors.new(:verification_failed, "escrow read failed")

      assert {:error, ^rpc_down} =
               Actions.dispatch(
                 voucher_payload(80),
                 Keyword.put(opts, :verify_channel_state, fn _, _ -> {:error, rpc_down} end)
               )

      for malformed <- [
            {:ok, %{deposit: 1_000}},
            {:ok, state(%{deposit: 1_000, settled: 2_000})},
            {:timeout, "escrow-rpc-5e1d"}
          ] do
        assert_internal_failure(malformed, fn ->
          Actions.dispatch(voucher_payload(80), Keyword.put(opts, :verify_channel_state, fn _, _ -> malformed end))
        end)
      end

      assert {:ok, %Channel{cumulative_amount: 50, close_requested: false}} = Store.get(store, @channel_id)
    end

    test "a channel removed during the state read is not recreated", %{opts: opts, store: store} do
      assert {:ok, _} = Actions.dispatch(open_payload(50), opts)

      removing = fn channel, _opts ->
        :ok = Store.delete(store, channel.channel_id)
        SessionChainState.mirror(channel, [])
      end

      assert {:error, %Errors{detail: "channel not found"}} =
               Actions.dispatch(voucher_payload(80), Keyword.put(opts, :verify_channel_state, removing))

      assert :not_found = Store.get(store, @channel_id)
    end

    test "every voucher re-reads the channel state", %{opts: opts} do
      assert {:ok, _} = Actions.dispatch(open_payload(50), opts)
      test_pid = self()

      opts =
        Keyword.put(opts, :verify_channel_state, fn channel, _opts ->
          send(test_pid, {:read, channel.cumulative_amount})
          SessionChainState.mirror(channel, [])
        end)

      assert {:ok, _} = Actions.dispatch(voucher_payload(80), opts)
      assert {:ok, _} = Actions.dispatch(voucher_payload(120), opts)
      assert_received {:read, 50}
      assert_received {:read, 80}
    end

    test "a pending on-chain close rejects the voucher and marks the channel", %{opts: opts, store: store} do
      assert {:ok, _} = Actions.dispatch(open_payload(50), opts)

      requested =
        Keyword.put(opts, :verify_channel_state, fn _, _ -> {:ok, state(%{deposit: 1_000, close_requested: true})} end)

      assert {:error, %Errors{status: 410, detail: "channel has a pending close request"}} =
               Actions.dispatch(voucher_payload(80), requested)

      assert {:ok, %Channel{close_requested: true, cumulative_amount: 50, status: :active}} =
               Store.get(store, @channel_id)

      no_read = Keyword.put(opts, :verify_channel_state, fn _, _ -> flunk("channel state read again") end)

      assert {:error, %Errors{detail: "channel has a pending close request"}} =
               Actions.dispatch(voucher_payload(80), no_read)

      assert {:error, %Errors{detail: "channel has a pending close request"}} =
               Actions.dispatch(
                 top_up_payload(100),
                 Keyword.put(no_read, :verify_top_up, fn _, _, _ -> flunk("top-up verified") end)
               )

      assert {:error, :channel_close_requested} =
               Store.update(store, @channel_id, &Channel.apply_spend(&1, 10))
    end

    test "a marked channel still settles its accepted voucher through close", %{opts: opts, store: store} do
      assert {:ok, _} = Actions.dispatch(open_payload(50), opts)

      requested =
        Keyword.put(opts, :verify_channel_state, fn _, _ -> {:ok, state(%{deposit: 1_000, close_requested: true})} end)

      assert {:error, %Errors{}} = Actions.dispatch(voucher_payload(80), requested)

      assert {:error, %Errors{detail: "channel has a pending close request"}} = Actions.dispatch(close_payload(80), opts)
      assert {:ok, receipt} = Actions.dispatch(close_payload(50), opts)
      assert receipt.extensions["txHash"] == @close_tx_hash
      assert {:ok, %Channel{status: :closed, cumulative_amount: 50}} = Store.get(store, @channel_id)
    end

    test "a finalized channel rejects the voucher and marks the channel", %{opts: opts, store: store} do
      assert {:ok, _} = Actions.dispatch(open_payload(50), opts)

      finalized =
        Keyword.put(opts, :verify_channel_state, fn _, _ -> {:ok, state(%{deposit: 1_000, finalized: true})} end)

      assert {:error, %Errors{status: 410, detail: "channel is finalized on-chain"}} =
               Actions.dispatch(voucher_payload(80), finalized)

      assert {:ok, %Channel{close_requested: true}} = Store.get(store, @channel_id)
    end

    test "a withdrawn or short deposit rejects the voucher", %{opts: opts, store: store} do
      assert {:ok, _} = Actions.dispatch(open_payload(50), opts)

      assert {:error, %Errors{detail: "channel not funded on-chain"} = unfunded} =
               Actions.dispatch(
                 voucher_payload(80),
                 Keyword.put(opts, :verify_channel_state, fn _, _ -> {:ok, state(%{deposit: 0})} end)
               )

      assert String.contains?(unfunded.type, "channel-not-found")

      assert {:error, %Errors{detail: "on-chain deposit is below the accepted cumulative amount"} = short} =
               Actions.dispatch(
                 voucher_payload(80),
                 Keyword.put(opts, :verify_channel_state, fn _, _ -> {:ok, state(%{deposit: 40})} end)
               )

      assert String.contains?(short.type, "insufficient-balance")

      assert {:error, %Errors{type: type}} =
               Actions.dispatch(
                 voucher_payload(80),
                 Keyword.put(opts, :verify_channel_state, fn _, _ -> {:ok, state(%{deposit: 60})} end)
               )

      assert String.contains?(type, "amount-exceeds-deposit")
      assert {:ok, %Channel{cumulative_amount: 50, close_requested: false, deposit: 60}} = Store.get(store, @channel_id)
    end

    test "a voucher must add credit above the on-chain settled amount", %{opts: opts, store: store} do
      assert {:ok, _} = Actions.dispatch(open_payload(50), opts)
      settled = Keyword.put(opts, :verify_channel_state, fn _, _ -> {:ok, state(%{deposit: 1_000, settled: 150})} end)

      assert {:error, %Errors{detail: "voucher cumulativeAmount is below on-chain settled amount"}} =
               Actions.dispatch(voucher_payload(120), settled)

      assert {:error, %Errors{type: "https://paymentauth.org/problems/session/delta-too-small"}} =
               Actions.dispatch(voucher_payload(150), Keyword.merge(settled, min_voucher_delta: 0, request_amount: 0))

      assert {:ok, %Channel{settled: 150, spent: 150, cumulative_amount: 150}} = Store.get(store, @channel_id)
      assert {:ok, receipt} = Actions.dispatch(voucher_payload(200), settled)
      assert receipt.extensions["acceptedCumulative"] == "200"
    end

    test "verify_channel_state/2 reads through the session intent", %{store: store, opts: opts} do
      assert {:ok, _} = Actions.dispatch(open_payload(50), opts)

      session = fn verifier ->
        {:ok, session} =
          Session.new(
            amount: "1",
            currency: @token,
            recipient: @recipient,
            method_details: %{
              "session_store" => store,
              "verify_channel_state" => verifier,
              "chainId" => 42_431,
              "escrowContract" => @tip1034_escrow
            }
          )

        session
      end

      assert {:ok, %Channel{channel_id: @channel_id}} =
               Actions.verify_channel_state(
                 "0x" <> String.upcase(String.slice(@channel_id, 2..-1//1)),
                 session.(&SessionChainState.mirror/2)
               )

      assert {:error, %Errors{detail: "invalid session channelId"}} =
               Actions.verify_channel_state("0xdead", session.(&SessionChainState.mirror/2))

      assert {:error, %Errors{detail: "channel has a pending close request"}} =
               Actions.verify_channel_state(
                 @channel_id,
                 session.(fn _, _ -> {:ok, state(%{deposit: 1_000, close_requested: true})} end)
               )

      assert {:error, %Errors{detail: "channel has a pending close request"}} =
               Actions.verify_channel_state(@channel_id, session.(&SessionChainState.mirror/2))
    end
  end

  describe "topUp" do
    test "rejects a top-up of a missing channel", %{opts: opts} do
      assert {:error, %Errors{} = error} = Actions.dispatch(top_up_payload(10), opts)
      assert String.contains?(error.type, "channel-not-found")
    end

    test "rejects a zero additional deposit", %{opts: opts} do
      assert {:ok, _} = Actions.dispatch(open_payload(50), opts)
      opts = Keyword.put(opts, :verify_top_up, fn _payload, _channel, _opts -> flunk("verifier called") end)
      assert {:error, %Errors{detail: detail}} = Actions.dispatch(top_up_payload(0), opts)
      assert detail =~ "additional_deposit"
    end

    test "fails closed without a funding verifier and leaves the deposit unchanged", %{opts: opts, store: store} do
      assert {:ok, _} = Actions.dispatch(open_payload(50), opts)

      assert {:error, %Errors{} = error} = Actions.dispatch(top_up_payload(1_000_000), opts)
      assert String.contains?(error.type, "verification-failed")
      assert error.detail =~ "verify_top_up"

      assert {:ok, channel} = Store.get(store, @channel_id)
      assert channel.deposit == 1_000
    end

    test "sets the deposit to the verified total, not the claimed increment", %{opts: opts, store: store} do
      assert {:ok, _} = Actions.dispatch(open_payload(50), opts)
      test_pid = self()

      verifier = fn payload, channel, _opts ->
        send(test_pid, {:verified, payload.additional_deposit, channel.deposit})
        {:ok, state(%{deposit: 1_200})}
      end

      assert {:ok, _} = Actions.dispatch(top_up_payload(1_000_000), Keyword.put(opts, :verify_top_up, verifier))
      assert_received {:verified, 1_000_000, 1_000}

      assert {:ok, channel} = Store.get(store, @channel_id)
      assert channel.deposit == 1_200
    end

    test "rejects a verified deposit that did not increase", %{opts: opts, store: store} do
      assert {:ok, _} = Actions.dispatch(open_payload(50), opts)
      opts = Keyword.put(opts, :verify_top_up, fn _payload, _channel, _opts -> {:ok, state(%{deposit: 1_000})} end)

      assert {:error, %Errors{detail: detail}} = Actions.dispatch(top_up_payload(400), opts)
      assert detail =~ "did not increase"
      assert {:ok, %Channel{deposit: 1_000}} = Store.get(store, @channel_id)
    end

    test "propagates verifier errors and rejects malformed verifier results", %{opts: opts, store: store} do
      assert {:ok, _} = Actions.dispatch(open_payload(50), opts)
      reverted = Errors.new(:verification_failed, "topUp transaction reverted")

      assert {:error, ^reverted} =
               Actions.dispatch(
                 top_up_payload(400),
                 Keyword.put(opts, :verify_top_up, fn _payload, _channel, _opts -> {:error, reverted} end)
               )

      for result <- [
            :ok,
            {:ok, 1_400},
            {:ok, state(%{deposit: "1400"})},
            {:ok, state(%{deposit: -1})},
            {:error, {:rpc_down, "archive-node-b812"}}
          ] do
        assert_internal_failure(result, fn ->
          Actions.dispatch(
            top_up_payload(400),
            Keyword.put(opts, :verify_top_up, fn _payload, _channel, _opts -> result end)
          )
        end)
      end

      assert {:ok, %Channel{deposit: 1_000}} = Store.get(store, @channel_id)
    end

    test "re-checks channel state after verification", %{opts: opts, store: store} do
      assert {:ok, _} = Actions.dispatch(open_payload(50), opts)

      closing = fn _payload, channel, _opts ->
        {:ok, _} = Store.update(store, channel.channel_id, fn %Channel{} = current -> Channel.close(current) end)
        {:ok, state(%{deposit: 2_000})}
      end

      assert {:error, %Errors{status: 410}} =
               Actions.dispatch(top_up_payload(400), Keyword.put(opts, :verify_top_up, closing))

      assert :ok = Store.delete(store, @channel_id)
      assert {:ok, _} = Actions.dispatch(open_payload(50), opts)

      deleting = fn _payload, channel, _opts ->
        :ok = Store.delete(store, channel.channel_id)
        {:ok, state(%{deposit: 2_000})}
      end

      assert {:error, %Errors{} = error} =
               Actions.dispatch(top_up_payload(400), Keyword.put(opts, :verify_top_up, deleting))

      assert String.contains?(error.type, "channel-not-found")
    end

    test "surfaces a store read failure before verification", %{opts: opts} do
      opts =
        opts
        |> Keyword.put(:store, __MODULE__.FailingStore)
        |> Keyword.put(:verify_top_up, fn _payload, _channel, _opts -> flunk("verifier called") end)

      assert {:error, %Errors{} = error} = Actions.dispatch(top_up_payload(400), opts)
      InternalPaymentError.assert_error(error)
      refute error.detail =~ "unavailable"
      refute error.detail =~ inspect(:unavailable)
    end

    test "verify/2 reads the funding verifier from server-only method details", %{store: store} do
      {:ok, session} =
        Session.new(
          amount: "10",
          currency: @token,
          recipient: @recipient,
          suggested_deposit: "1000",
          method_details: %{
            "session_store" => store,
            "verify_open" => funded(1_000),
            "payer" => @payer,
            "token" => @token,
            "escrowContract" => @tip1034_escrow,
            "chainId" => 42_431,
            "authorizedSigner" => @signer,
            "verify_top_up" => fn _payload, _channel, _opts -> {:ok, state(%{deposit: 1_500})} end
          }
        )

      assert {:ok, _} = Actions.verify(open_payload(50), session)
      assert {:ok, _} = Actions.verify(top_up_payload(500), session)
      assert {:ok, %Channel{deposit: 1_500}} = Store.get(store, @channel_id)
    end
  end

  describe "close authorization" do
    test "rejects a close without closeSignature before settlement", %{opts: opts, store: store} do
      assert {:ok, _} = Actions.dispatch(open_payload(50), opts)
      opts = Keyword.put(opts, :settle_close, fn _, _, _ -> flunk("settlement called") end)

      assert {:error, %Errors{detail: "invalid session credential close_signature"} = error} =
               Actions.dispatch(Map.delete(close_payload(50), "closeSignature"), opts)

      assert String.contains?(error.type, "invalid-payload")
      assert {:ok, %Channel{status: :active, closing: false}} = Store.get(store, @channel_id)
    end

    test "rejects a voucher signature presented as the close authorization", %{opts: opts, store: store} do
      assert {:ok, _} = Actions.dispatch(open_payload(50), opts)
      opts = Keyword.put(opts, :settle_close, fn _, _, _ -> flunk("settlement called") end)
      payload = Map.put(close_payload(50), "closeSignature", sign(@channel_id, 50))

      assert {:error, %Errors{detail: "invalid close authorization signature"} = error} =
               Actions.dispatch(payload, opts)

      assert String.contains?(error.type, "invalid-signature")
      assert {:ok, %Channel{status: :active, closing: false}} = Store.get(store, @channel_id)
    end

    test "rejects a close authorization for a different amount", %{opts: opts} do
      assert {:ok, _} = Actions.dispatch(open_payload(50), opts)

      payload =
        Map.put(
          close_payload(50),
          "closeSignature",
          SessionSigning.sign_close_authorization(@channel_id, 60, @tip1034_escrow, 42_431)
        )

      assert {:error, %Errors{detail: "invalid close authorization signature"}} = Actions.dispatch(payload, opts)
    end

    test "rejects a close authorization from a key that is neither payer nor signer", %{opts: opts, store: store} do
      assert {:ok, _} = Actions.dispatch(open_payload(50), opts)

      payload =
        Map.put(
          close_payload(50),
          "closeSignature",
          SessionSigning.sign_close_authorization_as_other(@channel_id, 50, @tip1034_escrow, 42_431)
        )

      assert {:error, %Errors{detail: "invalid close authorization signature"}} = Actions.dispatch(payload, opts)
      assert {:ok, %Channel{status: :active}} = Store.get(store, @channel_id)
    end

    test "accepts a close authorization from the channel signer", %{opts: opts, store: store} do
      assert {:ok, _} = Actions.dispatch(open_payload(50), opts)
      assert {:ok, receipt} = Actions.dispatch(close_payload(50), opts)
      assert receipt.extensions["action"] == "close"
      assert {:ok, %Channel{status: :closed}} = Store.get(store, @channel_id)
    end

    test "accepts a close authorization from the channel payer with a zero latest commitment", %{opts: opts, store: store} do
      payer = SessionSigning.other_signer_address()
      opts = opts |> Keyword.put(:payer, payer) |> payer_commitment_rpc(payer, {:ok, <<0::256>>})
      assert {:ok, _} = Actions.dispatch(open_payload(50), opts)

      payload =
        Map.put(
          close_payload(50),
          "closeSignature",
          SessionSigning.sign_close_authorization_as_other(@channel_id, 50, @tip1034_escrow, 42_431)
        )

      assert {:ok, _receipt} = Actions.dispatch(payload, opts)
      assert {:ok, %Channel{status: :closed}} = Store.get(store, @channel_id)
    end

    test "also requires the close authorization on caller-settled closes", %{opts: opts, store: store} do
      assert {:ok, _} = Actions.dispatch(open_payload(50), opts)
      opts = Keyword.put(opts, :settle_close, :caller)
      payload = Map.put(close_payload(50), "closeSignature", sign(@channel_id, 50))

      assert {:error, %Errors{detail: "invalid close authorization signature"}} = Actions.dispatch(payload, opts)
      assert {:ok, %Channel{status: :active}} = Store.get(store, @channel_id)
    end

    test "fails closed when a parsed close carries no close authorization", %{opts: opts} do
      assert {:ok, _} = Actions.dispatch(open_payload(50), opts)
      {:ok, payload} = Payload.parse(close_payload(50))

      assert {:error, %Errors{detail: "close requires a close authorization signature (closeSignature)"}} =
               Actions.handle(%{payload | close_signature: nil}, opts)
    end
  end

  describe "close" do
    test "rejects a close voucher below spent or above deposit", %{opts: opts} do
      assert {:ok, _} = Actions.dispatch(open_payload(50), opts)

      assert {:error, %Errors{} = below} = Actions.dispatch(close_payload(5), opts)
      assert String.contains?(below.type, "verification-failed")
      assert below.detail == "close voucher amount is below spent"

      assert {:error, %Errors{} = above} = Actions.dispatch(close_payload(2_000), opts)
      assert String.contains?(above.type, "amount-exceeds-deposit")
    end

    test "checks the settled bound before the spent bound and never reports spent", %{opts: opts, store: store} do
      assert {:ok, _} = Actions.dispatch(open_payload(50), opts)
      {:ok, channel} = Store.get(store, @channel_id)
      assert :ok = Store.put(store, %{channel | settled: 30, spent: 47})

      assert {:error, %Errors{} = below_settled} = Actions.dispatch(close_payload(20), opts)
      assert String.contains?(below_settled.type, "verification-failed")
      assert below_settled.detail == "close voucher amount is below settled"

      assert {:error, %Errors{} = below_spent} = Actions.dispatch(close_payload(35), opts)
      assert String.contains?(below_spent.type, "verification-failed")
      assert below_spent.detail == "close voucher amount is below spent"
      refute below_spent.detail =~ "47"

      assert {:ok, %Channel{status: :active, settled: 30, spent: 47}} = Store.get(store, @channel_id)
    end

    test "a close at exactly settled below spent gets the opaque below-spent detail", %{opts: opts, store: store} do
      assert {:ok, _} = Actions.dispatch(open_payload(50), opts)
      {:ok, channel} = Store.get(store, @channel_id)
      assert :ok = Store.put(store, %{channel | settled: 30, spent: 47})

      assert {:error, %Errors{} = error} = Actions.dispatch(close_payload(30), opts)
      assert String.contains?(error.type, "verification-failed")
      assert error.detail == "close voucher amount is below spent"
      refute error.detail =~ "47"
      assert {:ok, %Channel{status: :active}} = Store.get(store, @channel_id)
    end

    test "a close at exactly the settled amount stays cooperative", %{opts: opts, store: store} do
      assert {:ok, _} = Actions.dispatch(open_payload(50), opts)
      {:ok, channel} = Store.get(store, @channel_id)
      assert :ok = Store.put(store, %{channel | settled: 30, spent: 30})

      assert {:ok, _receipt} = Actions.dispatch(close_payload(30), opts)
      assert {:ok, %Channel{status: :closed}} = Store.get(store, @channel_id)
    end

    test "fails closed without a settlement callback and leaves the channel active", %{opts: opts, store: store} do
      assert {:ok, _} = Actions.dispatch(open_payload(50), opts)

      for settle <- [nil, :other, fn _payload, _opts -> {:ok, %{tx_hash: @close_tx_hash}} end] do
        assert {:error, %Errors{} = error} = Actions.dispatch(close_payload(50), Keyword.put(opts, :settle_close, settle))
        assert String.contains?(error.type, "verification-failed")
        assert error.detail =~ "settle_close"
      end

      assert {:ok, %Channel{status: :active}} = Store.get(store, @channel_id)
    end

    test "a definitive settlement failure releases the close reservation", %{opts: opts, store: store} do
      assert {:ok, _} = Actions.dispatch(open_payload(50), opts)
      reverted = Errors.new(:verification_failed, "close transaction reverted")

      assert {:error, ^reverted} =
               Actions.dispatch(close_payload(50), Keyword.put(opts, :settle_close, fn _, _, _ -> {:error, reverted} end))

      assert {:ok, %Channel{status: :active, closing: false, cumulative_amount: 50}} = Store.get(store, @channel_id)
      assert {:ok, _} = Actions.dispatch(voucher_payload(80), opts)
    end

    test "an unrecognized settlement result keeps the channel reserved", %{opts: opts, store: store} do
      assert {:ok, _} = Actions.dispatch(open_payload(50), opts)

      for result <- [
            :ok,
            {:ok, %{}},
            {:ok, %{tx_hash: "0xdead"}},
            {:ok, %{tx_hash: "0x" <> String.duplicate("zz", 32)}},
            {:ok, %{tx_hash: String.duplicate("ab", 32)}},
            {:error, {:timeout, "settler-queue-3d4f"}}
          ] do
        log =
          assert_internal_failure(result, fn ->
            Actions.dispatch(close_payload(50), Keyword.put(opts, :settle_close, fn _, _, _ -> result end))
          end)

        assert log =~ "channel left pending close"
        assert {:ok, %Channel{status: :active, closing: true}} = Store.get(store, @channel_id)

        assert {:error, %Errors{} = voucher} = Actions.dispatch(voucher_payload(80), opts)
        assert String.contains?(voucher.type, "channel-finalized")
        assert voucher.detail == "channel is closing"

        assert {:error, %Errors{detail: "channel is closing"}} =
                 Actions.dispatch(close_payload(50), Keyword.put(opts, :settle_close, :caller))

        {:ok, _} = Store.update(store, @channel_id, &{:ok, Channel.clear_closing(&1)})
      end
    end

    test "reserves the channel while settlement is in flight", %{opts: opts, store: store} do
      assert {:ok, _} = Actions.dispatch(open_payload(50), opts)
      test_pid = self()

      settle = fn _payload, _channel, _opts ->
        send(test_pid, {:settling, self()})

        receive do
          :settled -> {:ok, %{tx_hash: @close_tx_hash}}
        end
      end

      close = Task.async(fn -> Actions.dispatch(close_payload(50), Keyword.put(opts, :settle_close, settle)) end)
      assert_receive {:settling, settler}

      assert {:error, %Errors{detail: "channel is closing"}} = Actions.dispatch(voucher_payload(80), opts)

      competing = Keyword.put(opts, :settle_close, fn _, _, _ -> flunk("second settlement submitted") end)
      assert {:error, %Errors{detail: "channel is closing"}} = Actions.dispatch(close_payload(50), competing)

      caller_managed = Keyword.put(opts, :settle_close, :caller)
      assert {:error, %Errors{detail: "channel is closing"}} = Actions.dispatch(close_payload(50), caller_managed)

      assert {:error, %Errors{detail: "channel is closing"}} =
               Actions.dispatch(
                 top_up_payload(400),
                 Keyword.put(opts, :verify_top_up, fn _, _, _ -> flunk("verifier called") end)
               )

      assert {:ok, %Channel{spent: spent}} = Store.get(store, @channel_id)
      send(settler, :settled)

      assert {:ok, receipt} = Task.await(close)
      assert receipt.reference == @channel_id
      assert receipt.extensions["txHash"] == @close_tx_hash

      assert {:ok, %Channel{status: :closed, closing: false, spent: ^spent, cumulative_amount: 50}} =
               Store.get(store, @channel_id)
    end

    test "settles with the validated close and records the canonical transaction hash", %{opts: opts, store: store} do
      assert {:ok, _} = Actions.dispatch(open_payload(50), opts)
      test_pid = self()

      settle = fn payload, channel, _opts ->
        send(test_pid, {:settle, payload, channel})
        {:ok, %{tx_hash: @close_tx_hash |> String.upcase() |> String.replace_prefix("0X", "0x")}}
      end

      assert {:ok, receipt} = Actions.dispatch(close_payload(80), Keyword.put(opts, :settle_close, settle))
      assert receipt.reference == @channel_id
      assert receipt.extensions["txHash"] == @close_tx_hash
      assert receipt.extensions["acceptedCumulative"] == "80"

      signature = sign(@channel_id, 80)

      assert_received {:settle, %Payload{action: :close, cumulative_amount: 80, signature: ^signature},
                       %Channel{status: :closed, cumulative_amount: 80}}

      assert {:ok, %Channel{status: :closed, proof: proof}} = Store.get(store, @channel_id)
      assert %{amount: 80, signature: ^signature, tx_hash: @close_tx_hash} = proof
    end

    test "closes a channel persisted by a release without the closing field", %{opts: opts, store: store} do
      assert {:ok, _} = Actions.dispatch(open_payload(50), opts)
      {:ok, stored} = Store.get(store, @channel_id)
      legacy = Map.delete(stored, :closing)
      assert :ok = Store.put(store, legacy)

      settle = fn _payload, _channel, _opts -> {:ok, %{tx_hash: @close_tx_hash}} end

      assert {:ok, receipt} = Actions.dispatch(close_payload(80), Keyword.put(opts, :settle_close, settle))
      assert receipt.reference == @channel_id
      assert receipt.extensions["txHash"] == @close_tx_hash
      assert {:ok, %Channel{status: :closed, closing: false}} = Store.get(store, @channel_id)
    end

    test "rejects an invalid close before calling the settlement callback", %{opts: opts} do
      opts = Keyword.put(opts, :settle_close, fn _, _, _ -> flunk("settlement called") end)

      assert {:error, %Errors{status: 410}} = Actions.dispatch(close_payload(50), opts)
      assert {:ok, _} = Actions.dispatch(open_payload(50), opts)
      assert {:error, %Errors{} = below} = Actions.dispatch(close_payload(5), opts)
      assert below.detail =~ "spent"
    end
  end

  describe "signature verification" do
    test "skips EIP-712 when the caller already verified the signature", %{opts: opts} do
      payload = 50 |> open_payload() |> Map.put("signature", "0x" <> String.duplicate("ab", 65))
      assert {:ok, receipt} = Actions.dispatch(payload, Keyword.put(opts, :verify_signature, :already_verified))
      assert receipt.extensions["action"] == "open"
    end

    test "accepts the mpp-rs TIP-1034 voucher vector and rejects a tampered one", %{opts: opts} do
      signed_opts =
        opts
        |> Keyword.put(:verify_open, funded(@tip1034_amount))
        |> Keyword.put(:escrow_contract, @tip1034_escrow)
        |> Keyword.put(:chain_id, 42_431)
        |> Keyword.put(:authorized_signer, @signer)
        |> Keyword.put(:request_amount, 0)

      payload = tip1034_payload(:open, @tip1034_amount, @tip1034_signature)
      assert {:ok, _receipt} = Actions.dispatch(payload, signed_opts)

      tampered = tip1034_payload(:voucher, @tip1034_amount + 1, @tip1034_signature)
      assert {:error, %Errors{} = error} = Actions.dispatch(tampered, signed_opts)
      assert String.contains?(error.type, "invalid-signature")

      assert {:error, %Errors{} = malformed} =
               Actions.dispatch(tip1034_payload(:voucher, @tip1034_amount, "0x01"), signed_opts)

      assert String.contains?(malformed.type, "invalid-signature")

      fresh_channel = "0x" <> String.duplicate("cd", 32)

      open_with_payload_signer = %{
        "action" => "open",
        "type" => "transaction",
        "channelId" => fresh_channel,
        "transaction" => @transaction,
        "cumulativeAmount" => Integer.to_string(@tip1034_amount),
        "signature" => SessionSigning.sign_voucher(fresh_channel, @tip1034_amount, @tip1034_escrow, 42_431),
        "authorizedSigner" => @signer
      }

      # A top-level authorizedSigner never selects the verification key.
      assert {:error, %Errors{} = mismatch} =
               Actions.dispatch(open_with_payload_signer, Keyword.delete(signed_opts, :authorized_signer))

      assert String.contains?(mismatch.type, "signer-mismatch")
    end

    test "fails closed when a signature is presented without a complete EIP-712 domain", %{opts: opts} do
      payload = Map.put(open_payload(100), "signature", @signature)

      for missing <- [:escrow_contract, :chain_id] do
        domain_opts =
          opts
          |> Keyword.put(:escrow_contract, @tip1034_escrow)
          |> Keyword.put(:chain_id, 42_431)
          |> Keyword.put(:authorized_signer, @signer)
          |> Keyword.delete(missing)

        assert {:error, %Errors{} = error} = Actions.dispatch(payload, domain_opts)
        assert String.contains?(error.type, "invalid-signature")
        assert error.detail =~ "must all be configured"
      end
    end
  end

  describe "channel signer binding" do
    test "the other test key verifies when the server authorizes it", %{opts: opts} do
      opts = Keyword.put(opts, :authorized_signer, SessionSigning.other_signer_address())
      payload = Map.put(open_payload(50), "signature", other_voucher("open", @channel_id, 50)["signature"])
      assert {:ok, _} = Actions.dispatch(payload, opts)
    end

    test "open rejects a credential-named signer that differs from the channel signer", %{opts: opts} do
      payload =
        50
        |> open_payload()
        |> Map.put("signature", other_voucher("open", @channel_id, 50)["signature"])
        |> Map.put("authorizedSigner", SessionSigning.other_signer_address())

      assert {:error, %Errors{} = error} = Actions.dispatch(payload, opts)
      assert String.contains?(error.type, "signer-mismatch")
    end

    test "voucher and close verify against the signer stored at open, not server config", %{opts: opts, store: store} do
      {channel_id, descriptor} = bound_descriptor(@signer)
      assert {:ok, _} = Actions.dispatch(descriptor_open(channel_id, descriptor, 50), opts)

      # A later server config naming another key does not re-key an open channel.
      rekeyed = Keyword.put(opts, :authorized_signer, SessionSigning.other_signer_address())
      assert {:error, %Errors{} = error} = Actions.dispatch(other_voucher("voucher", channel_id, 80), rekeyed)
      assert String.contains?(error.type, "invalid-signature")

      voucher = %{"action" => "voucher", "channelId" => channel_id, "cumulativeAmount" => "80"}
      assert {:ok, _} = Actions.dispatch(Map.put(voucher, "signature", sign(channel_id, 80)), rekeyed)

      assert {:error, %Errors{}} = Actions.dispatch(other_voucher("close", channel_id, 80), rekeyed)
      assert {:ok, channel} = Store.get(store, channel_id)
      assert channel.status == :active
    end

    test "voucher and close reject a descriptor naming a different signer", %{opts: opts, store: store} do
      assert {:ok, _} = Actions.dispatch(open_payload(50), opts)
      {_other_id, other_descriptor} = bound_descriptor(SessionSigning.other_signer_address())

      for action <- ["voucher", "close"] do
        payload = Map.put(other_voucher(action, @channel_id, 80), "descriptor", other_descriptor)
        assert {:error, %Errors{} = error} = Actions.dispatch(payload, opts)
        assert error.detail =~ "descriptor does not match channelId"
      end

      {channel_id, descriptor} = bound_descriptor(@signer, %{"salt" => "0x" <> String.duplicate("02", 32)})
      assert {:ok, _} = Actions.dispatch(descriptor_open(channel_id, descriptor, 50), opts)

      # Same channel-bound descriptor shape, but claiming a zero signer (payer) instead.
      assert {:error, %Errors{}} =
               Actions.dispatch(
                 Map.put(other_voucher("voucher", channel_id, 80), "descriptor", %{
                   descriptor
                   | "authorizedSigner" => @zero_address
                 }),
                 opts
               )

      assert {:ok, channel} = Store.get(store, channel_id)
      assert channel.cumulative_amount == 50
    end

    test "a voucher carrying the channel's own descriptor still verifies", %{opts: opts} do
      {channel_id, descriptor} = bound_descriptor(@signer)
      assert {:ok, _} = Actions.dispatch(descriptor_open(channel_id, descriptor, 50), opts)

      voucher = %{
        "action" => "voucher",
        "channelId" => channel_id,
        "cumulativeAmount" => "80",
        "signature" => sign(channel_id, 80),
        "descriptor" => descriptor
      }

      assert {:ok, _} = Actions.dispatch(voucher, opts)
    end

    test "open rejects a descriptor that does not hash to the channelId", %{opts: opts} do
      {_channel_id, descriptor} = bound_descriptor(SessionSigning.other_signer_address())
      payload = Map.put(other_voucher("open", @channel_id, 50), "descriptor", descriptor)
      payload = Map.merge(open_payload(50), payload)

      assert {:error, %Errors{} = error} = Actions.dispatch(payload, opts)
      assert error.detail =~ "descriptor does not match channelId"
    end

    test "open rejects a descriptor whose payee or token differs from server config", %{opts: opts} do
      for {key, value} <- [{"payee", @payer}, {"token", @payer}] do
        {channel_id, descriptor} = bound_descriptor(@signer, %{key => value})
        assert {:error, %Errors{} = error} = Actions.dispatch(descriptor_open(channel_id, descriptor, 50), opts)
        assert error.detail =~ "does not match server configuration"
      end
    end

    test "open rejects a descriptor when the escrow domain is not configured", %{opts: opts} do
      {channel_id, descriptor} = bound_descriptor(@signer)

      for missing <- [:escrow_contract, :chain_id] do
        payload = descriptor_open(channel_id, descriptor, 50)
        assert {:error, %Errors{} = error} = Actions.dispatch(payload, Keyword.delete(opts, missing))
        assert error.detail =~ "escrow_contract and chain_id must be configured"
      end
    end

    test "a zero descriptor signer delegates signing to the payer", %{opts: opts, store: store} do
      payer = SessionSigning.signer_address()
      opts = Keyword.drop(opts, [:payer, :authorized_signer])
      {channel_id, descriptor} = bound_descriptor(@zero_address, %{"payer" => payer})

      assert {:ok, _} = Actions.dispatch(descriptor_open(channel_id, descriptor, 50), opts)
      assert {:ok, channel} = Store.get(store, channel_id)
      assert channel.authorized_signer == payer
    end

    test "custom verifiers receive the channel's signer", %{opts: opts} do
      assert {:ok, _} = Actions.dispatch(open_payload(50), opts)
      test_pid = self()

      verify = fn _payload, verify_opts ->
        send(test_pid, {:signer, Keyword.fetch!(verify_opts, :authorized_signer)})
        :ok
      end

      opts =
        opts
        |> Keyword.put(:authorized_signer, SessionSigning.other_signer_address())
        |> Keyword.put(:verify_signature, verify)

      assert {:ok, _} = Actions.dispatch(voucher_payload(80), opts)
      assert_received {:signer, signer}
      assert signer == String.downcase(@signer)
    end
  end

  describe "payload errors" do
    test "maps an unknown action to invalid_payload" do
      assert {:error, %Errors{} = error} =
               Actions.dispatch(%{"action" => "bearer", "channelId" => @channel_id})

      assert String.contains?(error.type, "invalid-payload")
      assert error.detail =~ "action"

      assert {:error, %Errors{detail: detail}} = Actions.dispatch("open")
      assert detail =~ "payload"

      assert {:error, %Errors{detail: id_detail}} = Actions.dispatch(%{"action" => "open"})
      assert id_detail =~ "channelId"
    end

    test "maps remaining parse failures to invalid_payload" do
      assert {:error, %Errors{detail: detail}} = Actions.dispatch(Map.put(open_payload(10), "descriptor", "x"))
      assert detail =~ "descriptor"

      assert {:error, %Errors{detail: hex_detail}} = Actions.dispatch(Map.put(open_payload(10), "transaction", "zz"))
      assert hex_detail =~ "transaction"

      assert {:error, %Errors{detail: amount_detail}} =
               Actions.dispatch(Map.put(open_payload(10), "cumulativeAmount", "1.0"))

      assert amount_detail =~ "cumulative_amount"

      assert {:error, %Errors{detail: route_detail}} =
               Actions.dispatch(Map.put(open_payload(10), "settlementRoute", "x"))

      assert route_detail =~ "settlementRoute"

      bad_descriptor = %{
        "payer" => "0xdead",
        "payee" => @recipient,
        "operator" => "0x0000000000000000000000000000000000000000",
        "token" => @token,
        "salt" => "0x0000000000000000000000000000000000000000000000000000000000000001",
        "authorizedSigner" => @signer,
        "expiringNonceHash" => "0xaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
      }

      assert {:error, %Errors{detail: address_detail}} =
               Actions.dispatch(Map.put(open_payload(10), "descriptor", bad_descriptor))

      assert address_detail =~ "payer"

      assert {:error, %Errors{detail: type_detail}} =
               Actions.dispatch(Map.put(open_payload(10), "type", "hash"))

      assert type_detail =~ "transaction type"

      bad_hash = bad_descriptor |> Map.put("payer", @payer) |> Map.put("salt", "0x01")

      assert {:error, %Errors{detail: hash_detail}} =
               Actions.dispatch(Map.put(open_payload(10), "descriptor", bad_hash))

      assert hash_detail =~ "salt"
    end
  end

  describe "closed-channel and identity edges" do
    test "open/topUp/close reject a finalized channel", %{opts: opts} do
      assert {:ok, _} = Actions.dispatch(open_payload(50), opts)
      assert {:ok, _} = Actions.dispatch(close_payload(10), opts)

      assert {:error, %Errors{status: 410}} = Actions.dispatch(open_payload(60), opts)
      assert {:error, %Errors{status: 410}} = Actions.dispatch(top_up_payload(10), opts)
      assert {:error, %Errors{status: 410}} = Actions.dispatch(close_payload(20), opts)
    end

    test "close of a missing channel is 410 and close can raise the voucher ceiling", %{opts: opts} do
      assert {:error, %Errors{status: 410}} = Actions.dispatch(close_payload(10), opts)

      assert {:ok, _} = Actions.dispatch(open_payload(50), opts)
      assert {:ok, receipt} = Actions.dispatch(close_payload(80), opts)
      assert receipt.extensions["acceptedCumulative"] == "80"
    end

    test "close of an unactivated channel is an invalid transition", %{opts: opts, store: store} do
      channel =
        Channel.new!(
          channel_id: @channel_id,
          payer: @payer,
          recipient: @recipient,
          token: @token,
          chain_id: 42_431,
          escrow: @tip1034_escrow,
          opening_commitment: <<0::256>>,
          deposit: 1_000
        )

      assert :ok = Store.put(store, channel)
      assert {:error, %Errors{detail: detail}} = Actions.dispatch(close_payload(0), Keyword.put(opts, :request_amount, 0))
      assert detail =~ "invalid channel transition"
    end

    test "handle/2 accepts a parsed open payload without a signature", %{opts: opts} do
      {:ok, parsed} = Payload.parse(open_payload(50))
      assert {:ok, receipt} = Actions.handle(%{parsed | signature: nil}, opts)
      assert receipt.extensions["action"] == "open"
    end

    test "open requires identity and can take it from a channel-bound descriptor", %{opts: opts, store: store} do
      bare = Keyword.drop(opts, [:payer, :recipient, :token, :authorized_signer])
      assert {:error, %Errors{detail: detail}} = Actions.dispatch(open_payload(50), bare)
      assert detail =~ "payer, recipient, and token"

      {channel_id, descriptor} = bound_descriptor(@signer)
      assert {:ok, _} = Actions.dispatch(descriptor_open(channel_id, descriptor, 50), bare)
      assert {:ok, channel} = Store.get(store, channel_id)
      assert channel.payer == @payer
      assert channel.recipient == @recipient
      assert channel.authorized_signer == String.downcase(@signer)
    end

    test "open deposit must cover the request amount", %{opts: opts} do
      test_pid = self()

      verify = fn _, _ ->
        send(test_pid, :verify_open)
        {:ok, state(%{deposit: 100, settled: 30})}
      end

      opts = Keyword.merge(opts, verify_open: verify, request_amount: 80)
      assert {:error, %Errors{detail: detail}} = Actions.dispatch(open_payload(80), opts)
      assert detail =~ "open deposit is less than request amount"
      assert_received :verify_open
    end
  end

  describe "open funding verification" do
    test "fails closed without a funding verifier, whatever deposit is configured", %{opts: opts, store: store} do
      opts = opts |> Keyword.delete(:verify_open) |> Keyword.put(:deposit, 1_000_000)

      assert {:error, %Errors{} = error} = Actions.dispatch(open_payload(50), opts)
      assert String.contains?(error.type, "verification-failed")
      assert error.detail =~ "verify_open"
      assert :not_found = Store.get(store, @channel_id)
    end

    test "verify/2 ignores suggested_deposit without a verifier", %{store: store} do
      {:ok, session} =
        Session.new(
          amount: "10",
          currency: @token,
          recipient: @recipient,
          suggested_deposit: "1000",
          method_details: %{
            "session_store" => store,
            "payer" => @payer,
            "escrowContract" => @tip1034_escrow,
            "chainId" => 42_431,
            "authorizedSigner" => @signer
          }
        )

      assert {:error, %Errors{detail: detail}} = Actions.verify(open_payload(50), session)
      assert detail =~ "verify_open"
      assert :not_found = Store.get(store, @channel_id)
    end

    test "sets the channel ceiling to the verified deposit", %{opts: opts, store: store} do
      test_pid = self()

      verify = fn %Payload{} = payload, _opts ->
        send(test_pid, {:verified, payload.channel_id, payload.transaction})
        {:ok, state(%{deposit: 300})}
      end

      assert {:ok, _} = Actions.dispatch(open_payload(50), Keyword.put(opts, :verify_open, verify))
      assert_received {:verified, @channel_id, @transaction}
      assert {:ok, %Channel{deposit: 300}} = Store.get(store, @channel_id)
      assert {:error, %Errors{} = over} = Actions.dispatch(voucher_payload(301), opts)
      assert String.contains?(over.type, "amount-exceeds-deposit")
    end

    test "rejects a voucher above the verified deposit", %{opts: opts, store: store} do
      assert {:error, %Errors{} = error} = Actions.dispatch(open_payload(50), Keyword.put(opts, :verify_open, funded(49)))
      assert String.contains?(error.type, "amount-exceeds-deposit")
      assert :not_found = Store.get(store, @channel_id)
    end

    test "passes verifier errors through and rejects malformed results", %{opts: opts, store: store} do
      rejection = Errors.new(:verification_failed, "escrow channel not found")

      assert {:error, ^rejection} =
               Actions.dispatch(open_payload(50), Keyword.put(opts, :verify_open, fn _, _ -> {:error, rejection} end))

      for result <- [
            {:ok, 1_000},
            {:ok, state(%{deposit: -1})},
            {:ok, state(%{deposit: "1000"})},
            :ok,
            {:error, {:timeout, "escrow-db-91aa"}}
          ] do
        opts = Keyword.put(opts, :verify_open, fn _, _ -> result end)
        log = assert_internal_failure(result, fn -> Actions.dispatch(open_payload(50), opts) end)
        assert log =~ "open funding verifier returned an unrecognized result"
      end

      assert :not_found = Store.get(store, @channel_id)
    end

    test "rejects an invalid open signature before broadcasting", %{opts: opts, store: store} do
      never = Keyword.put(opts, :verify_open, fn _, _ -> flunk("verify_open called") end)

      for signature <- [other_voucher("open", @channel_id, 50)["signature"], "0x01"] do
        payload = Map.put(open_payload(50), "signature", signature)
        assert {:error, %Errors{} = error} = Actions.dispatch(payload, never)
        assert String.contains?(error.type, "invalid-signature")
      end

      assert :not_found = Store.get(store, @channel_id)
    end

    test "rejects an invalid open signature before broadcasting when the payer is unknown", %{opts: opts, store: store} do
      never =
        opts
        |> Keyword.delete(:payer)
        |> Keyword.put(:verify_open, fn _, _ -> flunk("verify_open called") end)

      for signature <- [other_voucher("open", @channel_id, 50)["signature"], "0x01"] do
        payload = Map.put(open_payload(50), "signature", signature)
        assert {:error, %Errors{} = error} = Actions.dispatch(payload, never)
        assert String.contains?(error.type, "invalid-signature")
      end

      assert :not_found = Store.get(store, @channel_id)
    end

    test "rejects an open voucher below the request before broadcasting", %{opts: opts, store: store} do
      never =
        opts
        |> Keyword.put(:verify_open, fn _, _ -> flunk("verify_open called") end)
        |> Keyword.put(:request_amount, 80)

      assert {:error, %Errors{detail: detail}} = Actions.dispatch(open_payload(50), never)
      assert detail =~ "voucher amount is less than request amount"
      assert :not_found = Store.get(store, @channel_id)
    end

    test "session receipts carry intent, challengeId, and the funding txHash", %{opts: opts} do
      open_tx = "0x" <> String.duplicate("11", 32)
      top_up_tx = "0x" <> String.duplicate("22", 32)

      verify_open = fn _, _ -> {:ok, state(%{deposit: 1_000, tx_hash: open_tx})} end

      assert {:ok, open_receipt} =
               Actions.dispatch(open_payload(100), Keyword.put(opts, :verify_open, verify_open))

      assert open_receipt.reference == @channel_id
      assert open_receipt.extensions["txHash"] == open_tx
      assert open_receipt.extensions["intent"] == "session"
      assert open_receipt.extensions["challengeId"] == "challenge-1"

      verify_top_up = fn _, _, _ -> {:ok, state(%{deposit: 1_400, tx_hash: top_up_tx})} end

      assert {:ok, top_up_receipt} =
               Actions.dispatch(top_up_payload(400), Keyword.put(opts, :verify_top_up, verify_top_up))

      assert top_up_receipt.reference == @channel_id
      assert top_up_receipt.extensions["action"] == "topUp"
      assert top_up_receipt.extensions["txHash"] == top_up_tx
      assert top_up_receipt.extensions["intent"] == "session"
      assert top_up_receipt.extensions["challengeId"] == "challenge-1"

      {:ok, decoded} = top_up_receipt |> Receipt.encode() |> Receipt.decode()
      assert decoded.reference == @channel_id
      assert decoded.extensions["intent"] == "session"
      assert decoded.extensions["challengeId"] == "challenge-1"
      assert decoded.extensions["txHash"] == top_up_tx
      assert decoded.extensions["channelId"] == @channel_id
      assert decoded.extensions["acceptedCumulative"] == top_up_receipt.extensions["acceptedCumulative"]
      assert decoded.extensions["spent"] == top_up_receipt.extensions["spent"]
    end

    test "does not call the verifier for an existing or closed channel", %{opts: opts} do
      assert {:ok, _} = Actions.dispatch(open_payload(50), opts)
      never = Keyword.put(opts, :verify_open, fn _, _ -> flunk("verifier called") end)
      assert {:error, %Errors{detail: detail}} = Actions.dispatch(open_payload(50), never)
      assert detail =~ "already exists"

      assert {:ok, _} = Actions.dispatch(close_payload(50), opts)
      assert {:error, %Errors{} = closed} = Actions.dispatch(open_payload(50), never)
      assert String.contains?(closed.type, "channel-finalized")

      failing = Keyword.put(never, :store, FailingStore)
      assert {:error, %Errors{} = store_error} = Actions.dispatch(open_payload(50), failing)
      InternalPaymentError.assert_error(store_error)
      refute store_error.detail =~ "unavailable"
      refute store_error.detail =~ inspect(:unavailable)
    end

    test "an open that loses a race during verification does not overwrite the channel", %{opts: opts, store: store} do
      for status <- [:active, :closed] do
        verify = fn _payload, _opts ->
          raced = Channel.new!(channel_id: @channel_id, payer: @payer, recipient: @recipient, token: @token, deposit: 7)
          :ok = Store.put(store, %{raced | status: status})
          {:ok, state(%{deposit: 1_000})}
        end

        assert {:error, %Errors{} = error} = Actions.dispatch(open_payload(50), Keyword.put(opts, :verify_open, verify))
        assert error.detail =~ ~r/already exists|closed/
        assert {:ok, %Channel{deposit: 7}} = Store.get(store, @channel_id)
        :ok = Store.delete(store, @channel_id)
      end
    end

    test "a verified payer must match the configured payer", %{opts: opts, store: store} do
      verify = fn _, _ -> {:ok, state(%{deposit: 1_000, payer: @recipient})} end

      assert {:error, %Errors{detail: detail}} =
               Actions.dispatch(open_payload(50), Keyword.put(opts, :verify_open, verify))

      assert detail =~ "verified channel payer"

      unconfigured =
        opts
        |> Keyword.delete(:payer)
        |> Keyword.put(:verify_open, fn _, _ -> {:ok, state(%{deposit: 1_000, payer: @payer})} end)

      assert {:ok, _} = Actions.dispatch(open_payload(50), unconfigured)
      assert {:ok, %Channel{payer: @payer}} = Store.get(store, @channel_id)
    end

    test "a verified signer becomes the channel signer and must agree with a descriptor", %{opts: opts, store: store} do
      other = SessionSigning.other_signer_address()
      verify = fn _, _ -> {:ok, state(%{deposit: 1_000, authorized_signer: other})} end
      opts = Keyword.put(opts, :verify_open, verify)

      # Signed by the configured key, but the escrow names another signer.
      assert {:error, %Errors{} = error} = Actions.dispatch(open_payload(50), opts)
      assert String.contains?(error.type, "invalid-signature")

      # A voucher the local signer did not produce is rejected before broadcast.
      foreign = Map.put(open_payload(50), "signature", other_voucher("open", @channel_id, 50)["signature"])
      never = Keyword.put(opts, :verify_open, fn _, _ -> flunk("verify_open called") end)
      assert {:error, %Errors{} = rejected} = Actions.dispatch(foreign, never)
      assert String.contains?(rejected.type, "invalid-signature")
      assert :not_found = Store.get(store, @channel_id)

      # The escrow signer is stored when the server already authorizes that key.
      authorized = Keyword.put(opts, :authorized_signer, other)
      assert {:ok, _} = Actions.dispatch(foreign, authorized)
      assert {:ok, %Channel{authorized_signer: ^other}} = Store.get(store, @channel_id)

      {channel_id, descriptor} = bound_descriptor(@signer)
      assert {:error, %Errors{} = mismatch} = Actions.dispatch(descriptor_open(channel_id, descriptor, 50), opts)
      assert String.contains?(mismatch.type, "signer-mismatch")
    end
  end

  describe "zero signer resolution" do
    test "a zero verified signer resolves to the payer", %{opts: opts, store: store} do
      verified = state(%{deposit: 1_000, payer: @signer, authorized_signer: @zero_address})
      verify = fn _payload, _opts -> {:ok, verified} end
      opts = opts |> Keyword.put(:payer, @signer) |> Keyword.put(:verify_open, verify)

      assert {:ok, _} = Actions.dispatch(open_payload(50), opts)
      assert {:ok, %Channel{authorized_signer: signer}} = Store.get(store, @channel_id)
      assert Address.equal?(signer, @signer)
      assert {:ok, _} = Actions.dispatch(voucher_payload(80), opts)
    end

    test "a zero verified signer never falls back to a non-payer key", %{opts: opts, store: store} do
      verify = fn _payload, _opts -> {:ok, state(%{deposit: 1_000, authorized_signer: @zero_address})} end

      assert {:error, %Errors{} = error} = Actions.dispatch(open_payload(50), Keyword.put(opts, :verify_open, verify))
      assert String.contains?(error.type, "invalid-signature")
      assert :not_found = Store.get(store, @channel_id)
    end

    test "a zero verified signer agrees with a descriptor whose signer is the payer", %{opts: opts} do
      {channel_id, descriptor} = bound_descriptor(@zero_address, %{"payer" => @signer})
      verify = fn _payload, _opts -> {:ok, state(%{deposit: 1_000, authorized_signer: @zero_address})} end
      opts = opts |> Keyword.put(:payer, @signer) |> Keyword.put(:verify_open, verify)

      assert {:ok, _} = Actions.dispatch(descriptor_open(channel_id, descriptor, 50), opts)
    end

    test "zero configured and credential signers resolve to the payer", %{opts: opts, store: store} do
      opts = opts |> Keyword.put(:payer, @signer) |> Keyword.put(:authorized_signer, @zero_address)
      payload = Map.put(open_payload(50), "authorizedSigner", @zero_address)

      assert {:ok, _} = Actions.dispatch(payload, opts)
      assert {:ok, %Channel{authorized_signer: signer}} = Store.get(store, @channel_id)
      assert Address.equal?(signer, @signer)
      assert {:ok, _} = Actions.dispatch(voucher_payload(80), opts)
      assert {:ok, _} = Actions.dispatch(close_payload(80), opts)
    end

    test "close rejects a channel closed or missing concurrently before the store update", %{opts: opts, store: store} do
      assert {:ok, _} = Actions.dispatch(open_payload(50), opts)
      {:ok, active} = Store.get(store, @channel_id)

      for {raced_state, expected_type} <- [
            {%{active | status: :closed}, "channel-finalized"},
            {:not_found, "channel-not-found"}
          ] do
        race_store = Module.concat(__MODULE__, :"RaceStore#{System.unique_integer([:positive])}")

        Module.create(
          race_store,
          quote do
            @behaviour MPP.Session.Store
            def get(id), do: Store.get(unquote(store), id)
            def put(_id, _ch), do: :ok
            def delete(_id), do: :ok
            def update(_id, fun), do: fun.(unquote(Macro.escape(raced_state)))
          end,
          Macro.Env.location(__ENV__)
        )

        assert {:error, %Errors{type: type}} = Actions.dispatch(close_payload(50), Keyword.put(opts, :store, race_store))
        assert type =~ expected_type
      end
    end
  end

  describe "escrow channel state" do
    test "open rejects unfunded, closing, and finalized channels", %{opts: opts, store: store} do
      for {state, status, detail} <- [
            {state(%{deposit: 0}), 410, "not funded on-chain"},
            {state(%{deposit: 1_000, close_requested: true}), 410, "pending close request"},
            {state(%{deposit: 1_000, finalized: true}), 410, "finalized on-chain"},
            {state(%{deposit: 1_000, close_requested: true, finalized: true}), 410, "finalized on-chain"}
          ] do
        opts = Keyword.put(opts, :verify_open, fn _, _ -> {:ok, state} end)
        assert {:error, %Errors{status: ^status} = error} = Actions.dispatch(open_payload(50), opts)
        assert error.detail =~ detail
        assert :not_found = Store.get(store, @channel_id)
      end
    end

    test "topUp rejects closing and finalized channels", %{opts: opts, store: store} do
      assert {:ok, _} = Actions.dispatch(open_payload(50), opts)

      for state <- [state(%{deposit: 2_000, close_requested: true}), state(%{deposit: 2_000, finalized: true})] do
        opts = Keyword.put(opts, :verify_top_up, fn _, _, _ -> {:ok, state} end)
        assert {:error, %Errors{status: 410}} = Actions.dispatch(top_up_payload(400), opts)
      end

      assert {:ok, %Channel{deposit: 1_000, status: :active}} = Store.get(store, @channel_id)
    end

    test "rejects malformed settled and close flags", %{opts: opts} do
      malformed = fn deposit ->
        [
          state(%{deposit: deposit, settled: deposit + 1}),
          state(%{deposit: deposit, settled: -1}),
          state(%{deposit: deposit, settled: "5"}),
          state(%{deposit: deposit, close_requested: "no"}),
          state(%{deposit: deposit, finalized: nil})
        ]
      end

      for state <- malformed.(1_000) do
        opts = Keyword.put(opts, :verify_open, fn _, _ -> {:ok, state} end)
        log = assert_internal_failure({:ok, state}, fn -> Actions.dispatch(open_payload(50), opts) end)
        assert log =~ "open funding verifier"
      end

      assert {:ok, _} = Actions.dispatch(open_payload(50), opts)

      for state <- malformed.(2_000) do
        opts = Keyword.put(opts, :verify_top_up, fn _, _, _ -> {:ok, state} end)
        log = assert_internal_failure({:ok, state}, fn -> Actions.dispatch(top_up_payload(400), opts) end)
        assert log =~ "topUp funding verifier"
      end
    end

    test "rejects a result that omits any channel state key", %{opts: opts, store: store} do
      complete = state(%{deposit: 1_000})

      for key <- [:deposit, :settled, :close_requested, :finalized] do
        result = {:ok, Map.delete(complete, key)}
        opts = Keyword.put(opts, :verify_open, fn _, _ -> result end)
        log = assert_internal_failure(result, fn -> Actions.dispatch(open_payload(50), opts) end)
        assert log =~ "open funding verifier"
        assert :not_found = Store.get(store, @channel_id)
      end

      assert {:ok, _} = Actions.dispatch(open_payload(50), opts)

      for key <- [:deposit, :settled, :close_requested, :finalized] do
        result = {:ok, Map.delete(state(%{deposit: 2_000}), key)}
        opts = Keyword.put(opts, :verify_top_up, fn _, _, _ -> result end)
        log = assert_internal_failure(result, fn -> Actions.dispatch(top_up_payload(400), opts) end)
        assert log =~ "topUp funding verifier"
      end

      assert {:ok, %Channel{deposit: 1_000}} = Store.get(store, @channel_id)
    end

    test "open counts settled funds as already spent", %{opts: opts, store: store} do
      opts = Keyword.put(opts, :verify_open, fn _, _ -> {:ok, state(%{deposit: 1_000, settled: 40})} end)

      assert {:ok, receipt} = Actions.dispatch(open_payload(50), opts)
      assert receipt.extensions["acceptedCumulative"] == "50"

      assert {:ok, %Channel{settled: 40, spent: 50, cumulative_amount: 50} = channel} = Store.get(store, @channel_id)
      assert Channel.available_balance(channel) == 0

      assert {:error, %Errors{} = error} = Actions.dispatch(voucher_payload(55), opts)
      assert String.contains?(error.type, "insufficient-balance")
      assert {:ok, _} = Actions.dispatch(voucher_payload(60), opts)
    end

    test "a MACH channel on Tempo mainnet links the onramp when it runs out", %{opts: opts} do
      mach = "0x20c000000000000000000000f37de3740ADec032"
      opts = Keyword.merge(opts, chain_id: 4217, token: mach)
      sign = &SessionSigning.sign_voucher(@channel_id, &1, @tip1034_escrow, 4217)
      open = %{open_payload(10) | "signature" => sign.(10)}

      assert {:ok, _} = Actions.dispatch(open, opts)

      # The open spent the whole accepted amount; 5 more does not cover a request of 10.
      assert {:error, %Errors{} = error} = Actions.dispatch(%{voucher_payload(15) | "signature" => sign.(15)}, opts)
      url = "https://wallet.tempo.xyz/agent?action=fund&intent=mach&chainId=4217&address=#{@payer}"

      assert String.contains?(error.type, "insufficient-balance")
      assert error.funding_url == url
      assert error.detail == "insufficient channel balance Add funds at #{url}"
      assert Errors.to_map(error)["fundingUrl"] == url
    end

    test "a channel in another token or on another chain carries no link", %{opts: opts} do
      assert {:ok, _} = Actions.dispatch(open_payload(10), opts)
      assert {:error, %Errors{funding_url: nil} = error} = Actions.dispatch(voucher_payload(15), opts)
      assert error.detail == "insufficient channel balance"
      refute Map.has_key?(Errors.to_map(error), "fundingUrl")
    end

    test "open rejects a voucher below the settled amount", %{opts: opts, store: store} do
      opts = Keyword.put(opts, :verify_open, fn _, _ -> {:ok, state(%{deposit: 1_000, settled: 60})} end)

      assert {:error, %Errors{detail: detail}} = Actions.dispatch(open_payload(50), opts)
      assert detail =~ "below on-chain settled"
      assert :not_found = Store.get(store, @channel_id)
    end

    test "open requires the request to fit in unsettled funds", %{opts: opts, store: store} do
      short_deposit = Keyword.put(opts, :verify_open, fn _, _ -> {:ok, state(%{deposit: 100, settled: 95})} end)
      assert {:error, %Errors{detail: detail}} = Actions.dispatch(open_payload(100), short_deposit)
      assert detail =~ "deposit is less than request amount"

      short_voucher = Keyword.put(opts, :verify_open, fn _, _ -> {:ok, state(%{deposit: 1_000, settled: 45})} end)
      assert {:error, %Errors{detail: detail}} = Actions.dispatch(open_payload(50), short_voucher)
      assert detail =~ "voucher amount is less than request amount"
      assert :not_found = Store.get(store, @channel_id)
    end

    test "topUp folds in settled funds without consuming accepted credit", %{opts: opts, store: store} do
      assert {:ok, _} = Actions.dispatch(open_payload(50), opts)
      assert {:ok, %Channel{spent: spent}} = Store.get(store, @channel_id)
      assert spent < 30

      top_up = fn state -> Keyword.put(opts, :verify_top_up, fn _, _, _ -> {:ok, state} end) end
      assert {:ok, _} = Actions.dispatch(top_up_payload(500), top_up.(state(%{deposit: 1_500, settled: 30})))
      assert {:ok, %Channel{settled: 30, spent: ^spent, cumulative_amount: 50}} = Store.get(store, @channel_id)

      assert {:ok, _} = Actions.dispatch(top_up_payload(500), top_up.(state(%{deposit: 2_000, settled: 20})))
      assert {:ok, %Channel{deposit: 2_000, settled: 30, spent: ^spent}} = Store.get(store, @channel_id)

      assert {:ok, _} = Actions.dispatch(top_up_payload(500), top_up.(state(%{deposit: 2_500, settled: 80})))
      assert {:ok, %Channel{settled: 80, spent: 80, cumulative_amount: 80}} = Store.get(store, @channel_id)
    end
  end

  describe "balances" do
    test "rejects a voucher that leaves too little authorized balance to spend", %{opts: opts} do
      assert {:ok, _} = Actions.dispatch(open_payload(50), opts)
      opts = Keyword.put(opts, :request_amount, 80)
      assert {:error, %Errors{} = error} = Actions.dispatch(voucher_payload(60), opts)
      assert String.contains?(error.type, "insufficient-balance")
    end

    test "verify/2 tolerates extra and malformed method_details keys", %{store: store} do
      {:ok, session} =
        Session.new(
          amount: "1",
          currency: @token,
          recipient: @recipient,
          suggested_deposit: "500",
          method_details: %{
            "session_store" => store,
            "verify_open" => funded(1_000),
            "verify_channel_state" => &SessionChainState.mirror/2,
            "payer" => @payer,
            "token" => @token,
            "minVoucherDelta" => "nope",
            "escrowContract" => @tip1034_escrow,
            "chainId" => 42_431,
            "authorizedSigner" => @signer
          }
        )

      assert {:ok, receipt} = Actions.verify(open_payload(50), session)
      assert receipt.extensions["acceptedCumulative"] == "50"
      assert {:ok, _} = Actions.verify(voucher_payload(80), session)
    end
  end

  defp concurrent_vouchers(payloads, opts, {ETSStore, store_opts}) do
    server = Process.whereis(Keyword.fetch!(store_opts, :name))
    # The channel-state read runs before the atomic update; skip it here so
    # both updates queue on the suspended store.
    opts = Keyword.put(opts, :verify_channel_state, :already_verified)
    :ok = :sys.suspend(server)

    # Queue both updates before the real store processes either, in payload order.
    tasks =
      try do
        Enum.map(payloads, fn payload ->
          task =
            Task.async(fn ->
              receive do
                :present -> Actions.dispatch(payload, opts)
              end
            end)

          pid = task.pid
          :erlang.trace(pid, true, [:send])
          send(pid, :present)

          assert_receive {:trace, ^pid, :send, {:"$gen_call", _, {:update, @channel_id, @channel_id, _}}, ^server},
                         1_000

          :erlang.trace(pid, false, [:send])
          task
        end)
      after
        :ok = :sys.resume(server)
      end

    Enum.map(tasks, &Task.await/1)
  end

  # The callback result reaches only the log; the client sees the fixed
  # internal-payment-error problem.
  defp assert_internal_failure(callback_result, dispatch) do
    {result, log} = ExUnit.CaptureLog.with_log(dispatch)
    error = InternalPaymentError.assert_error(result)
    refute error.detail =~ inspect(callback_result)
    assert log =~ inspect(callback_result)
    assert log =~ @channel_id
    log
  end

  defp payer_session(opts) do
    details = %{
      "session_store" => opts[:store],
      "verify_open" => opts[:verify_open],
      "credential_source" => opts[:credential_source],
      "escrowContract" => opts[:escrow_contract],
      "chainId" => opts[:chain_id],
      "challenge_id" => opts[:challenge_id]
    }

    {:ok, session} = Session.new(amount: "10", currency: @token, recipient: @recipient, method_details: details)
    session
  end

  defp keychain_transaction(auth_opts) do
    sub = SubscriptionHelpers.subscription()

    auth =
      if auth_opts do
        {_, auth, _} = SubscriptionHelpers.signed_authorization(sub, auth_opts)
        auth
      end

    config = %{
      "chain_id" => 42_431,
      "rpc_url" => "https://moderato.invalid",
      "subscription_access_key_private_key" => SubscriptionHelpers.access_private_key(),
      "subscription_nonce" => 0,
      "subscription_gas_limit" => 1_000_000,
      "fee_token" => SubscriptionHelpers.token()
    }

    {:ok, tx, _} =
      MPP.Methods.Tempo.SubscriptionTransaction.build(sub, auth, SubscriptionHelpers.root_address(), config, "session")

    tx.raw
  end

  defp stub_access_key(revoked) do
    Req.Test.stub(__MODULE__, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      %{"method" => "eth_call", "params" => [call, _], "id" => id} = Jason.decode!(body)
      {:ok, key} = Address.validate(SubscriptionHelpers.access_address())
      assert String.ends_with?(String.downcase(call["data"] || call["input"]), Base.encode16(key, case: :lower))
      result = <<0::256, 0::96, key::binary, 4_000_000_000::256, 0::256, revoked::256>>
      Req.Test.json(conn, %{"jsonrpc" => "2.0", "id" => id, "result" => "0x" <> Base.encode16(result)})
    end)
  end

  describe "voucher_state_max_age_ms" do
    test "by default every voucher waits for a fresh read", %{opts: opts, store: store} do
      opts = Keyword.put(opts, :verify_channel_state, counting_state())
      assert {:ok, _} = Actions.dispatch(open_payload(50), opts)
      assert {:ok, _} = Actions.dispatch(voucher_payload(80), opts)
      assert {:ok, _} = Actions.dispatch(voucher_payload(90), opts)
      assert_received :escrow_read
      assert_received :escrow_read
      assert {:ok, %Channel{onchain_verified_at: nil}} = Store.get(store, @channel_id)
    end

    test "a voucher within the age and deposit does not read the escrow", %{opts: opts} do
      opts = Keyword.merge(opts, verify_channel_state: counting_state(), voucher_state_max_age_ms: 60_000)
      assert {:ok, _} = Actions.dispatch(open_payload(50), opts)
      # The open confirmed the escrow, so not even the first voucher reads again.
      assert {:ok, _} = Actions.dispatch(voucher_payload(80), opts)
      refute_received :escrow_read
      assert {:ok, receipt} = Actions.dispatch(voucher_payload(90), opts)
      assert receipt.extensions["acceptedCumulative"] == "90"
      refute_received :escrow_read

      # Above the stored deposit only the escrow can tell whether it was topped up.
      assert {:error, %Errors{}} = Actions.dispatch(voucher_payload(1_001), opts)
      assert_received :escrow_read
    end

    test "a top-up renews the age of the stored state", %{opts: opts, store: store} do
      opts =
        Keyword.merge(opts,
          verify_channel_state: counting_state(),
          verify_top_up: fn _payload, _channel, _opts -> {:ok, state(%{deposit: 1_400})} end,
          voucher_state_max_age_ms: 60_000
        )

      assert {:ok, _} = Actions.dispatch(open_payload(50), opts)
      age_state(store, 61_000)
      assert {:ok, _} = Actions.dispatch(top_up_payload(400), opts)
      assert {:ok, _} = Actions.dispatch(voucher_payload(1_200), opts)
      refute_received :escrow_read
    end

    test "state older than the age is read before accepting", %{opts: opts, store: store} do
      opts = Keyword.put(opts, :voucher_state_max_age_ms, 60_000)
      assert {:ok, _} = Actions.dispatch(open_payload(50), opts)
      age_state(store, 61_000)
      closing = fn _channel, _opts -> {:ok, state(%{deposit: 1_000, close_requested: true})} end

      assert {:error, %Errors{detail: "channel has a pending close request"}} =
               Actions.dispatch(voucher_payload(80), Keyword.put(opts, :verify_channel_state, closing))
    end

    test "the background read of aging state records a pending close", %{opts: opts, store: store} do
      assert {:ok, _} = Actions.dispatch(open_payload(50), opts)
      age_state(store, 6_000)
      test = self()

      closing = fn _channel, _opts ->
        send(test, {:background_read, self()})
        receive do: (:continue -> {:ok, state(%{deposit: 1_000, close_requested: true})})
      end

      opts = Keyword.merge(opts, verify_channel_state: closing, voucher_state_max_age_ms: 60_000)

      assert capture_log(fn ->
               assert {:ok, _} = Actions.dispatch(voucher_payload(80), opts)
               assert_receive {:background_read, reader}
               ref = Process.monitor(reader)
               send(reader, :continue)
               assert_receive {:DOWN, ^ref, :process, ^reader, :normal}
             end) =~ "channel has a pending close request"

      assert {:error, %Errors{detail: "channel has a pending close request"}} =
               Actions.dispatch(voucher_payload(90), opts)

      assert {:ok, %Channel{cumulative_amount: 80, close_requested: true}} = Store.get(store, @channel_id)
    end

    test "still requires a channel-state verifier", %{opts: opts, store: store} do
      assert {:ok, _} = Actions.dispatch(open_payload(50), opts)
      age_state(store, 0)
      opts = opts |> Keyword.delete(:verify_channel_state) |> Keyword.put(:voucher_state_max_age_ms, 60_000)
      assert {:error, %Errors{detail: detail}} = Actions.dispatch(voucher_payload(80), opts)
      assert detail =~ "verify_channel_state"
    end

    defp counting_state do
      test = self()

      fn channel, opts ->
        send(test, :escrow_read)
        SessionChainState.mirror(channel, opts)
      end
    end

    defp age_state(store, age_ms) do
      verified_at = System.system_time(:millisecond) - age_ms
      assert {:ok, _} = Store.update(store, @channel_id, &{:ok, %{&1 | onchain_verified_at: verified_at}})
    end
  end

  test "a shared store does not let a route use a channel opened for other terms", %{store: store} do
    route = fn currency, recipient ->
      %Session{
        amount: "10",
        currency: currency,
        recipient: recipient,
        unit_type: "request",
        method_details: %{
          "session_store" => store,
          "verify_open" => funded(1_000),
          "verify_channel_state" => &SessionChainState.mirror/2,
          "payer" => @payer,
          "authorizedSigner" => @signer,
          "escrowContract" => @tip1034_escrow,
          "chainId" => 42_431
        }
      }
    end

    assert {:ok, _} = Actions.verify(open_payload(50), route.(@token, @recipient))
    assert {:ok, opened} = Store.get(store, @channel_id)

    for {other, detail} <- [
          {route.(@token, @payer), "session recipient does not match channel"},
          {route.(@payer, @recipient), "session currency does not match channel"}
        ] do
      assert {:error, %Errors{detail: ^detail}} = Actions.verify(voucher_payload(80), other)
      assert {:error, %Errors{detail: ^detail}} = Actions.verify_channel_state(@channel_id, other)
      assert {:ok, ^opened} = Store.get(store, @channel_id)
    end

    assert {:ok, _} = Actions.verify(voucher_payload(80), route.(@token, @recipient))
  end

  test "superseded voucher signatures are kept only with retain_vouchers", %{opts: opts, store: store} do
    for {retain, kept} <- [{false, []}, {true, [50, 80]}] do
      :ok = Store.delete(store, @channel_id)
      opts = if retain, do: Keyword.put(opts, :retain_vouchers, true), else: opts

      for payload <- [open_payload(50), voucher_payload(80), voucher_payload(90)],
          do: assert({:ok, _} = Actions.dispatch(payload, opts))

      assert {:ok, %Channel{proof: %{amount: 90}, retained_proofs: retained}} = Store.get(store, @channel_id)
      assert Enum.map(retained, & &1.amount) == kept
    end
  end

  test "a close the supervisor already finalized still returns its receipt", %{opts: opts, store: store} do
    assert {:ok, _} = Actions.dispatch(open_payload(50), opts)

    settle = fn _payload, _channel, _opts ->
      assert {:ok, _} = Store.update(store, @channel_id, &{:ok, Channel.finalize_onchain(&1, 50)})
      {:ok, %{tx_hash: @close_tx_hash}}
    end

    assert {:ok, receipt} = Actions.dispatch(close_payload(50), Keyword.put(opts, :settle_close, settle))
    assert receipt.extensions["txHash"] == @close_tx_hash
    assert {:ok, %Channel{status: :closed, settled: 50, deposit: 0}} = Store.get(store, @channel_id)
  end

  defp open_payload(amount) do
    %{
      "action" => "open",
      "type" => "transaction",
      "channelId" => @channel_id,
      "transaction" => @transaction,
      "cumulativeAmount" => Integer.to_string(amount),
      "signature" => sign(@channel_id, amount)
    }
  end

  defp voucher_payload(amount) do
    %{
      "action" => "voucher",
      "channelId" => @channel_id,
      "cumulativeAmount" => Integer.to_string(amount),
      "signature" => sign(@channel_id, amount)
    }
  end

  defp tip1034_payload(:open, amount, signature) do
    amount
    |> open_payload()
    |> Map.put("channelId", @tip1034_channel_id)
    |> Map.put("signature", signature)
  end

  defp tip1034_payload(:voucher, amount, signature) do
    amount
    |> voucher_payload()
    |> Map.put("channelId", @tip1034_channel_id)
    |> Map.put("signature", signature)
  end

  defp top_up_payload(amount) do
    %{
      "action" => "topUp",
      "type" => "transaction",
      "channelId" => @channel_id,
      "transaction" => @transaction,
      "additionalDeposit" => Integer.to_string(amount)
    }
  end

  defp close_payload(amount) do
    %{
      "action" => "close",
      "channelId" => @channel_id,
      "cumulativeAmount" => Integer.to_string(amount),
      "signature" => sign(@channel_id, amount),
      "closeSignature" => SessionSigning.sign_close_authorization(@channel_id, amount, @tip1034_escrow, 42_431)
    }
  end

  defp funded(deposit), do: fn _payload, _opts -> {:ok, state(%{deposit: deposit})} end

  defp state(fields),
    do: Map.merge(%{settled: 0, close_requested: false, finalized: false, opening_commitment: <<0::256>>}, fields)

  defp bound_descriptor(signer, overrides \\ %{}) do
    descriptor =
      Map.merge(
        %{
          "payer" => @payer,
          "payee" => @recipient,
          "operator" => @zero_address,
          "token" => @token,
          "salt" => "0x0000000000000000000000000000000000000000000000000000000000000001",
          "authorizedSigner" => signer,
          "expiringNonceHash" => "0xaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
        },
        overrides
      )

    channel_id =
      Channel.compute_id!(
        payer: descriptor["payer"],
        payee: descriptor["payee"],
        operator: descriptor["operator"],
        token: descriptor["token"],
        salt: descriptor["salt"],
        authorized_signer: descriptor["authorizedSigner"],
        expiring_nonce_hash: descriptor["expiringNonceHash"],
        escrow_contract: @tip1034_escrow,
        chain_id: 42_431
      )

    {channel_id, descriptor}
  end

  defp descriptor_open(channel_id, descriptor, amount) do
    %{
      "action" => "open",
      "type" => "transaction",
      "channelId" => channel_id,
      "transaction" => @transaction,
      "cumulativeAmount" => Integer.to_string(amount),
      "signature" => sign(channel_id, amount),
      "descriptor" => descriptor
    }
  end

  defp other_voucher(action, channel_id, amount) do
    maybe_close_authorization_as_other(
      %{
        "action" => action,
        "channelId" => channel_id,
        "cumulativeAmount" => Integer.to_string(amount),
        "signature" => SessionSigning.sign_voucher_as_other(channel_id, amount, @tip1034_escrow, 42_431)
      },
      action,
      channel_id,
      amount
    )
  end

  defp maybe_close_authorization_as_other(payload, "close", channel_id, amount) do
    Map.put(
      payload,
      "closeSignature",
      SessionSigning.sign_close_authorization_as_other(channel_id, amount, @tip1034_escrow, 42_431)
    )
  end

  defp maybe_close_authorization_as_other(payload, _action, _channel_id, _amount), do: payload

  defp sign(channel_id, amount) do
    SessionSigning.sign_voucher(channel_id, amount, @tip1034_escrow, 42_431)
  end

  defp payer_commitment_rpc(opts, payer, response) do
    Req.Test.stub(__MODULE__, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      %{"id" => id, "method" => "eth_call", "params" => [%{"data" => data}, "latest"]} = Jason.decode!(body)
      assert String.ends_with?(data, payer |> String.slice(2..-1//1) |> String.downcase())

      case response do
        {:ok, commitment} ->
          Req.Test.json(conn, %{"jsonrpc" => "2.0", "id" => id, "result" => Onchain.Hex.encode(commitment)})

        :error ->
          Req.Test.json(conn, %{
            "jsonrpc" => "2.0",
            "id" => id,
            "error" => %{"code" => -32_000, "message" => "unavailable"}
          })
      end
    end)

    Keyword.merge(opts, rpc_url: "https://rpc.example", req_options: [plug: {Req.Test, __MODULE__}])
  end

  defp base_opts(store) do
    [
      store: store,
      verify_open: funded(1_000),
      verify_channel_state: &SessionChainState.mirror/2,
      payer: @payer,
      recipient: @recipient,
      token: @token,
      request_amount: 10,
      method_name: "mocksession",
      escrow_contract: @tip1034_escrow,
      chain_id: 42_431,
      authorized_signer: @signer,
      challenge_id: "challenge-1",
      settle_close: fn _payload, _channel, _opts -> {:ok, %{tx_hash: @close_tx_hash}} end
    ]
  end

  defp unique_store_name do
    [:positive]
    |> System.unique_integer()
    |> then(&:"#{__MODULE__}.#{&1}")
  end
end
