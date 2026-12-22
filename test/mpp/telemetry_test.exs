defmodule MPP.TelemetryTest do
  use ExUnit.Case, async: false

  alias MPP.Challenge
  alias MPP.Credential
  alias MPP.Demo.Method, as: DemoMethod
  alias MPP.Errors
  alias MPP.Headers
  alias MPP.Intents.Charge
  alias MPP.Intents.Session
  alias MPP.JCS
  alias MPP.Mcp
  alias MPP.Plug, as: PaymentPlug
  alias MPP.Receipt
  alias MPP.Session.ETSStore
  alias MPP.Telemetry
  alias MPP.Tempo.ConCacheStore
  alias MPP.Tempo.Store
  alias MPP.Test.SessionChainState
  alias MPP.Test.SessionSigning
  alias MPP.Test.TelemetryCollector
  alias MPP.Transports.JsonRpc
  alias MPP.Transports.WebSocket
  alias MPP.Verifier

  defmodule MockMethod do
    @moduledoc false
    use MPP.Method

    @impl MPP.Method
    def method_name, do: "mock"

    @impl MPP.Method
    def verify(%{"proof" => "valid"}, charge) do
      {:ok, Receipt.new(method: method_name(), reference: "ref_#{charge.amount}")}
    end

    @impl MPP.Method
    def verify(%{"proof" => "invalid"}, _charge) do
      {:error, Errors.new(:verification_failed, "Invalid proof")}
    end

    @impl MPP.Method
    def verify(_payload, _charge) do
      {:error, Errors.new(:invalid_payload, "Missing proof field")}
    end
  end

  defmodule MockMethodAtomError do
    @moduledoc false
    use MPP.Method

    @impl MPP.Method
    def method_name, do: "mock"

    @impl MPP.Method
    def verify(_payload, _charge), do: {:error, :some_unknown_reason}
  end

  defmodule FullReceiptMethod do
    @moduledoc false
    use MPP.Method

    @impl MPP.Method
    def method_name, do: "mock"

    @impl MPP.Method
    def verify(_payload, _charge) do
      {:ok,
       Receipt.new(
         method: method_name(),
         reference: "ref_full",
         external_id: "order-42",
         subscription_id: "sub-7",
         funding_currency: "0xfunding",
         extensions: %{"network" => "eip155:1"}
       )}
    end
  end

  defmodule MockSessionMethod do
    @moduledoc false
    use MPP.Session.Method

    @impl MPP.Method
    def method_name, do: "mocksession"

    @impl MPP.Method
    def validate_config!(_config), do: :ok
  end

  # Passes the pre-check, then loses the atomic claim to a concurrent request.
  defmodule LostClaimStore do
    @moduledoc false
    @behaviour Store

    @impl true
    def get(_key), do: :not_found

    @impl true
    def put(_key, _value), do: :ok

    @impl true
    def check_and_mark(_key, _value), do: {:error, :already_exists}
  end

  defmodule FailingClaimStore do
    @moduledoc false
    @behaviour Store

    @impl true
    def get(_key), do: :not_found

    @impl true
    def put(_key, _value), do: :ok

    @impl true
    def check_and_mark(_key, _value), do: {:error, :boom}
  end

  @secret_key "telemetry-test-secret-xxxxxxxxxx"
  @realm "api.telemetry.test"

  setup do
    # Supervised rather than `start_link` + a manual stop in `on_exit`: the agent
    # is linked to the test process, so by the time `on_exit` runs it is already
    # dying, and `Process.whereis` could still return a pid whose name had not been
    # unregistered yet — `GenServer.stop` then exited `:noproc` and failed the test.
    start_supervised!(%{id: TelemetryCollector, start: {TelemetryCollector, :start_link, [[]]}})
    :ok = TelemetryCollector.attach()

    on_exit(fn -> TelemetryCollector.detach() end)

    :ok
  end

  defp build_charge(overrides \\ []) do
    {:ok, charge} = Charge.new(Keyword.merge([amount: "1000", currency: "usd"], overrides))
    charge
  end

  defp encode_request(charge) do
    charge
    |> Charge.to_request()
    |> JCS.canonicalize()
    |> Base.url_encode64(padding: false)
  end

  defp future_expires do
    DateTime.utc_now()
    |> DateTime.shift(minute: 5)
    |> DateTime.to_iso8601()
  end

  defp build_credential(opts \\ []) do
    charge = Keyword.get(opts, :charge, build_charge())
    payload = Keyword.get(opts, :payload, %{"proof" => "valid"})

    params = [
      realm: Keyword.get(opts, :realm, @realm),
      method: Keyword.get(opts, :method_name, "mock"),
      intent: "charge",
      request: encode_request(charge),
      expires: Keyword.get(opts, :expires, future_expires())
    ]

    challenge = Challenge.create(params, Keyword.get(opts, :secret_key, @secret_key))
    %Credential{challenge: challenge, payload: payload, source: "did:example:payer"}
  end

  defp verify_opts(overrides \\ []) do
    Keyword.merge(
      [secret_key: @secret_key, realm: @realm, method: MockMethod, charge: build_charge()],
      overrides
    )
  end

  defp plug_config(overrides \\ []) do
    PaymentPlug.init(
      Keyword.merge(
        [
          secret_key: @secret_key,
          realm: @realm,
          method: MockMethod,
          amount: "1000",
          currency: "usd"
        ],
        overrides
      )
    )
  end

  defp assert_event_counts(expected) do
    counts = TelemetryCollector.counts()

    for {event, expected_count} <- expected do
      assert counts[event] == expected_count,
             "expected #{inspect(event)} to fire #{expected_count} time(s), got #{counts[event]}"
    end
  end

  defp refute_sensitive_metadata(event) do
    for {_event, _measurements, metadata} <- TelemetryCollector.metadata_for(event) do
      refute Map.has_key?(metadata, :payload)
      refute Map.has_key?(metadata, :credential)
      refute Map.has_key?(metadata, "payload")
      refute Map.has_key?(metadata, "credential")

      encoded = Jason.encode!(metadata)
      refute String.contains?(encoded, "proof")
      refute String.contains?(encoded, @secret_key)
    end
  end

  describe "verifier happy path telemetry" do
    test "emits verify-start, verify-ok, and receipt exactly once" do
      credential = build_credential()

      assert {:ok, %Receipt{}} = Verifier.verify(credential, verify_opts())

      assert_event_counts([
        {[:mpp, :challenge], 0},
        {[:mpp, :verify, :start], 1},
        {[:mpp, :verify, :ok], 1},
        {[:mpp, :verify, :fail], 0},
        {[:mpp, :receipt], 1}
      ])

      refute_sensitive_metadata([:mpp, :verify, :start])
      refute_sensitive_metadata([:mpp, :verify, :ok])
      refute_sensitive_metadata([:mpp, :receipt])

      [{_event, measurements, metadata}] = TelemetryCollector.metadata_for([:mpp, :verify, :ok])
      assert is_integer(measurements[:duration])
      assert metadata[:challenge_id]
      assert metadata[:method] == "mock"
      assert metadata[:amount] == "1000"
      assert metadata[:payer_source] == "did:example:payer"
    end
  end

  describe "verifier sad path telemetry" do
    test "emits verify-start and verify-fail exactly once" do
      credential = build_credential(payload: %{"proof" => "invalid"})

      assert {:error, %Errors{}} = Verifier.verify(credential, verify_opts())

      assert_event_counts([
        {[:mpp, :challenge], 0},
        {[:mpp, :verify, :start], 1},
        {[:mpp, :verify, :ok], 0},
        {[:mpp, :verify, :fail], 1},
        {[:mpp, :receipt], 0}
      ])

      refute_sensitive_metadata([:mpp, :verify, :fail])

      [{_event, measurements, metadata}] = TelemetryCollector.metadata_for([:mpp, :verify, :fail])
      assert is_integer(measurements[:duration])
      assert metadata[:error_type] =~ "verification-failed"
    end
  end

  describe "plug happy path telemetry" do
    test "emits verify-start, verify-ok, and receipt exactly once" do
      config = plug_config()
      auth_header = build_plug_auth_header(config)

      conn =
        :get
        |> Plug.Test.conn("/premium")
        |> Plug.Conn.put_req_header("authorization", auth_header)
        |> PaymentPlug.call(config)

      refute conn.halted

      assert_event_counts([
        {[:mpp, :challenge], 0},
        {[:mpp, :verify, :start], 1},
        {[:mpp, :verify, :ok], 1},
        {[:mpp, :verify, :fail], 0},
        {[:mpp, :receipt], 1}
      ])
    end
  end

  describe "plug sad path telemetry" do
    test "emits verify-start, verify-fail, and challenge exactly once" do
      config = plug_config()
      entry = hd(config.method_entries)

      challenge =
        Challenge.create(
          [
            realm: config.realm,
            method: "mock",
            intent: "charge",
            request: entry.request,
            expires: future_expires()
          ],
          "wrong-secret-padded-to-32-bytes-xxxxxxxxxxxxxxxx"
        )

      credential = %Credential{challenge: challenge, payload: %{"proof" => "valid"}}
      auth_header = Headers.format_credential(credential)

      conn =
        :get
        |> Plug.Test.conn("/premium")
        |> Plug.Conn.put_req_header("authorization", auth_header)
        |> PaymentPlug.call(config)

      assert conn.status == 402

      assert_event_counts([
        {[:mpp, :challenge], 1},
        {[:mpp, :verify, :start], 1},
        {[:mpp, :verify, :ok], 0},
        {[:mpp, :verify, :fail], 1},
        {[:mpp, :receipt], 0}
      ])

      refute_sensitive_metadata([:mpp, :challenge])
    end

    test "no credential emits challenge only" do
      config = plug_config()

      conn =
        :get
        |> Plug.Test.conn("/premium")
        |> PaymentPlug.call(config)

      assert conn.status == 402

      assert_event_counts([
        {[:mpp, :challenge], 1},
        {[:mpp, :verify, :start], 0},
        {[:mpp, :verify, :ok], 0},
        {[:mpp, :verify, :fail], 0},
        {[:mpp, :receipt], 0}
      ])
    end
  end

  describe "charge_from_challenge/1" do
    test "decodes amount and currency from challenge request" do
      charge = build_charge(amount: "2500", currency: "eur")
      credential = build_credential(charge: charge)

      assert %Charge{amount: "2500", currency: "eur"} =
               Telemetry.charge_from_challenge(credential.challenge)
    end

    test "returns nil for malformed request blobs" do
      challenge = %Challenge{
        id: "ch-bad",
        realm: @realm,
        method: "mock",
        intent: "charge",
        request: "not-valid-base64url"
      }

      assert Telemetry.charge_from_challenge(challenge) == nil
    end
  end

  describe "telemetry helpers" do
    test "event_names lists all lifecycle events" do
      assert Telemetry.event_names() == [
               [:mpp, :challenge],
               [:mpp, :verify, :start],
               [:mpp, :verify, :ok],
               [:mpp, :verify, :fail],
               [:mpp, :receipt]
             ]
    end

    test "challenge and receipt helpers accept default charge and extra args" do
      credential = build_credential()
      charge = build_charge()
      receipt = Receipt.new(method: "mock", reference: "ref_direct")

      assert :ok = Telemetry.challenge(credential.challenge)
      assert :ok = Telemetry.challenge(credential.challenge, charge, %{source: :test})

      bad_challenge = %Challenge{
        id: "ch-bad",
        realm: @realm,
        method: "mock",
        intent: "charge",
        request: "not-valid-base64url"
      }

      assert :ok = Telemetry.challenge(bad_challenge)

      start_time = Telemetry.verify_start(credential)
      assert :ok = Telemetry.verify_ok(credential, charge, start_time)
      assert :ok = Telemetry.receipt(credential, receipt)
      assert :ok = Telemetry.receipt(credential, receipt, charge, %{tag: :direct})
    end

    test "verify_fail records atom error reasons" do
      credential = build_credential()

      start_time = Telemetry.verify_start(credential, build_charge())
      assert :ok = Telemetry.verify_fail(credential, build_charge(), start_time, :some_unknown_reason)

      [{_event, _measurements, metadata}] = TelemetryCollector.metadata_for([:mpp, :verify, :fail])
      assert metadata[:error_reason] == :some_unknown_reason
    end
  end

  describe "verifier atom error telemetry" do
    test "maps unexpected method errors to verify-fail metadata" do
      credential = build_credential()

      assert {:error, %Errors{}} =
               Verifier.verify(credential, verify_opts(method: MockMethodAtomError))

      [{_event, _measurements, metadata}] = TelemetryCollector.metadata_for([:mpp, :verify, :fail])
      assert metadata[:error_type] == "https://paymentauth.org/problems/internal-payment-error"
    end
  end

  describe "plug method unsupported telemetry" do
    test "emits verify-start and verify-fail without verifier" do
      config = plug_config()
      entry = hd(config.method_entries)

      challenge =
        Challenge.create(
          [
            realm: config.realm,
            method: "unknownmethod",
            intent: "charge",
            request: entry.request,
            expires: future_expires()
          ],
          config.secret_key
        )

      credential = %Credential{challenge: challenge, payload: %{"proof" => "valid"}}
      auth_header = Headers.format_credential(credential)

      conn =
        :get
        |> Plug.Test.conn("/premium")
        |> Plug.Conn.put_req_header("authorization", auth_header)
        |> PaymentPlug.call(config)

      assert conn.status == 400

      assert_event_counts([
        {[:mpp, :challenge], 0},
        {[:mpp, :verify, :start], 1},
        {[:mpp, :verify, :fail], 1}
      ])
    end
  end

  describe "plug replay dedup telemetry" do
    test "emits verify-start and verify-fail before verifier on replay" do
      cache_name = :"telemetry_replay_#{System.unique_integer([:positive])}"
      start_supervised!({ConCacheStore, name: cache_name})
      config = plug_config(store: {ConCacheStore, name: cache_name})
      auth_header = build_plug_auth_header(config)

      first_conn =
        :get
        |> Plug.Test.conn("/premium")
        |> Plug.Conn.put_req_header("authorization", auth_header)
        |> PaymentPlug.call(config)

      refute first_conn.halted

      second_conn =
        :get
        |> Plug.Test.conn("/premium")
        |> Plug.Conn.put_req_header("authorization", auth_header)
        |> PaymentPlug.call(config)

      assert second_conn.status == 402

      assert TelemetryCollector.count([:mpp, :verify, :start]) == 2
      assert TelemetryCollector.count([:mpp, :verify, :fail]) == 1
      assert TelemetryCollector.count([:mpp, :verify, :ok]) == 1
    end
  end

  describe "receipt event follows the single-use claim" do
    for transport <- [:plug, :mcp, :json_rpc, :websocket] do
      @transport transport

      test "#{transport}: an accepted payment emits exactly one receipt event, its replay none" do
        cache_name = :"telemetry_claim_#{System.unique_integer([:positive])}"
        start_supervised!({ConCacheStore, name: cache_name})
        config = plug_config(store: {ConCacheStore, name: cache_name})
        credential = config |> build_plug_auth_header() |> parse_credential!()

        assert :accepted = pay(@transport, config, credential)
        assert TelemetryCollector.count([:mpp, :receipt]) == 1

        assert {:rejected, "invalid-challenge"} = pay(@transport, config, credential)
        assert TelemetryCollector.count([:mpp, :receipt]) == 1
        assert TelemetryCollector.count([:mpp, :verify, :ok]) == 1
      end

      for {store, problem} <- [{LostClaimStore, "invalid-challenge"}, {FailingClaimStore, "internal-payment-error"}] do
        @store store
        @problem problem

        test "#{transport}: a verified credential rejected by #{inspect(store)} emits no receipt event" do
          config = plug_config(store: @store)
          credential = config |> build_plug_auth_header() |> parse_credential!()

          assert {:rejected, @problem} = pay(@transport, config, credential)

          # Verification itself succeeded; only the claim was refused.
          assert TelemetryCollector.count([:mpp, :verify, :ok]) == 1
          assert TelemetryCollector.count([:mpp, :verify, :fail]) == 0
          assert TelemetryCollector.count([:mpp, :receipt]) == 0
        end
      end
    end
  end

  describe "receipt event metadata" do
    test "carries the receipt's optional fields" do
      credential = build_credential(payload: %{"signature" => "0xsecretsig", "proof" => "secretproof"})
      assert {:ok, %Receipt{}} = Verifier.verify(credential, verify_opts(method: FullReceiptMethod))

      assert [{_event, _measurements, metadata}] = TelemetryCollector.metadata_for([:mpp, :receipt])
      assert metadata.receipt_reference == "ref_full"
      assert metadata.external_id == "order-42"
      assert metadata.subscription_id == "sub-7"
      assert metadata.funding_currency == "0xfunding"
      assert metadata.extensions == %{"network" => "eip155:1"}

      refute_sensitive_metadata([:mpp, :receipt])
      refute inspect(metadata) =~ "secretsig"
      refute inspect(metadata) =~ "secretproof"
    end

    test "omits a non-string external_id that a method echoed from the credential payload" do
      payload = %{"token" => "demo-token", "externalId" => %{"proof" => "marker"}}
      credential = build_credential(method_name: "demo", payload: payload)

      assert {:ok, %Receipt{external_id: %{"proof" => "marker"}}} =
               Verifier.verify(credential, verify_opts(method: DemoMethod))

      assert [{_event, _measurements, metadata}] = TelemetryCollector.metadata_for([:mpp, :receipt])
      refute Map.has_key?(metadata, :external_id)
      refute inspect(metadata) =~ "marker"
    end

    test "omits optional string fields that are empty or not strings" do
      for value <- [%{"proof" => "marker"}, ["marker"], :marker, 1, ""] do
        receipt = %Receipt{
          method: "mock",
          reference: "ref",
          external_id: value,
          subscription_id: value,
          funding_currency: value
        }

        assert :ok = Telemetry.receipt(build_credential(), receipt)
      end

      events = TelemetryCollector.metadata_for([:mpp, :receipt])
      assert length(events) == 5

      for {_event, _measurements, metadata} <- events,
          key <- [:external_id, :subscription_id, :funding_currency] do
        refute Map.has_key?(metadata, key)
      end
    end

    test "keeps scalar extensions and drops nested values and sensitive keys" do
      safe = %{
        "action" => "voucher",
        "intent" => "session",
        "channelId" => "0xchannel",
        "challengeId" => "ch-1",
        "acceptedCumulative" => "100",
        "spent" => "50",
        "units" => 1,
        "txHash" => "0xtx",
        "final" => true
      }

      unsafe = %{
        "proof" => "marker",
        "signature" => "marker",
        "presenterSignature" => "marker",
        "payload" => "marker",
        "clientSecret" => "marker",
        "accessToken" => "marker",
        "credential" => "marker",
        "authorization" => "marker",
        "details" => %{"note" => "marker"},
        "list" => ["marker"],
        "missing" => nil,
        atom_key: "marker"
      }

      receipt = Receipt.new(method: "mock", reference: "ref", extensions: Map.merge(safe, unsafe))
      assert :ok = Telemetry.receipt(build_credential(), receipt)
      assert :ok = Telemetry.receipt(build_credential(), %{receipt | extensions: unsafe})

      # The collector returns the newest event first.
      assert [{_, _, only_unsafe}, {_, _, mixed}] = TelemetryCollector.metadata_for([:mpp, :receipt])
      assert mixed.extensions == safe
      refute Map.has_key?(only_unsafe, :extensions)
    end

    test "omits absent optional fields" do
      assert {:ok, %Receipt{}} = Verifier.verify(build_credential(), verify_opts())

      assert [{_event, _measurements, metadata}] = TelemetryCollector.metadata_for([:mpp, :receipt])

      for key <- [:external_id, :subscription_id, :funding_currency, :extensions] do
        refute Map.has_key?(metadata, key)
      end
    end

    test "exposes the session action and balances without the voucher signature" do
      channel_id = "0x5db832ef1f06a767e0561f2fe53231240f8804895a21d5804ddb15b329c73c5e"
      escrow = "0x4d50500000000000000000000000000000000000"
      signature = SessionSigning.sign_voucher(channel_id, 80, escrow, 42_431)
      {credential, opts} = session_open(channel_id, escrow, signature)

      assert {:ok, %Receipt{}} = Verifier.verify(credential, opts)

      assert [{_event, _measurements, metadata}] = TelemetryCollector.metadata_for([:mpp, :receipt])
      assert metadata.intent == "session"

      assert %{
               "action" => "open",
               "acceptedCumulative" => "80",
               "spent" => "50",
               "units" => 1,
               "txHash" => "0xopentx"
             } = metadata.extensions

      refute_sensitive_metadata([:mpp, :receipt])
      refute inspect(metadata) =~ String.trim_leading(signature, "0x")
      refute inspect(metadata) =~ "76abcd"
    end
  end

  defp session_open(channel_id, escrow, signature) do
    store_name = :"#{__MODULE__}.#{System.unique_integer([:positive])}"
    start_supervised!(ETSStore.child_spec(name: store_name))
    token = "0x3333333333333333333333333333333333333333"

    {:ok, session} =
      Session.new(
        amount: "50",
        currency: token,
        recipient: "0x2222222222222222222222222222222222222222",
        suggested_deposit: "1000"
      )

    request = session |> Session.to_request() |> JCS.canonicalize() |> Base.url_encode64(padding: false)

    challenge =
      Challenge.create(
        [realm: @realm, method: "mocksession", intent: "session", request: request, expires: future_expires()],
        @secret_key
      )

    payload = %{
      "action" => "open",
      "type" => "transaction",
      "channelId" => channel_id,
      "transaction" => "0x76abcd",
      "cumulativeAmount" => "80",
      "signature" => signature
    }

    method_config = %{
      "session_store" => {ETSStore, [name: store_name]},
      "verify_open" => fn _payload, _opts ->
        {:ok,
         %{
           deposit: 1_000,
           settled: 0,
           close_requested: false,
           finalized: false,
           opening_commitment: <<0::256>>,
           tx_hash: "0xopentx"
         }}
      end,
      "verify_channel_state" => &SessionChainState.mirror/2,
      "payer" => "0x1111111111111111111111111111111111111111",
      "token" => token,
      "escrowContract" => escrow,
      "chainId" => 42_431,
      "authorizedSigner" => SessionSigning.signer_address()
    }

    {%Credential{challenge: challenge, payload: payload},
     verify_opts(method: MockSessionMethod, charge: session, method_config: method_config)}
  end

  defp parse_credential!(auth_header) do
    {:ok, credential} = Headers.parse_credential(auth_header)
    credential
  end

  defp pay(:plug, config, credential) do
    conn =
      :get
      |> Plug.Test.conn("/premium")
      |> Plug.Conn.put_req_header("authorization", Headers.format_credential(credential))
      |> PaymentPlug.call(config)

    if conn.halted, do: {:rejected, problem(Jason.decode!(conn.resp_body))}, else: :accepted
  end

  defp pay(:mcp, config, credential) do
    request = %{"jsonrpc" => "2.0", "id" => 1, "method" => "tools/call", "params" => %{}}
    request = Map.update!(request, "params", &Mcp.attach_credential(&1, credential))
    json_rpc_outcome(Mcp.call(request, config, fn _request -> %{"paid" => true} end))
  end

  defp pay(:json_rpc, config, credential) do
    request = JsonRpc.attach_credential(%{"jsonrpc" => "2.0", "id" => 1, "method" => "paid"}, credential)
    json_rpc_outcome(JsonRpc.call(request, config, fn _request -> %{"paid" => true} end))
  end

  # The error frame carries only the problem title.
  defp pay(:websocket, config, credential) do
    session = %WebSocket{config: config, handler: fn _request -> %{"paid" => true} end}
    frame = %{"type" => "credential", "credential" => Headers.format_credential(credential)}

    case WebSocket.handle_frame(frame, session) do
      {%{status: :authorized}, [%{"type" => "receipt"}]} ->
        :accepted

      {%{status: :open}, [%{"type" => "error", "error" => title}]} ->
        {:rejected, title |> String.downcase() |> String.replace(" ", "-")}
    end
  end

  defp json_rpc_outcome(%{"result" => %{"paid" => true}}), do: :accepted
  defp json_rpc_outcome(%{"error" => %{"data" => %{"problem" => problem}}}), do: {:rejected, problem(problem)}

  defp problem(%{"type" => type}), do: String.replace_prefix(type, "https://paymentauth.org/problems/", "")

  defp build_plug_auth_header(config) do
    entry = hd(config.method_entries)

    challenge =
      Challenge.create(
        [
          realm: config.realm,
          method: entry.method.method_name(),
          intent: "charge",
          request: entry.request,
          expires: future_expires()
        ],
        config.secret_key
      )

    credential = %Credential{challenge: challenge, payload: %{"proof" => "valid"}}
    Headers.format_credential(credential)
  end
end
