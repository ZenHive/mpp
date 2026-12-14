defmodule MPP.Methods.Tempo.SubscriptionTest do
  use ExUnit.Case, async: true

  alias MPP.Credential
  alias MPP.Errors
  alias MPP.Headers
  alias MPP.Methods.Tempo
  alias MPP.Methods.Tempo.Subscription
  alias MPP.Receipt
  alias MPP.Subscription.ETSStore
  alias MPP.Subscription.Record
  alias MPP.Subscription.Store
  alias MPP.Tempo.ConCacheStore
  alias MPP.Test.InternalPaymentError
  alias MPP.Test.RPCShapes
  alias MPP.Test.SubscriptionHelpers
  alias Onchain.Tempo.Transaction

  @rpc_url "https://moderato.invalid"
  @tx_hash "0x" <> String.duplicate("44", 32)
  @block_number "0x10"
  @subscription_amount 1_000_000
  @subscription_duration_days 30
  @subscription_id_encoded_bytes 24
  @gas_limit 1_000_000
  @max_total_fee 30_000_000_000_000_000
  # Subscription transactions carry 24s of validity; advancing the clock by 10s
  # during simulation leaves 14s, one second under the sponsorship floor.
  @validity_margin_ms 10_000

  defmodule InvalidStore do
    @moduledoc false
  end

  defmodule FailingStore do
    @moduledoc false

    def get(_id), do: {:error, :unavailable}
    def put(_record), do: {:error, :unavailable}
    def update(_id, _fun), do: {:error, :unavailable}
    def delete(_id), do: {:error, :unavailable}
  end

  defmodule FailingDedupStore do
    @moduledoc false

    def check_and_mark(_key, _value), do: {:error, :unavailable}
  end

  defmodule FailingUpdateSubscriptionStore do
    @moduledoc false

    def get(id, opts), do: ETSStore.get(id, opts)
    def put(record, opts), do: ETSStore.put(record, opts)
    def update(_id, _fun, _opts), do: {:error, :unavailable}
    def delete(id, opts), do: ETSStore.delete(id, opts)
  end

  defmodule FinalizationStore do
    @moduledoc false

    def get(id, opts), do: ETSStore.get(id, opts)

    def update(id, fun, opts) do
      ETSStore.update(
        id,
        fn current ->
          case fun.(current) do
            {:ok, %Record{in_flight_period: nil}} -> finalization_result(fun, current, opts[:failure])
            result -> result
          end
        end,
        opts
      )
    end

    defp finalization_result(_fun, _current, :unavailable), do: {:error, :unavailable}
    defp finalization_result(fun, _current, :missing), do: fun.(:not_found)
    defp finalization_result(fun, current, :mismatch), do: fun.(%{current | in_flight_period: -1})
  end

  defmodule EtsClaimStore do
    @moduledoc false

    def prepare(table) do
      case :ets.whereis(table) do
        :undefined -> :ets.new(table, [:named_table, :public, :set])
        _tid -> :ok
      end
    end

    def get(table, key) do
      case :ets.lookup(table, key) do
        [{^key, value}] -> {:ok, value}
        [] -> :not_found
      end
    end

    def check_and_mark(table, key, value) do
      if :ets.insert_new(table, {key, value}), do: :ok, else: {:error, :already_exists}
    end
  end

  defmodule DedupOnlyStore do
    @moduledoc false

    def prepare, do: EtsClaimStore.prepare(__MODULE__)
    def get(key), do: EtsClaimStore.get(__MODULE__, key)
    def check_and_mark(key, value), do: EtsClaimStore.check_and_mark(__MODULE__, key, value)
  end

  defmodule FailingCompletionStore do
    @moduledoc false

    def prepare, do: EtsClaimStore.prepare(__MODULE__)
    def get(key), do: EtsClaimStore.get(__MODULE__, key)
    def check_and_mark(_key, true), do: {:error, :unavailable}
    def check_and_mark(key, value), do: EtsClaimStore.check_and_mark(__MODULE__, key, value)
  end

  defmodule FailingUpdateStore do
    @moduledoc false

    def prepare, do: EtsClaimStore.prepare(__MODULE__)
    def get(key), do: EtsClaimStore.get(__MODULE__, key)
    def check_and_mark(key, value), do: EtsClaimStore.check_and_mark(__MODULE__, key, value)
    def update(_key, _fun, _opts), do: {:error, :unavailable}
  end

  setup do
    store_name = :"#{__MODULE__}.#{System.unique_integer([:positive])}"
    start_supervised!(ETSStore.child_spec(name: store_name))
    {:ok, store: {ETSStore, [name: store_name]}}
  end

  describe "configuration" do
    test "requires the subscription RPC, chain, access key, and atomic store", %{store: store} do
      valid = config(store)
      assert :ok = Subscription.validate_config!(valid)

      for key <- ~w(rpc_url chain_id subscription_access_key_private_key) do
        assert_raise ArgumentError, ~r/#{key}/, fn ->
          valid |> Map.delete(key) |> Subscription.validate_config!()
        end
      end

      assert_raise ArgumentError, ~r/subscription_store must implement/, fn ->
        valid |> Map.put("subscription_store", InvalidStore) |> Subscription.validate_config!()
      end

      assert_raise ArgumentError, ~r/fee_payer_url is not supported/, fn ->
        valid |> Map.put("fee_payer_url", "https://sponsor.invalid") |> Subscription.validate_config!()
      end

      assert_raise ArgumentError, ~r/invalid subscription_access_key_private_key/, fn ->
        valid |> Map.put("subscription_access_key_private_key", "invalid") |> Subscription.validate_config!()
      end

      for {key, value, message} <- [
            {"rpc_url", "", ~r/rpc_url must be a non-empty string/},
            {"chain_id", 0, ~r/chain_id must be a positive integer/}
          ] do
        assert_raise ArgumentError, message, fn ->
          valid |> Map.put(key, value) |> Subscription.validate_config!()
        end
      end
    end

    test "advertises the exact access key and rejects non-Tempo periods", %{store: store} do
      config = config(store)
      subscription = subscription(config)

      assert %{
               "accessKey" => %{
                 "accessKeyAddress" => access_key,
                 "keyType" => "secp256k1"
               },
               "chainId" => 42_431,
               "feePayer" => false
             } = Subscription.challenge_method_details(subscription)

      assert access_key == String.downcase(SubscriptionHelpers.access_address())

      assert_raise ArgumentError, ~r/periodUnit day or week/, fn ->
        subscription
        |> Map.put(:period_unit, :month)
        |> Subscription.challenge_method_details()
      end
    end
  end

  describe "activation and recurring authorization" do
    test "activates, persists, and authorizes a current subscription", %{store: store} do
      stub_successful_chain()
      config = store |> config() |> Map.put("fee_payer", false)
      subscription = subscription(config)
      {signature, authorization, _rpc} = SubscriptionHelpers.signed_authorization(subscription)

      assert {:ok, %Receipt{} = receipt, payer} =
               Tempo.verify_with_payer(%{"type" => "keyAuthorization", "signature" => signature}, subscription)

      assert payer == authorization.source

      assert receipt.method == "tempo"
      assert receipt.reference == @tx_hash
      assert is_binary(receipt.subscription_id)
      assert byte_size(receipt.subscription_id) == @subscription_id_encoded_bytes

      assert {:ok, %Record{} = record} = Store.get(store, receipt.subscription_id)
      assert record.method == "tempo"
      assert record.method_state.source == authorization.source
      assert record.method_state.access_key == String.downcase(SubscriptionHelpers.access_address())
      assert record.method_state.access_key_type == :secp256k1
      assert record.method_state.key_authorization == signature
      assert record.last_charged_period == 0
      assert %{0 => %{reference: @tx_hash, event_ids: []}} = record.payments
      assert record.reference == @tx_hash
      assert record.subscription.method_details == %{"chain_id" => 42_431}
      refute Map.has_key?(record.subscription.method_details, "subscription_access_key_private_key")

      assert_received {:rpc, "eth_sendRawTransactionSync", [raw]}
      assert {:ok, %Transaction{key_authorization: %{}}} = Transaction.deserialize(raw)

      assert {:ok, current} = Subscription.authorize(receipt.subscription_id, config)
      assert current.reference == receipt.reference
      refute_receive {:rpc, "eth_sendRawTransactionSync", _params}
    end

    test "renews an overdue period once and clears the atomic claim", %{store: store} do
      stub_successful_chain()
      config = config(store)
      subscription = subscription(config)
      {signature, _authorization, _rpc} = SubscriptionHelpers.signed_authorization(subscription)

      assert {:ok, activation} =
               Subscription.verify(%{"type" => "keyAuthorization", "signature" => signature}, subscription)

      assert {:ok, _record} =
               Store.update(store, activation.subscription_id, fn record ->
                 {:ok, %{record | billing_anchor: DateTime.shift(record.billing_anchor, day: -2)}}
               end)

      assert {:ok, renewal} = Subscription.authorize(activation.subscription_id, config)
      assert renewal.subscription_id == activation.subscription_id
      assert renewal.reference == @tx_hash

      assert {:ok, renewed} = Store.get(store, activation.subscription_id)
      assert renewed.last_charged_period == 2
      assert renewed.payments[2].reference == @tx_hash
      assert renewed.payments[2].period == 2
      assert renewed.in_flight_period == nil
      assert renewed.in_flight_reference == nil

      assert_received {:rpc, "eth_sendRawTransactionSync", [_activation_raw]}
      assert_received {:rpc, "eth_sendRawTransactionSync", [renewal_raw]}
      assert {:ok, %Transaction{key_authorization: nil}} = Transaction.deserialize(renewal_raw)

      assert {:ok, current} = Subscription.renew(activation.subscription_id, config)
      assert current.reference == renewal.reference
      refute_receive {:rpc, "eth_sendRawTransactionSync", _params}
    end

    test "does not restore a subscription deleted while its renewal settles", %{store: store} do
      stub_successful_chain()
      config = config(store)
      subscription = subscription(config)
      {signature, _authorization, _rpc} = SubscriptionHelpers.signed_authorization(subscription)

      assert {:ok, activation} =
               Subscription.verify(%{"type" => "keyAuthorization", "signature" => signature}, subscription)

      assert {:ok, _record} =
               Store.update(store, activation.subscription_id, fn record ->
                 {:ok, %{record | billing_anchor: DateTime.shift(record.billing_anchor, day: -2)}}
               end)

      stub_rpc(fn conn ->
        request = request(conn)

        if request["method"] == "eth_sendRawTransactionSync" do
          assert :ok = Store.delete(store, activation.subscription_id)
        end

        result = chain_result(request, System.os_time(:second))
        Req.Test.json(conn, %{"jsonrpc" => "2.0", "id" => request["id"], "result" => result})
      end)

      assert {:error, %Errors{detail: "subscription not found"}} =
               Subscription.renew(activation.subscription_id, config)

      assert :not_found = Store.get(store, activation.subscription_id)
    end

    test "releases an in-flight renewal after a reverted settlement so a retry can proceed", %{store: store} do
      stub_successful_chain()
      config = config(store)
      subscription = subscription(config)
      {signature, _authorization, _rpc} = SubscriptionHelpers.signed_authorization(subscription)

      assert {:ok, activation} =
               Subscription.verify(%{"type" => "keyAuthorization", "signature" => signature}, subscription)

      assert {:ok, _record} =
               Store.update(store, activation.subscription_id, fn record ->
                 {:ok, %{record | billing_anchor: DateTime.shift(record.billing_anchor, day: -2)}}
               end)

      stub_reverted_chain()

      assert {:error, %Errors{status: 402, detail: "subscription transaction reverted"}} =
               Subscription.renew(activation.subscription_id, config)

      assert {:ok, held} = Store.get(store, activation.subscription_id)
      assert held.in_flight_period == nil
      assert held.last_charged_period == 0

      stub_successful_chain()
      assert {:ok, renewal} = Subscription.renew(activation.subscription_id, config)
      assert {:ok, renewed} = Store.get(store, activation.subscription_id)
      assert renewed.last_charged_period == 2
      assert renewed.in_flight_period == nil
      assert renewal.reference == @tx_hash
    end

    test "releases an in-flight renewal when sponsorship simulation fails", %{store: store} do
      stub_successful_chain()
      config = sponsored_config(store)
      subscription = subscription(config)
      {signature, _authorization, _rpc} = SubscriptionHelpers.signed_authorization(subscription)

      assert {:ok, activation} =
               Subscription.verify(%{"type" => "keyAuthorization", "signature" => signature}, subscription)

      assert {:ok, _record} =
               Store.update(store, activation.subscription_id, fn record ->
                 {:ok, %{record | billing_anchor: DateTime.shift(record.billing_anchor, day: -2)}}
               end)

      stub_sponsorship_failure(:rejected)

      {result, log} = ExUnit.CaptureLog.with_log(fn -> Subscription.renew(activation.subscription_id, config) end)
      assert {:error, %Errors{status: 402, detail: "subscription sponsorship simulation rejected"}} = result
      assert log =~ "execution rejected"

      assert {:ok, held} = Store.get(store, activation.subscription_id)
      assert held.in_flight_period == nil
      assert held.last_charged_period == 0
    end

    test "keeps the in-flight claim when a confirmed renewal transfer misses the recipient", %{store: store} do
      stub_successful_chain()
      config = config(store)
      subscription = subscription(config)
      {signature, _authorization, _rpc} = SubscriptionHelpers.signed_authorization(subscription)

      assert {:ok, activation} =
               Subscription.verify(%{"type" => "keyAuthorization", "signature" => signature}, subscription)

      assert {:ok, _record} =
               Store.update(store, activation.subscription_id, fn record ->
                 {:ok, %{record | billing_anchor: DateTime.shift(record.billing_anchor, day: -2)}}
               end)

      stub_success_without_transfer()

      assert {:error, %Errors{detail: "subscription transfer was not credited to the recipient"}} =
               Subscription.renew(activation.subscription_id, config)

      assert {:ok, held} = Store.get(store, activation.subscription_id)
      assert held.in_flight_period == 2
      assert held.last_charged_period == 0

      stub_successful_chain()

      assert {:error, %Errors{detail: "subscription renewal is already in flight"}} =
               Subscription.renew(activation.subscription_id, config)
    end

    test "keeps the in-flight claim after an ambiguous renewal broadcast failure", %{store: store} do
      stub_successful_chain()
      config = config(store)
      subscription = subscription(config)
      {signature, _authorization, _rpc} = SubscriptionHelpers.signed_authorization(subscription)

      assert {:ok, activation} =
               Subscription.verify(%{"type" => "keyAuthorization", "signature" => signature}, subscription)

      assert {:ok, _record} =
               Store.update(store, activation.subscription_id, fn record ->
                 {:ok, %{record | billing_anchor: DateTime.shift(record.billing_anchor, day: -2)}}
               end)

      stub_broadcast_failure()

      assert {:error, error} = Subscription.renew(activation.subscription_id, config)
      InternalPaymentError.assert_error(error)

      assert {:ok, held} = Store.get(store, activation.subscription_id)
      assert held.in_flight_period == 2
      assert held.last_charged_period == 0

      stub_successful_chain()

      assert {:error, %Errors{detail: "subscription renewal is already in flight"}} =
               Subscription.renew(activation.subscription_id, config)

      assert {:ok, still_held} = Store.get(store, activation.subscription_id)
      assert still_held.in_flight_period == 2
      assert still_held.last_charged_period == 0
    end

    test "sends Retry-After only while another activation is settling", %{store: store} do
      subscription = subscription(config(store))

      config =
        MPP.Plug.init(
          secret_key: "subscription-retry-after-test-key",
          realm: "api.test",
          method: Tempo,
          intent: "subscription",
          amount: subscription.amount,
          currency: subscription.currency,
          recipient: subscription.recipient,
          period_unit: "day",
          period_count: subscription.period_count,
          subscription_expires: subscription.subscription_expires,
          method_config: subscription.method_details
        )

      request = Plug.Test.conn(:get, "/subscription")
      response = MPP.Plug.call(request, config)
      assert [header] = Plug.Conn.get_resp_header(response, "www-authenticate")
      assert {:ok, challenge} = Headers.parse_challenge(header)
      {signature, _, _} = SubscriptionHelpers.signed_authorization(subscription, challenge_id: challenge.id)
      credential = %Credential{challenge: challenge, payload: %{"type" => "keyAuthorization", "signature" => signature}}
      request = Plug.Conn.put_req_header(request, "authorization", Headers.format_credential(credential))
      test_pid = self()

      stub_rpc(fn conn ->
        rpc = request(conn)

        if rpc["method"] == "eth_sendRawTransactionSync" do
          send(test_pid, {:broadcast_started, self()})

          receive do
            :confirm -> :ok
          after
            5_000 -> flunk("activation broadcast did not receive confirmation")
          end
        end

        Req.Test.json(conn, %{
          "jsonrpc" => "2.0",
          "id" => rpc["id"],
          "result" => chain_result(rpc, System.os_time(:second))
        })
      end)

      first = Task.async(fn -> MPP.Plug.call(request, config) end)
      assert_receive {:broadcast_started, broadcaster}, 5_000
      assert %{status: 402} = busy = MPP.Plug.call(request, config)
      assert Plug.Conn.get_resp_header(busy, "retry-after") == ["1"]
      assert Jason.decode!(busy.resp_body)["detail"] == "subscription activation is already in flight"

      send(broadcaster, :confirm)
      assert %{assigns: %{mpp_receipt: %Receipt{}}} = Task.await(first)
      assert %{status: 402} = replay = MPP.Plug.call(request, config)
      assert Plug.Conn.get_resp_header(replay, "retry-after") == []
      assert Jason.decode!(replay.resp_body)["detail"] == "subscription activation credential already used"
    end

    test "returns the settled receipt when the completion marker cannot be written", %{store: store} do
      stub_successful_chain()
      FailingCompletionStore.prepare()
      subscription = subscription(Map.put(config(store), "store", FailingCompletionStore))
      {signature, _authorization, _rpc} = SubscriptionHelpers.signed_authorization(subscription)
      payload = %{"type" => "keyAuthorization", "signature" => signature}

      {result, log} = ExUnit.CaptureLog.with_log(fn -> Subscription.verify(payload, subscription) end)
      assert {:ok, %Receipt{reference: @tx_hash}} = result
      assert log =~ "Could not record Tempo subscription activation completion"
      assert_received {:rpc, "eth_sendRawTransactionSync", _raw}
      assert {:error, %Errors{retry_after: 1}} = Subscription.verify(payload, subscription)
      refute_received {:rpc, "eth_sendRawTransactionSync", _raw}
    end

    test "rejects a replayed activation credential for the same challenge", %{store: store} do
      stub_successful_chain()
      challenge_id = SubscriptionHelpers.unique_challenge_id()
      config = store |> config() |> Map.put("challenge_id", challenge_id)
      subscription = subscription(config)
      {signature, _authorization, _rpc} = SubscriptionHelpers.signed_authorization(subscription)
      payload = %{"type" => "keyAuthorization", "signature" => signature}

      assert {:ok, %Receipt{}} = Subscription.verify(payload, subscription)

      assert {:error, %Errors{detail: "subscription activation credential already used"}} =
               Subscription.verify(payload, subscription)
    end

    test "keeps an activation credential single-use until its challenge expires, past the store TTL", %{store: store} do
      stub_successful_chain()
      cache = :"#{__MODULE__}.ActivationTtl.#{System.unique_integer([:positive])}"
      start_supervised!(ConCacheStore.child_spec(name: cache, ttl: 20, ttl_check_interval: 10), id: cache)
      expires = DateTime.utc_now() |> DateTime.shift(hour: 1) |> DateTime.to_iso8601()

      config =
        store
        |> config()
        |> Map.merge(%{
          "challenge_id" => SubscriptionHelpers.unique_challenge_id(),
          "challenge_expires" => expires,
          "store" => {ConCacheStore, name: cache}
        })

      subscription = subscription(config)
      {signature, _authorization, _rpc} = SubscriptionHelpers.signed_authorization(subscription)
      payload = %{"type" => "keyAuthorization", "signature" => signature}

      assert {:ok, %Receipt{}} = Subscription.verify(payload, subscription)
      Process.sleep(150)

      assert {:error, %Errors{detail: "subscription activation credential already used"}} =
               Subscription.verify(payload, subscription)
    end

    test "rejects an activation credential replayed under a different challenge before RPC", %{store: store} do
      stub_successful_chain()
      challenge_a = SubscriptionHelpers.unique_challenge_id()
      challenge_b = SubscriptionHelpers.unique_challenge_id()
      config_a = store |> config() |> Map.put("challenge_id", challenge_a)
      subscription_a = subscription(config_a)
      {signature, _authorization, _rpc} = SubscriptionHelpers.signed_authorization(subscription_a)
      payload = %{"type" => "keyAuthorization", "signature" => signature}
      subscription_b = %{subscription_a | method_details: Map.put(config_a, "challenge_id", challenge_b)}

      assert {:error, %Errors{detail: "keyAuthorization challenge mismatch"}} =
               Subscription.verify(payload, subscription_b)

      refute_received {:rpc, _method, _params}
    end

    test "rejects activation when the challenge id is not a 32-byte witness", %{store: store} do
      stub_successful_chain()
      config = store |> config() |> Map.put("challenge_id", "")
      subscription = subscription(config)
      {signature, _authorization, _rpc} = SubscriptionHelpers.signed_authorization(subscription, omit_witness: true)
      payload = %{"type" => "keyAuthorization", "signature" => signature}

      assert {:error, %Errors{detail: "challenge id must encode 32 bytes"}} =
               Subscription.verify(payload, subscription)

      refute_received {:rpc, _method, _params}
    end

    test "opts out of activation replay protection when store is false", %{store: store} do
      stub_reverted_chain()
      challenge_id = SubscriptionHelpers.unique_challenge_id()
      config = store |> config() |> Map.merge(%{"store" => false, "challenge_id" => challenge_id})
      subscription = subscription(config)
      {signature, _authorization, _rpc} = SubscriptionHelpers.signed_authorization(subscription)
      payload = %{"type" => "keyAuthorization", "signature" => signature}

      assert {:error, %Errors{detail: "subscription transaction reverted"}} =
               Subscription.verify(payload, subscription)

      stub_successful_chain()
      assert {:ok, %Receipt{}} = Subscription.verify(payload, subscription)
      assert {:ok, %Receipt{}} = Subscription.verify(payload, subscription)
    end

    test "fails closed when the activation dedup store is unavailable", %{store: store} do
      stub_successful_chain()
      config = store |> config() |> Map.put("store", __MODULE__.FailingDedupStore)
      subscription = subscription(config)
      {signature, _authorization, _rpc} = SubscriptionHelpers.signed_authorization(subscription)

      InternalPaymentError.assert_error(
        Subscription.verify(%{"type" => "keyAuthorization", "signature" => signature}, subscription)
      )
    end

    test "rejects a second renewal while the billing period is in flight", %{store: store} do
      config = config(store)
      subscription = subscription(config)
      now = DateTime.truncate(DateTime.utc_now(), :second)
      record = record(subscription, now)

      assert :ok = Store.put(store, record)

      assert {:error, %Errors{} = error} = Subscription.renew(record.subscription_id, config)
      assert error.detail == "subscription renewal is already in flight"
      assert error.retry_after == 1
      assert {:error, ^error} = Subscription.authorize(record.subscription_id, config)
    end

    test "returns explicit errors for invalid credentials and missing subscriptions", %{store: store} do
      config = config(store)
      subscription = subscription(config)

      assert {:error, %Errors{} = invalid} = Subscription.verify(%{"type" => "hash"}, subscription)
      assert invalid.detail =~ ~s(type="keyAuthorization")

      invalid_key_subscription = subscription(Map.put(config, "subscription_access_key_private_key", "invalid"))

      assert {:error, %Errors{detail: "invalid subscription_access_key_private_key"}} =
               Subscription.verify(
                 %{"type" => "keyAuthorization", "signature" => "0x01"},
                 invalid_key_subscription
               )

      assert {:error, %Errors{status: 402, detail: "subscription not found"}} =
               Subscription.authorize("missing", config)

      assert {:error, %Errors{status: 402, detail: "subscription not found"}} =
               Subscription.renew("missing", config)
    end

    test "maps subscription-store failures to internal-payment-error", %{store: store} do
      config = config(store)
      subscription = subscription(config)
      now = DateTime.truncate(DateTime.utc_now(), :second)
      due = %{record(subscription, now) | subscription_id: "sub_due", in_flight_period: nil, in_flight_reference: nil}
      assert :ok = Store.put(store, due)

      unavailable = Map.put(config, "subscription_store", FailingStore)
      InternalPaymentError.assert_error(Subscription.authorize("sub", unavailable))
      InternalPaymentError.assert_error(Subscription.renew("sub", unavailable))

      failing_update = Map.put(config, "subscription_store", {FailingUpdateSubscriptionStore, elem(store, 1)})
      InternalPaymentError.assert_error(Subscription.renew(due.subscription_id, failing_update))
    end

    test "finalization failures retain the settled period claim and prevent another broadcast", %{store: store} do
      stub_successful_chain()

      for failure <- [:unavailable, :missing, :mismatch] do
        config = config(store)
        now = DateTime.truncate(DateTime.utc_now(), :second)

        due = %{
          record(subscription(config), now)
          | subscription_id: "sub_finalize_#{failure}",
            in_flight_period: nil,
            in_flight_reference: nil
        }

        assert :ok = Store.put(store, due)
        failing_store = {FinalizationStore, Keyword.put(elem(store, 1), :failure, failure)}
        failing_config = Map.put(config, "subscription_store", failing_store)
        result = Subscription.renew(due.subscription_id, failing_config)

        case failure do
          :unavailable ->
            InternalPaymentError.assert_error(result)

          :missing ->
            assert {:error, %Errors{status: 402, detail: "subscription not found"}} = result

          :mismatch ->
            assert {:error,
                    %Errors{
                      status: 402,
                      detail: "subscription renewal claim no longer matches the stored record"
                    }} = result
        end

        assert_received {:rpc, "eth_sendRawTransactionSync", [_raw]}
        assert {:ok, held} = Store.get(store, due.subscription_id)
        assert held.in_flight_period == 2
        assert held.in_flight_reference == "renewal:#{due.subscription_id}:2"
        assert held.last_charged_period == 0
        assert held.payments == %{}

        assert {:error, %Errors{detail: "subscription renewal is already in flight"}} =
                 Subscription.renew(due.subscription_id, config)

        refute_received {:rpc, "eth_sendRawTransactionSync", _params}
      end
    end

    test "rejects an expired persisted subscription", %{store: store} do
      config = config(store)
      expired = SubscriptionHelpers.subscription(subscription_expires: "2020-01-01T00:00:00Z")
      record = record(expired, DateTime.truncate(DateTime.utc_now(), :second))
      assert :ok = Store.put(store, record)

      assert {:error, %Errors{detail: "subscription expired"}} =
               Subscription.authorize(record.subscription_id, config)
    end
  end

  describe "fee sponsorship and settlement failures" do
    test "simulates and broadcasts a locally fee-payer-signed activation", %{store: store} do
      stub_successful_chain()
      config = sponsored_config(store)
      subscription = subscription(config)
      {signature, _authorization, _rpc} = SubscriptionHelpers.signed_authorization(subscription)

      assert {:ok, %Receipt{reference: @tx_hash}} =
               Subscription.verify(%{"type" => "keyAuthorization", "signature" => signature}, subscription)

      assert_received {:rpc, "eth_simulateV1", [simulation]}
      [request] = hd(simulation["blockStateCalls"])["calls"]
      assert request["keyType"] == "secp256k1"
      assert request["keyId"] == SubscriptionHelpers.access_address()
      assert_received {:rpc, "eth_sendRawTransactionSync", [raw]}
      assert {:ok, tx} = Transaction.deserialize(raw)
      assert %{r: r, s: s, y_parity: y_parity} = tx.fee_payer_signature
      refute Transaction.has_fee_payer_placeholder?(tx)

      # The node bills the fee payer recovered from this signature, not the source.
      assert request["feePayerSignature"] == %{
               "r" => "0x" <> String.downcase(Integer.to_string(r, 16)),
               "s" => "0x" <> String.downcase(Integer.to_string(s, 16)),
               "yParity" => "0x#{y_parity}"
             }
    end

    test "skips activation broadcast and releases the claim when validity runs short before send", %{store: store} do
      {clock, set_clock} = fake_clock()
      stub_successful_chain(on_simulate: fn -> set_clock.(clock.() + @validity_margin_ms) end)
      config = store |> sponsored_config() |> Map.put("clock", clock)
      subscription = subscription(config)
      {signature, _authorization, _rpc} = SubscriptionHelpers.signed_authorization(subscription)
      payload = %{"type" => "keyAuthorization", "signature" => signature}

      assert {:error, %Errors{} = error} = Subscription.verify(payload, subscription)
      assert error.detail =~ "needs at least 15s of remaining validity"
      assert_received {:rpc, "eth_simulateV1", _params}
      refute_received {:rpc, "eth_sendRawTransactionSync", _params}

      set_clock.(System.os_time(:millisecond))
      stub_successful_chain()
      assert {:ok, %Receipt{reference: @tx_hash}} = Subscription.verify(payload, subscription)
    end

    test "skips renewal broadcast and releases the claim when validity runs short before send", %{store: store} do
      {clock, set_clock} = fake_clock()
      stub_successful_chain()
      config = store |> sponsored_config() |> Map.put("clock", clock)
      subscription = subscription(config)
      {signature, _authorization, _rpc} = SubscriptionHelpers.signed_authorization(subscription)

      assert {:ok, activation} =
               Subscription.verify(%{"type" => "keyAuthorization", "signature" => signature}, subscription)

      assert {:ok, _record} =
               Store.update(store, activation.subscription_id, fn record ->
                 {:ok, %{record | billing_anchor: DateTime.shift(record.billing_anchor, day: -2)}}
               end)

      assert_received {:rpc, "eth_sendRawTransactionSync", _activation}
      stub_successful_chain(on_simulate: fn -> set_clock.(clock.() + @validity_margin_ms) end)

      assert {:error, %Errors{} = error} = Subscription.renew(activation.subscription_id, config)
      assert error.detail =~ "needs at least 15s of remaining validity"
      refute_received {:rpc, "eth_sendRawTransactionSync", _params}

      assert {:ok, held} = Store.get(store, activation.subscription_id)
      assert held.in_flight_period == nil
      assert held.last_charged_period == 0
    end

    test "releases a reverted activation claim so a retry can proceed", %{store: store} do
      stub_reverted_chain()
      config = config(store)
      subscription = subscription(config)
      {signature, _authorization, _rpc} = SubscriptionHelpers.signed_authorization(subscription)
      payload = %{"type" => "keyAuthorization", "signature" => signature}

      assert {:error, %Errors{status: 402, detail: "subscription transaction reverted"}} =
               Subscription.verify(payload, subscription)

      stub_successful_chain()

      assert {:ok, %Receipt{reference: @tx_hash}} = Subscription.verify(payload, subscription)
    end

    test "keeps the activation claim when a confirmed transfer misses the recipient", %{store: store} do
      stub_success_without_transfer()
      config = config(store)
      subscription = subscription(config)
      {signature, _authorization, _rpc} = SubscriptionHelpers.signed_authorization(subscription)
      payload = %{"type" => "keyAuthorization", "signature" => signature}

      assert {:error, %Errors{detail: "subscription transfer was not credited to the recipient"}} =
               Subscription.verify(payload, subscription)

      stub_successful_chain()

      assert {:error, %Errors{detail: "subscription activation credential already used"}} =
               Subscription.verify(payload, subscription)
    end

    test "keeps the activation claim after an ambiguous broadcast failure", %{store: store} do
      stub_broadcast_failure()
      config = config(store)
      subscription = subscription(config)
      {signature, _authorization, _rpc} = SubscriptionHelpers.signed_authorization(subscription)
      payload = %{"type" => "keyAuthorization", "signature" => signature}

      assert {:error, error} = Subscription.verify(payload, subscription)
      InternalPaymentError.assert_error(error)

      stub_successful_chain()

      assert {:error, %Errors{detail: "subscription activation credential already used"}} =
               Subscription.verify(payload, subscription)
    end

    test "keeps the activation claim when persisting a settled subscription fails", %{store: store} do
      stub_successful_chain()
      config = store |> config() |> Map.put("subscription_store", FailingStore)
      subscription = subscription(config)
      {signature, _authorization, _rpc} = SubscriptionHelpers.signed_authorization(subscription)
      payload = %{"type" => "keyAuthorization", "signature" => signature}

      InternalPaymentError.assert_error(Subscription.verify(payload, subscription))

      assert {:error, %Errors{status: 402, detail: "subscription activation credential already used"}} =
               Subscription.verify(payload, subscription)
    end

    test "keeps a reverted activation claim when the store cannot release it", %{store: store} do
      DedupOnlyStore.prepare()
      stub_reverted_chain()
      config = store |> config() |> Map.put("store", DedupOnlyStore)
      subscription = subscription(config)
      {signature, _authorization, _rpc} = SubscriptionHelpers.signed_authorization(subscription)
      payload = %{"type" => "keyAuthorization", "signature" => signature}

      InternalPaymentError.assert_error(Subscription.verify(payload, subscription))

      stub_successful_chain()

      assert {:error, %Errors{detail: "subscription activation credential already used"}} =
               Subscription.verify(payload, subscription)
    end

    test "fails closed when releasing a reverted activation claim fails", %{store: store} do
      FailingUpdateStore.prepare()
      stub_reverted_chain()
      config = store |> config() |> Map.put("store", FailingUpdateStore)
      subscription = subscription(config)
      {signature, _authorization, _rpc} = SubscriptionHelpers.signed_authorization(subscription)
      payload = %{"type" => "keyAuthorization", "signature" => signature}

      InternalPaymentError.assert_error(Subscription.verify(payload, subscription))

      stub_successful_chain()

      assert {:error, %Errors{detail: "subscription activation credential already used"}} =
               Subscription.verify(payload, subscription)
    end

    test "accepts an unsupported simulation method but rejects other sponsor simulation failures", %{store: store} do
      config = sponsored_config(store)
      subscription = subscription(config)
      {signature, _authorization, _rpc} = SubscriptionHelpers.signed_authorization(subscription)

      stub_successful_chain(simulation: :unsupported)

      assert {:ok, %Receipt{reference: @tx_hash}} =
               Subscription.verify(%{"type" => "keyAuthorization", "signature" => signature}, subscription)

      for {failure, detail} <- [
            {:rejected, "subscription sponsorship simulation rejected"},
            {:malformed, "subscription sponsorship simulation failed"},
            {:transport, "subscription sponsorship simulation failed"}
          ] do
        stub_sponsorship_failure(failure)

        assert {:error, %Errors{} = error} =
                 Subscription.verify(%{"type" => "keyAuthorization", "signature" => signature}, subscription)

        assert error.detail =~ detail
      end
    end

    test "a backend failure while building the transaction returns internal-payment-error", %{store: store} do
      config = store |> config() |> Map.delete("subscription_nonce")
      subscription = subscription(config)
      {signature, _authorization, _rpc} = SubscriptionHelpers.signed_authorization(subscription)

      stub_rpc(fn conn ->
        request = conn.assigns.rpc_request
        send(self(), {:rpc, request["method"], request["params"]})

        Req.Test.json(conn, %{
          "jsonrpc" => "2.0",
          "id" => request["id"],
          "error" => %{"code" => -32_000, "message" => "nonce-backend-6b2e"}
        })
      end)

      {result, log} =
        ExUnit.CaptureLog.with_log(fn ->
          Subscription.verify(%{"type" => "keyAuthorization", "signature" => signature}, subscription)
        end)

      error = InternalPaymentError.assert_error(result)
      refute error.detail =~ "nonce-backend-6b2e"
      assert log =~ "nonce-backend-6b2e"
      refute_received {:rpc, "eth_sendRawTransactionSync", _params}
    end

    test "rejects unavailable and post-expiry settlement timestamps", %{store: store} do
      missing_config = config(store)
      missing_subscription = subscription(missing_config)
      {missing_signature, _authorization, _rpc} = SubscriptionHelpers.signed_authorization(missing_subscription)

      stub_missing_settlement()

      missing_payload = %{"type" => "keyAuthorization", "signature" => missing_signature}
      InternalPaymentError.assert_error(Subscription.verify(missing_payload, missing_subscription))

      stub_successful_chain()

      assert {:error, %Errors{detail: "subscription activation credential already used"}} =
               Subscription.verify(missing_payload, missing_subscription)

      expiry_config = config(store)
      expiry_subscription = subscription(expiry_config)
      {expiry_signature, _authorization, _rpc} = SubscriptionHelpers.signed_authorization(expiry_subscription)
      expiry = expiry_subscription.subscription_expires |> DateTime.from_iso8601() |> elem(1) |> DateTime.to_unix()
      stub_successful_chain(block_timestamp: expiry)

      assert {:error, %Errors{detail: "subscription activation settled at or after subscriptionExpires"}} =
               Subscription.verify(
                 %{"type" => "keyAuthorization", "signature" => expiry_signature},
                 expiry_subscription
               )
    end
  end

  test "renewal reads the on-chain type and releases the claim for unusable keys", %{store: store} do
    stub_successful_chain()
    config = config(store)
    subscription = subscription(config)
    {signature, _authorization, _rpc} = SubscriptionHelpers.signed_authorization(subscription)

    assert {:ok, activation} =
             Subscription.verify(%{"type" => "keyAuthorization", "signature" => signature}, subscription)

    assert {:ok, _record} =
             Store.update(store, activation.subscription_id, fn record ->
               {:ok, %{record | billing_anchor: DateTime.shift(record.billing_anchor, day: -2)}}
             end)

    for {opts, message} <- [
          {[key_type: 1], "unsupported subscription signing key type: p256"},
          {[key_type: 2], "unsupported subscription signing key type: web_authn"},
          {[expiry: 0], "subscription access key is inactive or unavailable"}
        ] do
      stub_successful_chain(opts)
      assert {:error, error} = Subscription.renew(activation.subscription_id, config)
      assert error.detail == message
      assert {:ok, record} = Store.get(store, activation.subscription_id)
      assert record.in_flight_period == nil
      assert record.last_charged_period == 0
    end

    stub_successful_chain()
    assert {:ok, _receipt} = Subscription.renew(activation.subscription_id, config)
  end

  defp stub_successful_chain(opts \\ []) do
    test_pid = self()
    block_timestamp = Keyword.get(opts, :block_timestamp, System.os_time(:second))
    simulation = Keyword.get(opts, :simulation, :success)
    on_simulate = Keyword.get(opts, :on_simulate, fn -> :ok end)

    stub_rpc(
      fn conn ->
        request = request(conn)
        send(test_pid, {:rpc, request["method"], request["params"]})
        if request["method"] == "eth_simulateV1", do: on_simulate.()

        case request do
          %{"method" => "eth_simulateV1"} when simulation == :unsupported ->
            Req.Test.json(conn, %{
              "jsonrpc" => "2.0",
              "id" => request["id"],
              "error" => %{"code" => -32_601, "message" => "method not found"}
            })

          _request ->
            result = chain_result(request, block_timestamp)
            Req.Test.json(conn, %{"jsonrpc" => "2.0", "id" => request["id"], "result" => result})
        end
      end,
      opts
    )
  end

  # Controllable unix-millisecond clock for the Tempo `"clock"` config key.
  defp fake_clock do
    agent = start_supervised!({Agent, fn -> System.os_time(:millisecond) end}, id: make_ref())
    {fn -> Agent.get(agent, & &1) end, fn ms -> Agent.update(agent, fn _ -> ms end) end}
  end

  defp chain_result(request, block_timestamp) do
    case request do
      %{"method" => "eth_simulateV1"} ->
        [%{"calls" => [RPCShapes.receipt(%{"status" => "0x1"})]}]

      %{"method" => "eth_sendRawTransactionSync", "params" => [raw]} ->
        successful_receipt(raw)

      %{"method" => "eth_getTransactionReceipt"} ->
        RPCShapes.receipt(%{
          "transactionHash" => @tx_hash,
          "blockNumber" => @block_number,
          "status" => "0x1",
          "logs" => []
        })

      %{"method" => "eth_getBlockByNumber"} ->
        %{"number" => @block_number, "timestamp" => hex_quantity(block_timestamp), "transactions" => []}
    end
  end

  defp stub_sponsorship_failure(failure) do
    stub_rpc(fn conn ->
      request = request(conn)

      case failure do
        :rejected ->
          Req.Test.json(conn, %{
            "jsonrpc" => "2.0",
            "id" => request["id"],
            "error" => %{"code" => -38_013, "message" => "execution rejected"}
          })

        :malformed ->
          Req.Test.json(conn, %{"jsonrpc" => "2.0", "id" => request["id"], "unexpected" => true})

        :transport ->
          Req.Test.transport_error(conn, :timeout)
      end
    end)
  end

  defp stub_missing_settlement do
    stub_rpc(fn conn ->
      request = request(conn)

      result =
        case request do
          %{"method" => "eth_sendRawTransactionSync", "params" => [raw]} -> successful_receipt(raw)
          %{"method" => "eth_getTransactionReceipt"} -> nil
        end

      Req.Test.json(conn, %{"jsonrpc" => "2.0", "id" => request["id"], "result" => result})
    end)
  end

  defp stub_reverted_chain do
    stub_rpc(fn conn ->
      request = request(conn)

      "eth_sendRawTransactionSync" = request["method"]
      result = RPCShapes.receipt(%{"transactionHash" => @tx_hash, "status" => "0x0", "logs" => []})
      Req.Test.json(conn, %{"jsonrpc" => "2.0", "id" => request["id"], "result" => result})
    end)
  end

  defp stub_broadcast_failure do
    stub_rpc(fn conn ->
      request = request(conn)
      "eth_sendRawTransactionSync" = request["method"]
      Req.Test.transport_error(conn, :timeout)
    end)
  end

  defp stub_success_without_transfer do
    stub_rpc(fn conn ->
      request = request(conn)

      result =
        case request do
          %{"method" => "eth_sendRawTransactionSync"} ->
            RPCShapes.receipt(%{
              "transactionHash" => @tx_hash,
              "blockNumber" => @block_number,
              "status" => "0x1",
              "logs" => []
            })

          %{"method" => "eth_getTransactionReceipt"} ->
            RPCShapes.receipt(%{
              "transactionHash" => @tx_hash,
              "blockNumber" => @block_number,
              "status" => "0x1",
              "logs" => []
            })

          %{"method" => "eth_getBlockByNumber"} ->
            %{"number" => @block_number, "timestamp" => hex_quantity(System.os_time(:second)), "transactions" => []}
        end

      Req.Test.json(conn, %{"jsonrpc" => "2.0", "id" => request["id"], "result" => result})
    end)
  end

  defp successful_receipt(raw) do
    memo = SubscriptionHelpers.memo_from_transaction(raw)

    RPCShapes.receipt(%{
      "transactionHash" => @tx_hash,
      "blockNumber" => @block_number,
      "status" => "0x1",
      "logs" => [
        SubscriptionHelpers.transfer_log(
          SubscriptionHelpers.token(),
          SubscriptionHelpers.root_address(),
          SubscriptionHelpers.recipient(),
          @subscription_amount,
          memo
        )
      ]
    })
  end

  defp stub_rpc(handler, opts \\ []) do
    Req.Test.stub(__MODULE__, fn conn ->
      request = request(conn)

      if request["method"] == "eth_call" do
        {:ok, key} = Onchain.Address.validate(SubscriptionHelpers.access_address())
        type = Keyword.get(opts, :key_type, 0)
        expiry = Keyword.get(opts, :expiry, 4_000_000_000)
        result = "0x" <> Base.encode16(<<type::256, 0::96, key::binary, expiry::256, 0::256, 0::256>>)
        Req.Test.json(conn, %{"jsonrpc" => "2.0", "id" => request["id"], "result" => result})
      else
        handler.(Plug.Conn.assign(conn, :rpc_request, request))
      end
    end)
  end

  defp request(%{assigns: %{rpc_request: request}}), do: request

  defp request(conn) do
    {:ok, body, _conn} = Plug.Conn.read_body(conn)
    Jason.decode!(body)
  end

  defp subscription(config) do
    SubscriptionHelpers.subscription(method_details: config, subscription_expires: expiry())
  end

  defp config(store) do
    %{
      "rpc_url" => @rpc_url,
      "chain_id" => SubscriptionHelpers.chain_id(),
      "subscription_access_key_private_key" => SubscriptionHelpers.access_private_key(),
      "subscription_nonce" => 0,
      "subscription_gas_limit" => @gas_limit,
      "fee_token" => SubscriptionHelpers.token(),
      "subscription_store" => store,
      "challenge_id" => SubscriptionHelpers.unique_challenge_id(),
      "req_options" => [plug: {Req.Test, __MODULE__}]
    }
  end

  defp sponsored_config(store) do
    Map.merge(config(store), %{
      "fee_payer" => true,
      "fee_payer_private_key" => SubscriptionHelpers.fee_payer_private_key(),
      "fee_token" => SubscriptionHelpers.token(),
      "fee_payer_allowed_fee_tokens" => [SubscriptionHelpers.token()],
      "fee_payer_policy" => %{
        "max_gas" => @gas_limit,
        "max_total_fee" => @max_total_fee
      }
    })
  end

  defp record(subscription, now) do
    %Record{
      subscription_id: "sub_in_flight",
      method: "tempo",
      subscription: subscription,
      method_state: %{
        source: SubscriptionHelpers.root_address(),
        access_key: SubscriptionHelpers.access_address(),
        access_key_type: :secp256k1,
        key_authorization: "0x01"
      },
      billing_anchor: DateTime.shift(now, day: -2),
      last_charged_period: 0,
      reference: @tx_hash,
      timestamp: DateTime.to_iso8601(now),
      in_flight_period: 1,
      in_flight_reference: "renewal:sub_in_flight:1"
    }
  end

  defp expiry do
    DateTime.utc_now()
    |> DateTime.truncate(:second)
    |> DateTime.shift(day: @subscription_duration_days)
    |> DateTime.to_iso8601()
  end

  defp hex_quantity(value), do: "0x" <> String.downcase(Integer.to_string(value, 16))
end
