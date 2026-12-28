defmodule MPP.PlugTest do
  use ExUnit.Case, async: true

  alias MPP.Challenge
  alias MPP.Challenge.Meta, as: ChallengeMeta
  alias MPP.Client.Transport.HTTP
  alias MPP.Credential
  # --- Mock Methods ---
  alias MPP.Errors
  alias MPP.Headers
  alias MPP.Intents.Charge
  alias MPP.Intents.Session
  alias MPP.Methods.Tempo
  alias MPP.Plug, as: PaymentPlug
  alias MPP.Receipt
  alias MPP.Session.ETSStore
  alias MPP.Tempo.ConCacheStore
  alias MPP.Test.InternalPaymentError
  alias MPP.Test.SessionSigning
  alias MPP.Test.SubscriptionHelpers
  alias MPP.Test.TempoMemoryStore
  alias MPP.Transports.JsonRpc

  defmodule MockMethod do
    @moduledoc false
    use MPP.Method

    @impl MPP.Method
    def method_name, do: "mock"

    @impl MPP.Method
    def verify(%{"proof" => "valid"}, charge) do
      {:ok, Receipt.new(method: method_name(), reference: "ref_#{charge.amount}")}
    end

    def verify(%{"proof" => "observed"}, charge) do
      send(self(), :method_verified)
      verify(%{"proof" => "valid"}, charge)
    end

    def verify(%{"proof" => "invalid"}, _charge) do
      {:error, Errors.new(:verification_failed, "Invalid proof")}
    end

    def verify(%{"proof" => "pending"}, _charge) do
      {:error, :verification_failed |> Errors.new("Pending") |> Errors.put_retry_after(1)}
    end

    def verify(%{"proof" => "custom"}, _charge) do
      {:error, :verification_failed |> Errors.new("Pending") |> Errors.put_hint("Review the pending transaction.")}
    end

    def verify(%{"proof" => "internal"}, _charge) do
      {:error, Errors.new(:internal_payment_error, "private-db-marker-plug")}
    end

    def verify(%{"proof" => "capacity"}, _charge) do
      error =
        :sponsor_capacity_exhausted
        |> Errors.new("Sponsor capacity is temporarily unavailable")
        |> Errors.put_retry_after(17)

      {:error, error}
    end

    def verify(_payload, _charge) do
      {:error, Errors.new(:invalid_payload, "Missing proof field")}
    end
  end

  defmodule MockMethodWithDetails do
    @moduledoc false
    use MPP.Method

    @impl MPP.Method
    def method_name, do: "mockdetails"

    @impl MPP.Method
    def verify(%{"proof" => _}, charge) do
      {:ok, Receipt.new(method: method_name(), reference: "ref_#{charge.amount}")}
    end

    def verify(_payload, _charge) do
      {:error, Errors.new(:invalid_payload, "Missing proof")}
    end

    @impl MPP.Method
    def challenge_method_details(_charge) do
      %{"networkId" => "net_test", "paymentMethodTypes" => ["card"]}
    end
  end

  defmodule MockMethodPassThroughDetails do
    @moduledoc false
    use MPP.Method

    @impl MPP.Method
    def method_name, do: "mockpassthrough"

    @impl MPP.Method
    def verify(_payload, _charge), do: {:error, Errors.new(:invalid_payload, "unused")}

    @impl MPP.Method
    def challenge_method_details(charge), do: charge.method_details
  end

  defmodule MockMethodStringKeyDetails do
    @moduledoc false
    use MPP.Method

    @impl MPP.Method
    def method_name, do: "mockstringkeys"

    @impl MPP.Method
    def verify(_payload, _charge), do: {:error, Errors.new(:invalid_payload, "unused")}

    @impl MPP.Method
    def challenge_method_details(charge), do: Map.new(charge.method_details, fn {k, v} -> {to_string(k), v} end)
  end

  defmodule MockMethodUnexpectedError do
    @moduledoc false
    use MPP.Method

    @impl MPP.Method
    def method_name, do: "mockunexpected"

    @impl MPP.Method
    def verify(_payload, _charge) do
      {:error, :some_unknown_reason}
    end
  end

  defmodule ErroringReplayStore do
    @moduledoc false
    @behaviour MPP.Tempo.Store

    @impl true
    def get(_key), do: {:error, :boom}

    @impl true
    def put(_key, _value), do: {:error, :boom}

    @impl true
    def check_and_mark(_key, _value), do: {:error, :boom}
  end

  defmodule MockMethodBadName do
    @moduledoc false
    use MPP.Method

    # Deliberately outside the method-identifier grammar `1*LOWERALPHA` to
    # exercise init-time rejection.
    @impl MPP.Method
    def method_name, do: "Mock_bad"

    @impl MPP.Method
    def verify(_payload, _charge) do
      {:error, Errors.new(:invalid_payload, "never reached")}
    end
  end

  defmodule MockMethodB do
    @moduledoc false
    use MPP.Method

    @impl MPP.Method
    def method_name, do: "mockb"

    @impl MPP.Method
    def verify(%{"token" => "valid"}, charge) do
      {:ok, Receipt.new(method: method_name(), reference: "ref_b_#{charge.amount}")}
    end

    def verify(_payload, _charge) do
      {:error, Errors.new(:invalid_payload, "Missing token field")}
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

  defmodule MockTempoMethod do
    # --- Helpers ---
    @moduledoc false
    use MPP.Method

    @impl MPP.Method
    def method_name, do: "tempo"

    @impl MPP.Method
    def verify(%{"proof" => "valid"}, _charge) do
      {:ok, Receipt.new(method: method_name(), reference: "tempo_ref")}
    end

    def verify(_payload, _charge) do
      {:error, Errors.new(:invalid_payload, "Missing proof")}
    end
  end

  @secret_key "test-secret-key-for-plug-xxxxxxx"
  @session_channel_id "0x5db832ef1f06a767e0561f2fe53231240f8804895a21d5804ddb15b329c73c5e"
  @session_escrow "0x4d50500000000000000000000000000000000000"
  @session_payer SubscriptionHelpers.fee_payer_address()
  @session_recipient "0x2222222222222222222222222222222222222222"
  @session_token "0x3333333333333333333333333333333333333333"
  @base_opts [
    secret_key: @secret_key,
    realm: "api.test.com",
    method: MockMethod,
    amount: "1000",
    currency: "usd",
    # Dedup is on by default now (resolves to the app-started shared ConCacheStore).
    # These tests opt out (`store: false`) so the global default store doesn't carry
    # credentials across this async suite; dedup is covered by the "shared replay
    # store" describe (which passes an explicit isolated store) and the default-on
    # assertions in "init/1".
    store: false
  ]

  defp init_config(overrides \\ []) do
    @base_opts
    |> Keyword.merge(overrides)
    |> PaymentPlug.init()
  end

  defp call_plug(conn, config) do
    PaymentPlug.call(conn, config)
  end

  defp send_success(conn), do: Plug.Conn.send_resp(conn, 200, "ok")

  # Returns the first (or only) method entry from config.
  defp first_entry(config), do: hd(config.method_entries)

  defp expires_for(config) do
    DateTime.utc_now()
    |> DateTime.shift(second: config.expires_in)
    |> DateTime.to_iso8601()
  end

  # Builds a valid credential for the given config's first method entry.
  defp body_reader_parsers do
    Plug.Parsers.init(parsers: [:json], json_decoder: Jason, body_reader: {MPP.BodyReader, :read_body, []})
  end

  defp add_req_header(conn, name, value), do: %{conn | req_headers: conn.req_headers ++ [{name, value}]}

  defp build_authorization_header(config, payload \\ %{"proof" => "valid"}) do
    build_authorization_header_for_entry(config, first_entry(config), payload)
  end

  # Builds a valid credential for a specific method entry.
  defp build_authorization_header_for_entry(config, entry, payload) do
    params =
      [
        realm: config.realm,
        method: entry.method.method_name(),
        intent: config.intent,
        request: entry.request,
        expires: expires_for(config)
      ]

    params = if config.digest, do: Keyword.put(params, :digest, config.digest), else: params
    params = if config.opaque, do: Keyword.put(params, :opaque, config.opaque), else: params

    params =
      if config.requires_auth, do: Keyword.put(params, :header, Challenge.payment_authorization_header()), else: params

    challenge = Challenge.create(params, config.secret_key)

    credential = %Credential{challenge: challenge, payload: payload}
    Headers.format_credential(credential)
  end

  # Builds a credential with an expires field.
  defp build_authorization_header_with_expires(config, expires_in) do
    entry = first_entry(config)

    expires =
      DateTime.utc_now()
      |> DateTime.shift(second: expires_in)
      |> DateTime.to_iso8601()

    # --- init/1 (single-method, backwards compat) ---
    challenge =
      Challenge.create(
        [
          realm: config.realm,
          method: entry.method.method_name(),
          intent: config.intent,
          request: entry.request,
          expires: expires
        ],
        config.secret_key
      )

    credential = %Credential{challenge: challenge, payload: %{"proof" => "valid"}}
    Headers.format_credential(credential)
  end

  defp decode_json_body(conn) do
    Jason.decode!(conn.resp_body)
  end

  defp get_resp_header(conn, header) do
    case Plug.Conn.get_resp_header(conn, header) do
      [value | _] -> value
      [] -> nil
    end
  end

  defp get_all_resp_headers(conn, header) do
    Plug.Conn.get_resp_header(conn, header)
  end

  defp start_replay_store! do
    cache_name = :"#{__MODULE__}.#{System.unique_integer([:positive])}"
    start_supervised!({ConCacheStore, name: cache_name})
    {ConCacheStore, name: cache_name}
  end

  describe "init/1" do
    test "returns Config struct with valid opts" do
      config = init_config()
      assert %PaymentPlug.Config{} = config
      assert config.secret_key == @secret_key
      assert config.realm == "api.test.com"

      assert [%PaymentPlug.MethodEntry{} = entry] = config.method_entries
      assert entry.method == MockMethod
      assert %Charge{amount: "1000", currency: "usd"} = entry.charge
      assert is_binary(entry.request)
    end

    test "hands challenge_method_details only the method config" do
      for method <- [MockMethodPassThroughDetails, MockMethodStringKeyDetails] do
        config =
          PaymentPlug.init(
            secret_key: @secret_key,
            realm: "api.test.com",
            method: method,
            amount: "1000",
            currency: "usd",
            expires_in: 120,
            method_config: %{"network" => "testnet"}
          )

        [entry] = config.method_entries
        expected = %{"network" => "testnet", "expires_in" => 120}
        assert entry.charge.method_details == expected

        request = entry.request |> Base.url_decode64!(padding: false) |> Jason.decode!()
        assert request["methodDetails"] == expected
      end
    end

    test "raises on missing required opts" do
      assert_raise ArgumentError, ~r/:secret_key/, fn ->
        PaymentPlug.init(realm: "x", method: MockMethod, amount: "1", currency: "usd")
      end

      assert_raise ArgumentError, ~r/:method/, fn ->
        PaymentPlug.init(secret_key: "x-xxxxxxxxxxxxxxxxxxxxxxxxxxxxxx", realm: "x", amount: "1", currency: "usd")
      end
    end

    test "rejects a secret key shorter than 32 bytes" do
      base = [realm: "x", method: MockMethod, amount: "1", currency: "usd"]

      for key <- ["", "x", String.duplicate("k", 31), :not_a_binary] do
        assert_raise ArgumentError, ~r/secret key must be a binary of at least 32 bytes/, fn ->
          PaymentPlug.init([secret_key: key] ++ base)
        end

        assert_raise ArgumentError, ~r/secret key must be/, fn -> MPP.Mcp.init([secret_key: key] ++ base) end
        assert_raise ArgumentError, ~r/secret key must be/, fn -> JsonRpc.init([secret_key: key] ++ base) end
      end

      key = String.duplicate("k", 32)
      assert %PaymentPlug.Config{secret_key: ^key} = PaymentPlug.init([secret_key: key] ++ base)
    end

    test "accepts optional fields" do
      config =
        init_config(
          recipient: "acct_123",
          description: "Premium",
          expires_in: 300,
          digest: "sha-256=X48E9qOokqqrvdts8nOJRJN3OWDUoyWxBf7kbu9DBPE",
          opaque: "eyJ0ZXN0Ijp0cnVlfQ"
        )

      entry = first_entry(config)
      assert entry.charge.recipient == "acct_123"
      assert entry.charge.description == "Premium"
      assert config.expires_in == 300
      assert config.digest == "sha-256=X48E9qOokqqrvdts8nOJRJN3OWDUoyWxBf7kbu9DBPE"
      assert config.opaque == "eyJ0ZXN0Ijp0cnVlfQ"
    end

    test "optional fields use secure defaults" do
      # store: nil overrides the suite-wide opt-out to observe the true default —
      # replay protection is on by default, resolving an unconfigured store to the
      # app-started ConCacheStore (issue #7).
      config = init_config(store: nil)
      assert config.expires_in == 300
      assert config.digest == nil
      assert config.opaque == nil
      assert config.requires_auth == false
      assert config.store == ConCacheStore
      assert first_entry(config).charge.recipient == nil
    end

    test "store: false explicitly opts out of the default replay store" do
      config = init_config(store: false)
      assert config.store == nil
    end

    test "raises when the configured store is not atomic (missing check_and_mark/2)" do
      defmodule GetPutOnlyStore do
        @moduledoc false
        def get(_key), do: :not_found
        def put(_key, _value), do: :ok
      end

      assert_raise ArgumentError, ~r/check_and_mark/, fn ->
        init_config(store: GetPutOnlyStore)
      end
    end

    test "raises at init when ConCacheStore opts is not a keyword list" do
      assert_raise ArgumentError, ~r/must be a keyword list/, fn ->
        init_config(store: {ConCacheStore, [1, 2, 3]})
      end
    end

    test "accepts optional shared replay store" do
      store = {ConCacheStore, name: :plug_replay_test}
      config = init_config(store: store)

      assert config.store == store
    end

    test "raises when expires_in is not a positive integer" do
      for expires_in <- [0, -1, "300"] do
        assert_raise ArgumentError, ~r/:expires_in must be a positive integer/, fn ->
          init_config(expires_in: expires_in)
        end
      end
    end

    test "merges method_details from challenge_method_details callback" do
      config = init_config(method: MockMethodWithDetails)
      assert first_entry(config).charge.method_details == %{"networkId" => "net_test", "paymentMethodTypes" => ["card"]}
    end

    test "pre-encodes request as base64url JSON" do
      config = init_config()
      {:ok, json} = Base.url_decode64(first_entry(config).request, padding: false)
      {:ok, map} = Jason.decode(json)
      assert map["amount"] == "1000"
      assert map["currency"] == "usd"
    end
  end

  describe "ordered charge currencies" do
    # docs.tempo.xyz/guide/ousd prints the lowercase account; challenges use the
    # EIP-55 form from viem/mppx (`tokens.ousd`).
    @ousd_docs "0x20c0000000000000000000006a37da5c996874be"
    @ousd "0x20c0000000000000000000006a37DA5C996874BE"
    @path_usd "0x20c0000000000000000000000000000000000000"

    test "Tempo and EVM expand currencies in both option forms, in caller order" do
      for method <- [Tempo, MPP.Methods.EVM], multi? <- [false, true] do
        entry = [
          method: method,
          amount: "100",
          currencies: [@path_usd, @ousd],
          method_config: %{"rpc_url" => "https://rpc.example", "chain_id" => 42_431}
        ]

        options = if multi?, do: [methods: [entry]], else: entry
        config = PaymentPlug.init([secret_key: @secret_key, realm: "api.test.com"] ++ options)
        conn = PaymentPlug.call(Plug.Test.conn(:get, "/paid"), config)
        assert conn.status == 402

        challenges =
          Enum.map(Plug.Conn.get_resp_header(conn, "www-authenticate"), fn header ->
            {:ok, challenge} = Headers.parse_challenge(header)
            challenge.request |> Base.url_decode64!(padding: false) |> Jason.decode!()
          end)

        assert Enum.map(challenges, & &1["currency"]) == [@path_usd, @ousd]
        assert Enum.map(challenges, & &1["amount"]) == ["100", "100"]
      end
    end

    test "Tempo refuses MACH and machineUSD charge currencies at boot" do
      for chain <- [4217, 42_431],
          deployment <- MPP.Methods.Tempo.MachineToken.deployments(chain),
          currencies <- [[currency: deployment.token], [currencies: [@path_usd, deployment.token]]] do
        opts = [
          secret_key: @secret_key,
          realm: "api.test.com",
          method: Tempo,
          amount: "100",
          method_config: %{"rpc_url" => "https://rpc.example", "chain_id" => chain}
        ]

        assert_raise ArgumentError, ~r/machine_token_enabled/, fn -> PaymentPlug.init(opts ++ currencies) end
      end
    end

    test "Tempo defaults are chain-aware and explicit currency restricts offers" do
      for {chain, currencies} <- [
            {4217, [@ousd, "0x20C000000000000000000000b9537d11c60E8b50"]},
            {42_431, [@ousd, @path_usd]}
          ] do
        opts = [
          secret_key: @secret_key,
          realm: "api.test.com",
          method: Tempo,
          amount: "100",
          method_config: %{"rpc_url" => "https://rpc.example", "chain_id" => chain}
        ]

        assert Enum.map(PaymentPlug.init(opts).method_entries, & &1.charge.currency) == currencies
        assert [%{charge: %{currency: @path_usd}}] = PaymentPlug.init(opts ++ [currency: @path_usd]).method_entries
      end

      assert Onchain.Address.equal?(@ousd, @ousd_docs)
      assert Tempo.default_currencies(4217) == [@ousd, "0x20C000000000000000000000b9537d11c60E8b50"]
    end

    test "repeated addresses collapse case-insensitively and keep the first spelling" do
      config =
        PaymentPlug.init(
          secret_key: @secret_key,
          realm: "api.test.com",
          method: Tempo,
          amount: "100",
          currencies: [@ousd_docs, @ousd, @path_usd, @path_usd],
          method_config: %{"rpc_url" => "https://rpc.example", "chain_id" => 42_431}
        )

      assert Enum.map(config.method_entries, & &1.charge.currency) == [@ousd_docs, @path_usd]
    end

    test "invalid, conflicting and non-charge currencies fail at init" do
      base = [
        secret_key: @secret_key,
        realm: "api.test.com",
        method: Tempo,
        amount: "100",
        method_config: %{"rpc_url" => "https://rpc.example"}
      ]

      for opts <- [
            [currencies: []],
            [currencies: "usd"],
            [currencies: [nil]],
            [currencies: [@ousd], currency: @path_usd],
            [currencies: [@ousd], intent: "session"],
            [currencies: [@ousd], intent: "subscription"]
          ] do
        assert_raise ArgumentError, fn -> PaymentPlug.init(base ++ opts) end
      end
    end

    test "same-named entries select by the whole request in HTTP and JSON-RPC" do
      config =
        PaymentPlug.init(
          secret_key: @secret_key,
          realm: "api.test.com",
          store: false,
          methods: [
            [method: MockMethod, amount: "1000", currency: "usd"],
            [method: MockMethod, amount: "500", currency: "eur"],
            [method: MockMethod, amount: "750", currency: "eur"]
          ]
        )

      for entry <- config.method_entries do
        auth = build_authorization_header_for_entry(config, entry, %{"proof" => "valid"})

        conn =
          :get |> Plug.Test.conn("/paid") |> Plug.Conn.put_req_header("authorization", auth) |> PaymentPlug.call(config)

        refute conn.halted
        assert conn.assigns.mpp_receipt.reference == "ref_#{entry.charge.amount}"
        {:ok, credential} = Headers.parse_credential(auth)
        request = JsonRpc.attach_credential(%{"jsonrpc" => "2.0", "id" => 1, "method" => "paid"}, credential)
        response = MPP.Transports.JsonRpc.Adapter.call(request, config, fn _ -> %{"paid" => true} end, :root)
        assert response["result"] == %{"paid" => true}
      end

      entry = List.last(config.method_entries)
      foreign = %{entry | request: Base.url_encode64(~s({"amount":"1","currency":"eur"}), padding: false)}
      auth = build_authorization_header_for_entry(config, foreign, %{"proof" => "valid"})

      conn =
        :get |> Plug.Test.conn("/paid") |> Plug.Conn.put_req_header("authorization", auth) |> PaymentPlug.call(config)

      assert conn.status == 402
      refute Map.has_key?(conn.assigns, :mpp_receipt)
    end
  end

  describe "init/1 multi-method" do
    test "returns Config with multiple MethodEntry structs" do
      config =
        PaymentPlug.init(
          secret_key: @secret_key,
          realm: "api.test.com",
          methods: [
            [method: MockMethod, amount: "1000", currency: "usd"],
            [method: MockMethodB, amount: "500", currency: "usd"]
          ]
        )

      assert %PaymentPlug.Config{} = config
      assert [_, _] = config.method_entries

      [entry_a, entry_b] = config.method_entries
      assert entry_a.method == MockMethod
      assert entry_a.charge.amount == "1000"
      assert entry_b.method == MockMethodB
      assert entry_b.charge.amount == "500"
    end

    test "each entry has independent request encoding" do
      config =
        PaymentPlug.init(
          secret_key: @secret_key,
          realm: "api.test.com",
          methods: [
            [method: MockMethod, amount: "1000", currency: "usd"],
            [method: MockMethodB, amount: "500", currency: "eur"]
          ]
        )

      [entry_a, entry_b] = config.method_entries
      refute entry_a.request == entry_b.request

      {:ok, json_a} = Base.url_decode64(entry_a.request, padding: false)
      {:ok, map_a} = Jason.decode(json_a)
      assert map_a["amount"] == "1000"
      assert map_a["currency"] == "usd"

      {:ok, json_b} = Base.url_decode64(entry_b.request, padding: false)
      {:ok, map_b} = Jason.decode(json_b)
      assert map_b["amount"] == "500"
      assert map_b["currency"] == "eur"
    end

    test "raises when both :method and :methods present" do
      assert_raise ArgumentError, ~r/either :method or :methods/, fn ->
        PaymentPlug.init(
          secret_key: @secret_key,
          realm: "api.test.com",
          method: MockMethod,
          amount: "1000",
          currency: "usd",
          methods: [[method: MockMethodB, amount: "500", currency: "usd"]]
        )
      end
    end

    test "raises when neither :method nor :methods present" do
      assert_raise ArgumentError, ~r/either :method or :methods/, fn ->
        PaymentPlug.init(secret_key: @secret_key, realm: "api.test.com")
      end
    end

    test "raises on duplicate method request bindings" do
      assert_raise ArgumentError, ~r/duplicate method request bindings/, fn ->
        PaymentPlug.init(
          secret_key: @secret_key,
          realm: "api.test.com",
          methods: [
            [method: MockMethod, amount: "1000", currency: "usd"],
            [method: MockMethod, amount: "1000", currency: "usd"]
          ]
        )
      end
    end

    test "raises on a digest or opaque a challenge header cannot carry" do
      for {key, value} <- [digest: "sha-256=café", opaque: "café"] do
        assert_raise ArgumentError, ~r/:#{key} must be printable ASCII/, fn ->
          PaymentPlug.init(
            [secret_key: @secret_key, realm: "api", method: MockMethod, amount: "1000", currency: "usd"] ++ [{key, value}]
          )
        end

        # `digest` and a string `opaque` have ASCII encodings on every transport.
        assert_raise ArgumentError, ~r/:#{key} must be printable ASCII/, fn ->
          MPP.Mcp.init(
            [secret_key: @secret_key, realm: "api", method: MockMethod, amount: "1000", currency: "usd"] ++ [{key, value}]
          )
        end
      end

      for {key, message} <- [realm: "a string", digest: "a string", opaque: "a string or a map"] do
        opts =
          Keyword.put(
            [secret_key: @secret_key, realm: "api", method: MockMethod, amount: "1000", currency: "usd"],
            key,
            42
          )

        assert_raise ArgumentError, ~r/:#{key} must be #{message}/, fn -> PaymentPlug.init(opts) end
      end
    end

    test "raises on a realm a challenge header cannot carry" do
      for realm <- ["café.example", "api\u2014test", "bell\a"] do
        assert_raise ArgumentError, ~r/:realm must be printable ASCII/, fn ->
          PaymentPlug.init(secret_key: @secret_key, realm: realm, method: MockMethod, amount: "1000", currency: "usd")
        end
      end

      assert %{realm: "My API\t(v2)"} =
               PaymentPlug.init(
                 secret_key: @secret_key,
                 realm: "My API\t(v2)",
                 method: MockMethod,
                 amount: "1000",
                 currency: "usd"
               )
    end

    test "raises on a method name outside the method-identifier grammar" do
      # Challenge parsing rejects such names as :invalid_method, so the
      # misconfiguration must surface at boot, not as client parse failures.
      assert_raise ArgumentError, ~r/1\*LOWERALPHA.*Mock_bad/s, fn ->
        PaymentPlug.init(
          secret_key: @secret_key,
          realm: "api.test.com",
          method: MockMethodBadName,
          amount: "1000",
          currency: "usd"
        )
      end
    end

    test "per-method method_config stays independent" do
      config =
        PaymentPlug.init(
          secret_key: @secret_key,
          realm: "api.test.com",
          methods: [
            [method: MockMethod, amount: "1000", currency: "usd", method_config: %{"key" => "a"}],
            # --- init/1 multi-method ---
            [method: MockMethodB, amount: "500", currency: "usd", method_config: %{"key" => "b"}]
          ]
        )

      [entry_a, entry_b] = config.method_entries
      assert entry_a.method_config == %{"key" => "a", "expires_in" => 300}
      assert entry_b.method_config == %{"key" => "b", "expires_in" => 300}
    end

    test "the endpoint challenge TTL reaches every method_config unless set explicitly" do
      config =
        PaymentPlug.init(
          secret_key: @secret_key,
          realm: "api.test.com",
          expires_in: 60,
          methods: [
            [method: MockMethod, amount: "1000", currency: "usd"],
            [method: MockMethodB, amount: "500", currency: "usd", method_config: %{"expires_in" => 45}]
          ]
        )

      [entry_a, entry_b] = config.method_entries
      assert entry_a.method_config["expires_in"] == 60
      assert entry_b.method_config["expires_in"] == 45
    end
  end

  describe "call/2 without credential" do
    setup do
      {:ok, config: init_config()}
    end

    test "returns 402 when no Authorization header", %{config: config} do
      conn =
        :get
        |> Plug.Test.conn("/premium")
        |> call_plug(config)

      assert conn.status == 402
      assert conn.halted
    end

    test "includes WWW-Authenticate header with valid challenge", %{config: config} do
      conn =
        :get
        |> Plug.Test.conn("/premium")
        |> call_plug(config)

      www_auth = get_resp_header(conn, "www-authenticate")
      assert www_auth
      {:ok, challenge} = Headers.parse_challenge(www_auth)
      assert challenge.realm == "api.test.com"
      assert challenge.method == "mock"
      assert challenge.intent == "charge"
      assert challenge.id
    end

    test "sets Cache-Control: no-store", %{config: config} do
      conn =
        :get
        |> Plug.Test.conn("/premium")
        |> call_plug(config)

      assert get_resp_header(conn, "cache-control") == "no-store"
    end

    test "returns RFC 9457 error body", %{config: config} do
      conn =
        :get
        |> Plug.Test.conn("/premium")
        |> call_plug(config)

      body = decode_json_body(conn)
      assert body["type"] =~ "payment-required"
      assert body["status"] == 402
      assert is_binary(body["detail"])
    end

    test "quotes Stripe cents without exposing configuration, metadata or secrets" do
      config =
        init_config(
          method: MPP.Methods.Stripe,
          amount: "001250",
          currency: "USD",
          description: "private description",
          method_config: %{"stripe_secret_key" => "private key", "network_id" => "private network"}
        )

      conn = :get |> Plug.Test.conn("/premium") |> call_plug(config)
      assert conn.status == 402
      {:ok, challenge} = Headers.parse_challenge(get_resp_header(conn, "www-authenticate"))
      body = decode_json_body(conn)
      assert body["challengeId"] == challenge.id

      assert body["hint"] ==
               "stripe/charge: 12.5 USD. Use your wallet to review one WWW-Authenticate Challenge and create a Credential. " <>
                 "Retry the same request with Authorization: Payment <credential>. See https://mpp.dev/tools/wallet.md"

      refute conn.resp_body =~ "private"
      refute conn.resp_body =~ @secret_key
    end

    test "omits unrecognized currency text from guidance" do
      config = init_config(currency: "https://untrusted.invalid")
      conn = :get |> Plug.Test.conn("/premium") |> call_plug(config)
      assert decode_json_body(conn)["hint"] =~ "mock/charge. Use your wallet"
      refute conn.resp_body =~ "untrusted"
    end

    test "treats Bearer scheme as no credential", %{config: config} do
      conn =
        :get
        |> Plug.Test.conn("/premium")
        |> Plug.Conn.put_req_header("authorization", "Bearer some-token")
        |> call_plug(config)

      assert conn.status == 402
      body = decode_json_body(conn)
      assert body["type"] =~ "payment-required"
    end
  end

  describe "call/2 with requires_auth (Payment-Authorization)" do
    setup do
      {:ok, config: init_config(requires_auth: true)}
    end

    test "advertises header=Payment-Authorization on 402 and never Authorization", %{config: config} do
      conn =
        :get
        |> Plug.Test.conn("/premium")
        |> call_plug(config)

      assert conn.status == 402
      www_auth = get_resp_header(conn, "www-authenticate")
      assert www_auth =~ ~s(header="Payment-Authorization")
      {:ok, challenge} = Headers.parse_challenge(www_auth)
      assert decode_json_body(conn)["hint"] =~ "Retry the same request with Payment-Authorization: Payment <credential>."
      assert challenge.header == "Payment-Authorization"
      assert Challenge.payable?(challenge)
    end

    test "raises when requires_auth is not a boolean" do
      assert_raise ArgumentError, ~r/:requires_auth must be true or false/, fn ->
        init_config(requires_auth: "yes")
      end
    end

    test "accepts a credential in Payment-Authorization", %{config: config} do
      auth_header = build_authorization_header(config)

      conn =
        :get
        |> Plug.Test.conn("/premium")
        |> Plug.Conn.put_req_header("authorization", "Bearer ordinary-authentication")
        |> Plug.Conn.put_req_header("payment-authorization", auth_header)
        |> call_plug(config)

      refute conn.halted
      conn = send_success(conn)
      assert get_resp_header(conn, "payment-receipt")
      assert get_resp_header(conn, "cache-control") == "private"
    end

    test "transport replaces stale Payment Authorization before retrying", %{config: config} do
      "Payment " <> token = build_authorization_header(config)

      for prefix <- ["payment ", "PAYMENT\t", " \tpAyMeNt  "] do
        stale = prefix <> token

        rejected =
          :get
          |> Plug.Test.conn("/premium")
          |> Plug.Conn.put_req_header("authorization", stale)
          |> call_plug(config)

        assert rejected.status == 402
        assert {:ok, challenge} = Headers.parse_challenge(get_resp_header(rejected, "www-authenticate"))
        credential = %Credential{challenge: challenge, payload: %{"proof" => "valid"}}

        request =
          %Req.Request{}
          |> Req.Request.put_header("authorization", stale)
          |> HTTP.set_credential(credential)

        assert Req.Request.get_header(request, "authorization") == []

        conn = Plug.Test.conn(:get, "/premium")

        retried =
          request.headers
          |> Enum.reduce(conn, fn {name, [value]}, conn -> Plug.Conn.put_req_header(conn, name, value) end)
          |> call_plug(config)

        refute retried.halted
        assert %Receipt{} = retried.assigns.mpp_receipt
        assert retried |> send_success() |> get_resp_header("payment-receipt")
      end
    end

    test "rejects a credential presented in Authorization", %{config: config} do
      auth_header = build_authorization_header(config)

      conn =
        :get
        |> Plug.Test.conn("/premium")
        |> Plug.Conn.put_req_header("authorization", auth_header)
        |> call_plug(config)

      assert conn.halted
      assert conn.status == 402
      body = decode_json_body(conn)
      assert body["type"] =~ "payment-required"
      assert body["detail"] =~ "Payment-Authorization"
    end

    test "rejects a credential presented in both headers", %{config: config} do
      auth_header = build_authorization_header(config)

      conn =
        :get
        |> Plug.Test.conn("/premium")
        |> Plug.Conn.put_req_header("authorization", auth_header)
        |> Plug.Conn.put_req_header("payment-authorization", auth_header)
        |> call_plug(config)

      assert conn.halted
      assert conn.status == 400
      assert Plug.Conn.get_resp_header(conn, "www-authenticate") == []
      body = decode_json_body(conn)
      assert body["type"] =~ "bad-request"
    end

    test "unconfigured Plug still reads Authorization and ignores Payment-Authorization" do
      config = init_config()
      auth_header = build_authorization_header(config)

      accepted =
        :get
        |> Plug.Test.conn("/premium")
        |> Plug.Conn.put_req_header("authorization", auth_header)
        |> call_plug(config)

      refute accepted.halted

      ignored =
        :get
        |> Plug.Test.conn("/premium")
        |> Plug.Conn.put_req_header("payment-authorization", auth_header)
        |> call_plug(config)

      assert ignored.halted
      assert ignored.status == 402
    end

    test "402 responses still carry Cache-Control: no-store", %{config: config} do
      conn =
        :get
        |> Plug.Test.conn("/premium")
        |> call_plug(config)

      assert get_resp_header(conn, "cache-control") == "no-store"
    end
  end

  describe ":resource_check" do
    test "rejects a non-function or wrong arity at init" do
      for invalid <- [:not_found, fn -> :ok end] do
        assert_raise ArgumentError, ~r/:resource_check/, fn -> init_config(resource_check: invalid) end
      end
    end

    test "404 and 410 halt before method verification and leave the credential unused" do
      store = start_replay_store!()
      config = init_config(store: store, resource_check: fn conn -> conn.assigns.availability end)
      header = build_authorization_header(config, %{"proof" => "observed"})
      {:ok, credential} = Headers.parse_credential(header)
      request = :get |> Plug.Test.conn("/premium") |> Plug.Conn.put_req_header("authorization", header)

      for {availability, status} <- [not_found: 404, gone: 410] do
        response =
          request
          |> Plug.Conn.assign(:availability, availability)
          |> call_plug(config)

        assert response.halted
        assert response.status == status

        for name <- ~w(www-authenticate payment-required payment-receipt),
            do: assert(Plug.Conn.get_resp_header(response, name) == [])

        refute_received :method_verified
        assert :ok = MPP.Replay.check_unused(store, credential)
      end

      paid = request |> Plug.Conn.assign(:availability, :ok) |> call_plug(config)
      refute paid.halted
      assert %Receipt{} = paid.assigns.mpp_receipt
      assert_received :method_verified
      assert {:error, %Errors{status: 402}} = MPP.Replay.check_unused(store, credential)
    end

    test "unpaid requests and credentials failing local validation bypass the hook" do
      config = init_config(resource_check: fn _conn -> flunk("unexpected resource check") end)
      request = Plug.Test.conn(:get, "/premium")
      assert call_plug(request, config).status == 402

      for header <- [
            build_authorization_header(init_config(secret_key: String.duplicate("x", 32))),
            build_authorization_header(init_config(amount: "2000")),
            build_authorization_header(config, %{"type" => "unsupported"})
          ] do
        response = request |> Plug.Conn.put_req_header("authorization", header) |> call_plug(config)
        assert response.status == 402
        assert [_challenge] = Plug.Conn.get_resp_header(response, "www-authenticate")
      end
    end
  end

  describe "call/2 with shared replay store" do
    setup do
      store = start_replay_store!()
      config = init_config(store: store)
      auth_header = build_authorization_header(config)

      {:ok, config: config, auth_header: auth_header}
    end

    test "rejects the same credential on second use", %{config: config, auth_header: auth_header} do
      first_conn =
        :get
        |> Plug.Test.conn("/premium")
        |> Plug.Conn.put_req_header("authorization", auth_header)
        |> call_plug(config)

      refute first_conn.halted

      second_conn =
        :get
        |> Plug.Test.conn("/premium")
        |> Plug.Conn.put_req_header("authorization", auth_header)
        |> call_plug(config)

      assert second_conn.status == 402
      refute Map.has_key?(second_conn.assigns, :mpp_payment)
      body = decode_json_body(second_conn)
      assert body["type"] == "https://paymentauth.org/problems/invalid-challenge"
      assert body["detail"] == "Payment credential already used"

      # The replay answer carries a fresh challenge, as the core spec asks for an
      # already-used credential (refs/mppx/src/Errors.ts CredentialReplayedError).
      assert [www_authenticate] = Plug.Conn.get_resp_header(second_conn, "www-authenticate")
      assert {:ok, [fresh]} = Headers.parse_challenges(www_authenticate)
      assert {:ok, %Credential{challenge: used}} = Headers.parse_credential(auth_header)
      refute fresh.id == used.id
    end

    test "a credential that fails verification is still answered with verification-failed", %{config: config} do
      conn =
        :get
        |> Plug.Test.conn("/premium")
        |> Plug.Conn.put_req_header("authorization", build_authorization_header(config, %{"proof" => "invalid"}))
        |> call_plug(config)

      assert conn.status == 402
      refute Map.has_key?(conn.assigns, :mpp_payment)
      assert decode_json_body(conn)["type"] == "https://paymentauth.org/problems/verification-failed"
      assert [_challenge] = Plug.Conn.get_resp_header(conn, "www-authenticate")
    end

    test "does not mark failed method verification as used", %{config: config} do
      auth_header = build_authorization_header(config, %{"proof" => "invalid"})

      first_conn =
        :get
        |> Plug.Test.conn("/premium")
        # --- No credential → 402 ---
        |> Plug.Conn.put_req_header("authorization", auth_header)
        |> call_plug(config)

      second_conn =
        :get
        |> Plug.Test.conn("/premium")
        |> Plug.Conn.put_req_header("authorization", auth_header)
        |> call_plug(config)

      assert first_conn.status == 402
      assert second_conn.status == 402
      assert decode_json_body(first_conn)["detail"] == "Invalid proof"
      assert decode_json_body(second_conn)["detail"] == "Invalid proof"
    end

    test "non-tempo method_config store does not skip plug-level replay store" do
      config =
        init_config(
          method_config: %{"store" => TempoMemoryStore},
          store: start_replay_store!()
        )

      auth_header = build_authorization_header(config)

      first_conn =
        :get
        |> Plug.Test.conn("/premium")
        |> Plug.Conn.put_req_header("authorization", auth_header)
        |> call_plug(config)

      second_conn =
        :get
        |> Plug.Test.conn("/premium")
        |> Plug.Conn.put_req_header("authorization", auth_header)
        |> call_plug(config)

      refute first_conn.halted
      assert second_conn.status == 402
      assert decode_json_body(second_conn)["detail"] == "Payment credential already used"
    end

    test "a replay store error returns 500 without a challenge" do
      config = init_config(store: ErroringReplayStore)
      auth_header = build_authorization_header(config)

      conn =
        :get
        |> Plug.Test.conn("/premium")
        |> Plug.Conn.put_req_header("authorization", auth_header)
        |> call_plug(config)

      InternalPaymentError.assert_plug(conn)
    end

    test "a typed internal error from the method renders the fixed detail and logs the original" do
      config = init_config()
      auth_header = build_authorization_header(config, %{"proof" => "internal"})

      {conn, log} =
        ExUnit.CaptureLog.with_log(fn ->
          :get
          |> Plug.Test.conn("/premium")
          |> Plug.Conn.put_req_header("authorization", auth_header)
          |> call_plug(config)
        end)

      InternalPaymentError.assert_plug(conn)
      refute conn.resp_body =~ "private-db-marker-plug"
      assert log =~ "private-db-marker-plug"
    end

    test "tempo method with its own store skips plug-level replay store" do
      config =
        init_config(
          method: MockTempoMethod,
          method_config: %{"store" => TempoMemoryStore},
          store: start_replay_store!()
        )

      auth_header = build_authorization_header(config)

      first_conn =
        :get
        |> Plug.Test.conn("/premium")
        |> Plug.Conn.put_req_header("authorization", auth_header)
        |> call_plug(config)

      second_conn =
        :get
        |> Plug.Test.conn("/premium")
        |> Plug.Conn.put_req_header("authorization", auth_header)
        |> call_plug(config)

      refute first_conn.halted
      refute second_conn.halted
    end
  end

  describe "call/2 with valid credential" do
    setup do
      config = init_config()
      auth_header = build_authorization_header(config)
      {:ok, config: config, auth_header: auth_header}
    end

    test "passes through without setting status", %{config: config, auth_header: auth_header} do
      conn =
        :get
        |> Plug.Test.conn("/premium")
        |> Plug.Conn.put_req_header("authorization", auth_header)
        |> call_plug(config)

      refute conn.halted
      assert conn.status == nil
    end

    test "sets Payment-Receipt header", %{config: config, auth_header: auth_header} do
      conn =
        :get
        |> Plug.Test.conn("/premium")
        |> Plug.Conn.put_req_header("authorization", auth_header)
        |> call_plug(config)

      assert get_resp_header(conn, "payment-receipt") == nil
      conn = send_success(conn)
      receipt_header = get_resp_header(conn, "payment-receipt")
      assert receipt_header
      {:ok, receipt} = Headers.parse_receipt(receipt_header)
      assert receipt.method == "mock"
      assert receipt.reference == "ref_1000"
      assert receipt.status == "success"
    end

    test "sets Cache-Control: private", %{config: config, auth_header: auth_header} do
      conn =
        :get
        |> Plug.Test.conn("/premium")
        |> Plug.Conn.put_req_header("authorization", auth_header)
        |> call_plug(config)

      conn = send_success(conn)
      assert get_resp_header(conn, "cache-control") == "private"
    end

    test "preserves downstream Cache-Control directives and appends private", %{
      config: config,
      auth_header: auth_header
    } do
      conn =
        :get
        |> Plug.Test.conn("/premium")
        |> Plug.Conn.put_req_header("authorization", auth_header)
        |> call_plug(config)
        |> Plug.Conn.put_resp_header("cache-control", "public, max-age=60")
        |> send_success()

      assert get_resp_header(conn, "cache-control") == "public, max-age=60, private"
    end

    test "sets private when the app cleared Cache-Control", %{config: config, auth_header: auth_header} do
      conn =
        :get
        |> Plug.Test.conn("/premium")
        |> Plug.Conn.put_req_header("authorization", auth_header)
        |> call_plug(config)
        |> Plug.Conn.delete_resp_header("cache-control")
        |> send_success()

      assert get_resp_header(conn, "cache-control") == "private"
    end

    test "does not attach receipt to a downstream error response", %{config: config, auth_header: auth_header} do
      Enum.each([302, 403, 500], fn status ->
        conn =
          :get
          |> Plug.Test.conn("/premium")
          |> Plug.Conn.put_req_header("authorization", auth_header)
          |> call_plug(config)
          |> Plug.Conn.send_resp(status, "error")

        assert get_resp_header(conn, "payment-receipt") == nil
        assert get_resp_header(conn, "cache-control") == "max-age=0, private, must-revalidate"
      end)
    end

    test "does not rewrite downstream Cache-Control on an error response", %{
      config: config,
      auth_header: auth_header
    } do
      conn =
        :get
        |> Plug.Test.conn("/premium")
        |> Plug.Conn.put_req_header("authorization", auth_header)
        |> call_plug(config)
        |> Plug.Conn.put_resp_header("cache-control", "public, max-age=60")
        |> Plug.Conn.send_resp(500, "error")

      assert get_resp_header(conn, "payment-receipt") == nil
      assert get_resp_header(conn, "cache-control") == "public, max-age=60"
    end

    test "does not duplicate private when Cache-Control already has it", %{
      config: config,
      auth_header: auth_header
    } do
      conn =
        :get
        |> Plug.Test.conn("/premium")
        |> Plug.Conn.put_req_header("authorization", auth_header)
        |> call_plug(config)
        |> Plug.Conn.put_resp_header("cache-control", "private, max-age=60")
        |> send_success()

      assert get_resp_header(conn, "cache-control") == "private, max-age=60"
    end

    test "accepts the same credential twice when no shared replay store is configured", %{
      config: config,
      auth_header: auth_header
    } do
      first_conn =
        :get
        |> Plug.Test.conn("/premium")
        |> Plug.Conn.put_req_header("authorization", auth_header)
        |> call_plug(config)

      second_conn =
        :get
        |> Plug.Test.conn("/premium")
        |> Plug.Conn.put_req_header("authorization", auth_header)
        |> call_plug(config)

      refute first_conn.halted
      refute second_conn.halted
    end

    test "accepts credential whose digest matches endpoint config and the request body" do
      body = ~s({"amount":"1000"})
      config = init_config(digest: MPP.BodyDigest.compute(body))
      auth_header = build_authorization_header(config)

      conn =
        :post
        |> Plug.Test.conn("/premium", body)
        |> Plug.Conn.put_req_header("content-type", "application/json")
        |> Plug.Conn.put_req_header("authorization", auth_header)
        |> call_plug(config)

      refute conn.halted
      assert conn.private.raw_body == body

      # A parser mounted after the payment plug still gets the body.
      parsed = Plug.Parsers.call(conn, body_reader_parsers())
      assert parsed.body_params == %{"amount" => "1000"}

      conn = send_success(conn)
      assert [receipt] = Plug.Conn.get_resp_header(conn, "payment-receipt")
      assert {:ok, %Receipt{status: "success"}} = Headers.parse_receipt(receipt)
    end

    # A challenge in flight keeps the digest form it was issued with; the HMAC
    # covers that exact string (refs/mppx/src/Challenge.ts `idBindingInput`).
    test "accepts a challenge digest in one form on a route digest in the other" do
      body = ~s({"amount":"1000"})
      byte_sequence = MPP.BodyDigest.compute(body)
      [_digest, hash] = Regex.run(~r/\Asha-256=:(.+):\z/, byte_sequence)
      bare = "sha-256=" <> hash

      for {issued, route} <- [{bare, byte_sequence}, {byte_sequence, bare}] do
        auth_header = build_authorization_header(init_config(digest: issued))
        config = init_config(digest: route)

        request = fn sent ->
          :post
          |> Plug.Test.conn("/premium", sent)
          |> Plug.Conn.put_req_header("content-type", "application/json")
          |> Plug.Conn.put_req_header("authorization", auth_header)
          |> call_plug(config)
        end

        conn = request.(body)
        refute conn.halted
        assert conn.private.raw_body == body

        tampered = request.(~s({"amount":"9999"}))
        assert tampered.halted
        assert tampered.status == 402
        assert Jason.decode!(tampered.resp_body)["detail"] == "Request body does not match the challenge digest"
      end
    end

    test "accepts a bodyless request after a parser that read nothing" do
      config = init_config(digest: MPP.BodyDigest.compute(""))

      conn =
        :get
        |> Plug.Test.conn("/premium")
        |> Plug.Conn.put_req_header("authorization", build_authorization_header(config))
        |> Plug.Parsers.call(body_reader_parsers())
        |> call_plug(config)

      assert conn.body_params == %{}
      refute conn.halted
    end

    test "does not read the body for a challenge this server did not issue" do
      body = ~s({"amount":"1000"})
      config = init_config(digest: MPP.BodyDigest.compute(body))
      forged = %{config | secret_key: String.duplicate("f", 32)}

      conn =
        :post
        |> Plug.Test.conn("/premium", body)
        |> Plug.Conn.put_req_header("authorization", build_authorization_header(forged))
        |> call_plug(config)

      assert conn.status == 402
      assert decode_json_body(conn)["type"] =~ "invalid-challenge"
      refute Map.has_key?(conn.private, :raw_body)
    end

    test "rejects a body something else read directly" do
      body = ~s({"amount":"1000"})
      config = init_config(digest: MPP.BodyDigest.compute(""))

      {:ok, ^body, conn} =
        :post
        |> Plug.Test.conn("/premium", body)
        |> Plug.Conn.put_req_header("content-length", "#{byte_size(body)}")
        |> Plug.Conn.put_req_header("authorization", build_authorization_header(config))
        |> Plug.Conn.read_body()

      conn = call_plug(conn, config)

      assert conn.status == 402
      assert decode_json_body(conn)["detail"] =~ "not available"
    end

    test "accepts a body a parser read through MPP.BodyReader before the plug" do
      body = ~s({"amount":"1000"})
      config = init_config(digest: MPP.BodyDigest.compute(body))

      conn =
        :post
        |> Plug.Test.conn("/premium", body)
        |> Plug.Conn.put_req_header("content-type", "application/json")
        |> Plug.Conn.put_req_header("authorization", build_authorization_header(config))
        |> Plug.Parsers.call(body_reader_parsers())
        |> call_plug(config)

      refute conn.halted
      assert conn.body_params == %{"amount" => "1000"}
    end

    # mppx `matchesBodyDigest` (refs/mppx/src/server/Mppx.ts): a credential
    # bound to one body does not pay for another.
    test "rejects a request body that differs from the challenge digest" do
      config = init_config(digest: MPP.BodyDigest.compute(~s({"amount":"1000"})))

      for {method, body} <- [{:post, ~s({"amount":"9999"})}, {:post, ~s({"amount": "1000"})}, {:get, nil}] do
        conn =
          method
          |> Plug.Test.conn("/premium", body)
          |> Plug.Conn.put_req_header("authorization", build_authorization_header(config))
          |> call_plug(config)

        assert conn.halted
        assert conn.status == 402
        assert [_challenge] = Plug.Conn.get_resp_header(conn, "www-authenticate")
        problem = decode_json_body(conn)
        assert problem["type"] =~ "invalid-challenge"
        assert problem["detail"] == "Request body does not match the challenge digest"
      end
    end

    test "rejects a body a parser consumed without keeping it" do
      body = ~s({"amount":"1000"})
      config = init_config(digest: MPP.BodyDigest.compute(body))

      conn =
        :post
        |> Plug.Test.conn("/premium", body)
        |> Plug.Conn.put_req_header("content-type", "application/json")
        |> Plug.Conn.put_req_header("authorization", build_authorization_header(config))
        |> Plug.Parsers.call(Plug.Parsers.init(parsers: [:json], json_decoder: Jason))
        |> call_plug(config)

      assert conn.halted
      assert conn.status == 402
      problem = decode_json_body(conn)
      assert problem["type"] =~ "invalid-challenge"
      assert problem["detail"] == "Request body is not available to compare with the challenge digest"
    end

    test "a route without a digest never reads the body" do
      config = init_config([])

      conn =
        :post
        |> Plug.Test.conn("/premium", "anything")
        |> Plug.Conn.put_req_header("authorization", build_authorization_header(config))
        |> call_plug(config)

      refute conn.halted
      refute Map.has_key?(conn.private, :raw_body)
      assert {:ok, "anything", _conn} = Plug.Conn.read_body(conn)
    end

    test "rejects credential whose digest differs from endpoint config" do
      config = init_config(digest: "sha-256=X48E9qOokqqrvdts8nOJRJN3OWDUoyWxBf7kbu9DBPE")
      entry = first_entry(config)

      challenge =
        Challenge.create(
          [
            realm: config.realm,
            method: entry.method.method_name(),
            intent: "charge",
            request: entry.request,
            expires: expires_for(config),
            digest: "sha-256=Y48E9qOokqqrvdts8nOJRJN3OWDUoyWxBf7kbu9DBPE"
          ],
          config.secret_key
        )

      credential = %Credential{challenge: challenge, payload: %{"proof" => "valid"}}
      auth_header = Headers.format_credential(credential)

      conn =
        :get
        |> Plug.Test.conn("/premium")
        # --- Valid credential → pass-through ---
        |> Plug.Conn.put_req_header("authorization", auth_header)
        |> call_plug(config)

      assert conn.status == 402
      body = decode_json_body(conn)
      assert body["type"] =~ "invalid-challenge"
      assert body["detail"] =~ "digest"
    end

    test "the accepted payment carries public route terms and the parsed credential" do
      config =
        init_config(
          method: MockMethodWithDetails,
          recipient: "merchant",
          method_config: %{"secret_key" => "private-verify-key"}
        )

      header = build_authorization_header(config)
      assert {:ok, credential} = Headers.parse_credential(header)

      conn = :get |> Plug.Test.conn("/premium") |> Plug.Conn.put_req_header("authorization", header) |> call_plug(config)

      assert %MPP.PaymentSuccessContext{
               transport: :http,
               method: MockMethodWithDetails,
               realm: "api.test.com",
               credential: ^credential,
               payer: nil,
               intent: %Charge{
                 amount: "1000",
                 currency: "usd",
                 recipient: "merchant",
                 method_details: %{"networkId" => "net_test"}
               }
             } = payment = conn.assigns.mpp_payment

      assert payment.receipt == conn.assigns.mpp_receipt
      refute :erlang.term_to_binary(payment) =~ "private-verify-key"
    end

    test "a receipt-only method cannot attest a credential source", %{config: config, auth_header: auth_header} do
      {:ok, credential} = Headers.parse_credential(auth_header)
      auth_header = Headers.format_credential(%{credential | source: "cus_forged"})

      conn =
        :get
        |> Plug.Test.conn("/premium")
        |> Plug.Conn.put_req_header("authorization", auth_header)
        |> call_plug(config)

      assert %Receipt{method: "mock", reference: "ref_1000"} = conn.assigns[:mpp_receipt]
      refute Map.has_key?(conn.assigns, :mpp_payer)
    end

    test "accepts credential whose opaque matches endpoint config" do
      config = init_config(opaque: "eyJyb3V0ZSI6ImEifQ")
      auth_header = build_authorization_header(config)

      conn =
        :get
        |> Plug.Test.conn("/premium")
        |> Plug.Conn.put_req_header("authorization", auth_header)
        |> call_plug(config)

      refute conn.halted
      conn = send_success(conn)
      assert get_resp_header(conn, "payment-receipt")
    end

    test "rejects credential whose opaque differs from endpoint config" do
      config = init_config(opaque: "eyJyb3V0ZSI6ImEifQ")
      entry = first_entry(config)

      challenge =
        Challenge.create(
          [
            realm: config.realm,
            method: entry.method.method_name(),
            intent: "charge",
            request: entry.request,
            expires: expires_for(config),
            opaque: "eyJyb3V0ZSI6ImIifQ"
          ],
          config.secret_key
        )

      credential = %Credential{challenge: challenge, payload: %{"proof" => "valid"}}
      auth_header = Headers.format_credential(credential)

      conn =
        :get
        |> Plug.Test.conn("/premium")
        |> Plug.Conn.put_req_header("authorization", auth_header)
        |> call_plug(config)

      assert conn.status == 402
      body = decode_json_body(conn)
      assert body["type"] =~ "invalid-challenge"
      assert body["detail"] =~ "opaque"
    end
  end

  describe "per-request body digest" do
    test "all offers bind the raw bytes, including on a rejected paid retry" do
      config =
        PaymentPlug.init(
          secret_key: @secret_key,
          realm: "api.test.com",
          store: false,
          digest: true,
          methods: [
            [method: MockMethod, amount: "1000", currency: "usd"],
            [method: MockMethodB, amount: "950", currency: "eur"]
          ]
        )

      body = ~s({ "amount": "1000" })
      changed = ~s({"amount":"1000"})

      request = fn bytes ->
        :post
        |> Plug.Test.conn("/premium", bytes)
        |> Plug.Conn.put_req_header("content-type", "application/json")
        |> Plug.Parsers.call(body_reader_parsers())
      end

      unpaid = call_plug(request.(body), config)
      assert unpaid.status == 402
      assert [_, _] = offers = digest_offers(unpaid)
      assert Enum.all?(offers, &(&1.digest == MPP.BodyDigest.compute(body)))
      challenge = Enum.find(offers, &(&1.method == "mock"))
      header = Headers.format_credential(%Credential{challenge: challenge, payload: %{"proof" => "valid"}})

      retry = fn bytes ->
        bytes |> request.() |> Plug.Conn.put_req_header("authorization", header) |> call_plug(config)
      end

      rejected = retry.(changed)
      assert rejected.status == 402
      assert decode_json_body(rejected)["type"] =~ "invalid-challenge"
      assert [_, _] = refreshed = digest_offers(rejected)
      assert Enum.all?(refreshed, &(&1.digest == MPP.BodyDigest.compute(changed)))

      paid = retry.(body)
      assert %Receipt{status: "success"} = paid.assigns.mpp_receipt
      assert paid.private.raw_body == body
    end

    test "a bodiless challenge pays only for a bodiless retry" do
      config = init_config(digest: true)
      unpaid = :post |> Plug.Test.conn("/premium") |> call_plug(config)
      assert [%Challenge{digest: nil} = challenge] = digest_offers(unpaid)
      header = Headers.format_credential(%Credential{challenge: challenge, payload: %{"proof" => "valid"}})

      retry = fn bytes ->
        :post
        |> Plug.Test.conn("/premium", bytes)
        |> Plug.Conn.put_req_header("authorization", header)
        |> call_plug(config)
      end

      assert %Receipt{} = retry.(nil).assigns.mpp_receipt
      changed = <<0, 255>>
      rejected = retry.(changed)
      assert rejected.status == 402
      assert [%Challenge{digest: digest}] = digest_offers(rejected)
      assert digest == MPP.BodyDigest.compute(changed)
    end

    test "an incomplete request body cannot issue a challenge" do
      config = init_config(digest: true)

      conn =
        :post
        |> Plug.Test.conn("/premium", "partial")
        |> Plug.Conn.put_req_header("content-length", "12")
        |> call_plug(config)

      assert conn.status == 400
      assert decode_json_body(conn)["detail"] =~ "not available"
      assert get_all_resp_headers(conn, "www-authenticate") == []
    end

    defp digest_offers(conn) do
      conn
      |> get_all_resp_headers("www-authenticate")
      |> Enum.map(fn header ->
        assert {:ok, [challenge]} = Headers.parse_challenges(header)
        challenge
      end)
    end
  end

  describe "secret key rotation" do
    @previous_key "previous-secret-key-for-plug-xxxx"
    @unlisted_key "unlisted-secret-key-for-plug-xxxx"

    defp paid(header, config) do
      :get
      |> Plug.Test.conn("/premium")
      |> Plug.Conn.put_req_header("authorization", header)
      |> call_plug(config)
    end

    test "init/1 keeps the key list and validates every entry" do
      assert init_config(secret_key: [@secret_key, @previous_key]).secret_key == [@secret_key, @previous_key]

      assert_raise ArgumentError, ~r/secret key list must not be empty/, fn -> init_config(secret_key: []) end

      for bad <- ["", String.duplicate("k", 31), nil, :atom] do
        assert_raise ArgumentError, ~r/every MPP secret key in a list must be a binary of at least 32 bytes/, fn ->
          init_config(secret_key: [@secret_key, bad])
        end
      end
    end

    test "challenges are issued with the first key" do
      rotated = init_config(secret_key: [@secret_key, @previous_key])
      conn = :get |> Plug.Test.conn("/premium") |> call_plug(rotated)

      assert conn.status == 402
      assert {:ok, [challenge]} = Headers.parse_challenges(get_resp_header(conn, "www-authenticate"))
      assert :ok = Challenge.verify(challenge, @secret_key)
      assert {:error, :invalid_challenge} = Challenge.verify(challenge, @previous_key)
    end

    test "a challenge issued before the rotation still pays after it" do
      before_rotation = init_config(secret_key: @previous_key)
      after_rotation = init_config(secret_key: [@secret_key, @previous_key])
      header = build_authorization_header(before_rotation)

      conn = paid(header, after_rotation)
      refute conn.halted
      assert %Receipt{status: "success"} = conn.assigns.mpp_receipt

      # The current key keeps working alongside it.
      current = paid(build_authorization_header(after_rotation), after_rotation)
      assert %Receipt{status: "success"} = current.assigns.mpp_receipt
    end

    test "a challenge under an unlisted key is rejected" do
      after_rotation = init_config(secret_key: [@secret_key, @previous_key])
      header = build_authorization_header(init_config(secret_key: @unlisted_key))

      conn = paid(header, after_rotation)
      assert conn.status == 402
      assert decode_json_body(conn)["type"] =~ "invalid-challenge"
      refute Map.has_key?(conn.assigns, :mpp_receipt)
    end

    test "the pre-body binding check accepts a previous key on a digest: true route" do
      before_rotation = init_config(secret_key: @previous_key, digest: true)
      after_rotation = init_config(secret_key: [@secret_key, @previous_key], digest: true)
      body = ~s({"amount":"1000"})

      request = fn ->
        :post
        |> Plug.Test.conn("/premium", body)
        |> Plug.Conn.put_req_header("content-type", "application/json")
        |> Plug.Parsers.call(body_reader_parsers())
      end

      unpaid = call_plug(request.(), before_rotation)
      assert [%Challenge{digest: digest} = challenge] = digest_offers(unpaid)
      assert digest == MPP.BodyDigest.compute(body)
      header = Headers.format_credential(%Credential{challenge: challenge, payload: %{"proof" => "valid"}})

      paid = request.() |> Plug.Conn.put_req_header("authorization", header) |> call_plug(after_rotation)
      assert %Receipt{status: "success"} = paid.assigns.mpp_receipt
      assert paid.private.raw_body == body
    end

    test "the pre-body binding check rejects an unlisted key on a digest: true route" do
      unlisted = init_config(secret_key: @unlisted_key, digest: true)
      after_rotation = init_config(secret_key: [@secret_key, @previous_key], digest: true)
      body = ~s({"amount":"1000"})

      request = fn ->
        :post
        |> Plug.Test.conn("/premium", body)
        |> Plug.Conn.put_req_header("content-type", "application/json")
        |> Plug.Parsers.call(body_reader_parsers())
      end

      assert [challenge] = digest_offers(call_plug(request.(), unlisted))
      header = Headers.format_credential(%Credential{challenge: challenge, payload: %{"proof" => "valid"}})

      rejected = request.() |> Plug.Conn.put_req_header("authorization", header) |> call_plug(after_rotation)
      assert rejected.status == 402
      refute Map.has_key?(rejected.assigns, :mpp_receipt)
    end
  end

  describe "issuance nonce" do
    defp issued_challenge(config) do
      conn = :get |> Plug.Test.conn("/premium") |> call_plug(config)
      assert conn.status == 402
      {:ok, [challenge]} = conn |> get_resp_header("www-authenticate") |> Headers.parse_challenges()
      challenge
    end

    defp pay(config, challenge, path \\ "/premium") do
      credential = %Credential{challenge: challenge, payload: %{"proof" => "valid"}}

      :get
      |> Plug.Test.conn(path)
      |> Plug.Conn.put_req_header("authorization", Headers.format_credential(credential))
      |> call_plug(config)
    end

    test "challenges issued at the same instant for one route have different ids" do
      config = init_config()

      challenges =
        1..500
        |> Task.async_stream(fn _ -> issued_challenge(config) end, max_concurrency: 50)
        |> Enum.map(fn {:ok, challenge} -> challenge end)

      nonces =
        MapSet.new(challenges, fn challenge ->
          challenge.opaque |> Base.url_decode64!(padding: false) |> Jason.decode!() |> Map.fetch!("_mpp_nonce")
        end)

      assert MapSet.size(nonces) == 500
      assert MapSet.size(MapSet.new(challenges, & &1.id)) == 500
    end

    test "an issued challenge carries the nonce and is accepted at its route" do
      config = init_config()
      challenge = issued_challenge(config)

      assert ChallengeMeta.nonce?(challenge.opaque)
      refute pay(config, challenge).halted
    end

    test "a route with a static opaque keeps its members and accepts its own challenge" do
      config = init_config(opaque: "eyJyb3V0ZSI6ImEifQ")
      challenge = issued_challenge(config)

      assert %{"route" => "a", "_mpp_nonce" => _nonce} =
               challenge.opaque |> Base.url_decode64!(padding: false) |> Jason.decode!()

      refute pay(config, challenge).halted
    end

    test "a challenge of a route with another opaque is rejected" do
      challenge = issued_challenge(init_config(opaque: "eyJyb3V0ZSI6ImIifQ"))
      conn = pay(init_config(opaque: "eyJyb3V0ZSI6ImEifQ"), challenge)

      assert conn.status == 402
      assert decode_json_body(conn)["type"] =~ "invalid-challenge"
    end

    test "a tampered nonce breaks the challenge id" do
      config = init_config()
      challenge = issued_challenge(config)
      conn = pay(config, %{challenge | opaque: ChallengeMeta.with_nonce(nil)})

      assert conn.status == 402
      assert decode_json_body(conn)["type"] =~ "invalid-challenge"
    end

    test "challenge_nonce: false issues the configured opaque unchanged" do
      assert issued_challenge(init_config(challenge_nonce: false)).opaque == nil

      config = init_config(challenge_nonce: false, opaque: "eyJyb3V0ZSI6ImEifQ")
      assert issued_challenge(config).opaque == "eyJyb3V0ZSI6ImEifQ"
    end

    test "an opaque that is not a JSON object is issued and matched as configured" do
      opaque = Base.url_encode64(~S(["a"]), padding: false)
      config = init_config(opaque: opaque)
      challenge = issued_challenge(config)

      assert challenge.opaque == opaque
      refute pay(config, challenge).halted
    end

    test "init rejects a reserved nonce key in :opaque and a non-boolean :challenge_nonce" do
      reserved = Base.url_encode64(~S({"_mpp_nonce":"fixed"}), padding: false)
      assert_raise ArgumentError, ~r/must not set _mpp_nonce/, fn -> init_config(opaque: reserved) end
      assert_raise ArgumentError, ~r/:challenge_nonce must be true or false/, fn -> init_config(challenge_nonce: "no") end
    end
  end

  describe "route scope" do
    test "a credential is accepted only where a challenge with its scope is issued" do
      premium = init_config(scope: "GET /premium")
      reports = init_config(scope: "GET /reports")
      unscoped = init_config()
      challenge = issued_challenge(premium)

      assert %{"_mppx_scope" => "GET /premium"} =
               challenge.opaque |> Base.url_decode64!(padding: false) |> Jason.decode!()

      refute pay(premium, challenge).halted

      for other <- [reports, unscoped] do
        conn = pay(other, challenge)
        assert conn.status == 402
        assert decode_json_body(conn)["type"] =~ "invalid-challenge"
        assert decode_json_body(conn)["detail"] =~ "opaque"
      end

      assert pay(premium, issued_challenge(unscoped)).status == 402
    end

    test "the scope sits beside the route's own opaque members" do
      config = init_config(scope: "GET /premium", opaque: "eyJyb3V0ZSI6ImEifQ")

      assert %{"route" => "a", "_mppx_scope" => "GET /premium", "_mpp_nonce" => _nonce} =
               issued_challenge(config).opaque |> Base.url_decode64!(padding: false) |> Jason.decode!()

      refute pay(config, issued_challenge(config)).halted
    end

    test "init rejects a scope that conflicts with the opaque" do
      opaque = Base.url_encode64(~S({"_mppx_scope":"GET /other"}), padding: false)
      assert_raise ArgumentError, ~r/conflicts/, fn -> init_config(scope: "GET /premium", opaque: opaque) end
    end
  end

  describe "call/2 with invalid credentials" do
    setup do
      {:ok, config: init_config()}
    end

    test "malformed base64 returns 402 with malformed_credential", %{config: config} do
      conn =
        :get
        |> Plug.Test.conn("/premium")
        |> Plug.Conn.put_req_header("authorization", "Payment !!!not-base64!!!")
        |> call_plug(config)

      assert conn.status == 402
      body = decode_json_body(conn)
      assert body["type"] =~ "malformed-credential"

      assert body["hint"] ==
               "If you already paid, check the payment status first. Otherwise, use your wallet to rebuild " <>
                 "the Credential from WWW-Authenticate and retry with Authorization: Payment <credential>."
    end

    # A value over 64 KiB carries no credential (mpp-rs
    # `select_payment_credential`), so the request is answered like one without.
    test "an Authorization value over 64 KiB is answered as no credential", %{config: config} do
      oversized = "Payment " <> String.duplicate("A", 64 * 1024)

      conn =
        :get
        |> Plug.Test.conn("/premium")
        |> Plug.Conn.put_req_header("authorization", oversized)
        |> call_plug(config)

      assert conn.status == 402
      assert decode_json_body(conn)["type"] =~ "payment-required"
    end

    test "a large undecodable Authorization token returns 402 malformed-credential", %{config: config} do
      oversized = "Payment " <> String.duplicate("!", 16 * 1024 + 1)

      conn =
        :get
        |> Plug.Test.conn("/premium")
        |> Plug.Conn.put_req_header("authorization", oversized)
        |> call_plug(config)

      assert conn.status == 402
      body = decode_json_body(conn)
      assert body["type"] =~ "malformed-credential"
      assert body["detail"] =~ "invalid_base64"
    end

    # One request, one Payment credential: mpp-rs `select_payment_credential`
    # (refs/mpp-rs/src/protocol/core/headers.rs) and mppx
    # `countPaymentCredentials` (refs/mppx/src/server/Transport.ts) answer more
    # with 400 and no challenge.
    test "more than one Payment credential returns 400 without a challenge", %{config: config} do
      auth_header = build_authorization_header(config)
      conn = Plug.Test.conn(:get, "/premium")

      requests = [
        conn |> add_req_header("authorization", auth_header) |> add_req_header("authorization", auth_header),
        add_req_header(conn, "authorization", auth_header <> ", " <> auth_header),
        add_req_header(conn, "authorization", "Basic abc, " <> auth_header <> " ,payment other"),
        conn |> add_req_header("authorization", auth_header) |> add_req_header("payment-authorization", auth_header)
      ]

      for request <- requests do
        conn = call_plug(request, config)

        assert conn.halted
        assert conn.status == 400
        assert Plug.Conn.get_resp_header(conn, "www-authenticate") == []
        assert Plug.Conn.get_resp_header(conn, "cache-control") == ["no-store"]
        problem = decode_json_body(conn)
        assert problem["type"] =~ "bad-request"
        assert problem["detail"] == "Request carries more than one Payment credential"
      end
    end

    test "one Payment credential beside other schemes is accepted", %{config: config} do
      auth_header = build_authorization_header(config)
      conn = Plug.Test.conn(:get, "/premium")

      requests = [
        add_req_header(conn, "authorization", ~s(Digest realm="a, Payment b", nonce="x\\", Payment c", ) <> auth_header),
        conn |> add_req_header("authorization", "Bearer token") |> add_req_header("authorization", auth_header),
        conn |> add_req_header("authorization", "Payment") |> add_req_header("authorization", auth_header),
        conn
        |> add_req_header("authorization", auth_header)
        |> add_req_header("authorization", "Payment " <> String.duplicate("a", 64 * 1024))
      ]

      for request <- requests do
        refute call_plug(request, config).halted
      end
    end

    test "too many credential field values return 400 without a challenge", %{config: config} do
      auth_header = build_authorization_header(config)
      conn = Plug.Test.conn(:get, "/premium")

      at_limit = Enum.reduce(1..31, conn, fn _n, acc -> add_req_header(acc, "authorization", "Bearer t") end)
      refute call_plug(add_req_header(at_limit, "authorization", auth_header), config).halted

      over_count =
        at_limit |> add_req_header("payment-authorization", "x") |> add_req_header("authorization", auth_header)

      over_size =
        conn
        |> add_req_header("authorization", String.duplicate("a", 64 * 1024))
        |> add_req_header("authorization", String.duplicate("b", 64 * 1024))
        |> add_req_header("authorization", auth_header)

      for request <- [over_count, over_size] do
        conn = call_plug(request, config)

        assert conn.status == 400
        assert Plug.Conn.get_resp_header(conn, "www-authenticate") == []
        problem = decode_json_body(conn)
        assert problem["type"] =~ "bad-request"
        assert problem["detail"] == "Too many Authorization or Payment-Authorization field values"
      end
    end

    test "tampered challenge returns 402 with invalid_challenge", %{config: config} do
      entry = first_entry(config)

      challenge =
        Challenge.create(
          [realm: config.realm, method: "mock", intent: "charge", request: entry.request],
          "wrong-secret-key-of-at-least-32-bytes"
        )

      credential = %Credential{challenge: challenge, payload: %{"proof" => "valid"}}
      auth_header = Headers.format_credential(credential)

      conn =
        :get
        |> Plug.Test.conn("/premium")
        |> Plug.Conn.put_req_header("authorization", auth_header)
        |> call_plug(config)

      assert conn.status == 402
      body = decode_json_body(conn)
      assert body["type"] =~ "invalid-challenge"
    end

    test "expired challenge returns 402 with payment_expired", %{config: config} do
      entry = first_entry(config)

      past_time =
        DateTime.utc_now()
        |> DateTime.shift(hour: -1)
        |> DateTime.to_iso8601()

      challenge =
        Challenge.create(
          [
            realm: config.realm,
            method: "mock",
            intent: "charge",
            request: entry.request,
            expires: past_time
          ],
          config.secret_key
        )

      credential = %Credential{challenge: challenge, payload: %{"proof" => "valid"}}
      auth_header = Headers.format_credential(credential)

      conn =
        :get
        |> Plug.Test.conn("/premium")
        |> Plug.Conn.put_req_header("authorization", auth_header)
        |> call_plug(config)

      assert conn.status == 402
      body = decode_json_body(conn)
      assert body["type"] =~ "payment-expired"
    end

    test "method verification failure returns 402 with method's error", %{config: config} do
      auth_header = build_authorization_header(config, %{"proof" => "invalid"})

      conn =
        :get
        |> Plug.Test.conn("/premium")
        |> Plug.Conn.put_req_header("authorization", auth_header)
        |> call_plug(config)

      assert conn.status == 402
      body = decode_json_body(conn)
      assert body["type"] =~ "verification-failed"
      assert body["detail"] == "Invalid proof"
      assert body["hint"] == "Check the payment status, amount and recipient with your wallet before paying again."
      {:ok, challenge} = Headers.parse_challenge(get_resp_header(conn, "www-authenticate"))
      assert body["challengeId"] == challenge.id
      refute conn.resp_body =~ auth_header
    end

    test "respects verification delays and method-provided hints", %{config: config} do
      for {proof, expected} <- [
            {"pending",
             "Check the payment status with your wallet. Wait at least 1 second before retrying. Do not pay twice."},
            {"custom", "Review the pending transaction."}
          ] do
        header = build_authorization_header(config, %{"proof" => proof})

        conn =
          :get |> Plug.Test.conn("/premium") |> Plug.Conn.put_req_header("authorization", header) |> call_plug(config)

        assert conn.status == 402
        assert decode_json_body(conn)["hint"] == expected
      end
    end

    test "sponsor capacity returns a generic 402 with Retry-After", %{config: config} do
      auth_header = build_authorization_header(config, %{"proof" => "capacity"})

      conn =
        :get
        |> Plug.Test.conn("/premium")
        |> Plug.Conn.put_req_header("authorization", auth_header)
        |> call_plug(config)

      assert conn.status == 402
      assert Plug.Conn.get_resp_header(conn, "retry-after") == ["17"]
      assert [_challenge] = Plug.Conn.get_resp_header(conn, "www-authenticate")

      # --- Invalid credential scenarios ---

      body = decode_json_body(conn)
      assert body["type"] == "https://zenhive.github.io/mpp/problems/sponsor-capacity-exhausted"
      refute Map.has_key?(body, "retry_after")
      refute body["detail"] =~ "store"
    end

    test "missing payload fields returns 402 with method's error", %{config: config} do
      auth_header = build_authorization_header(config, %{})

      conn =
        :get
        |> Plug.Test.conn("/premium")
        |> Plug.Conn.put_req_header("authorization", auth_header)
        |> call_plug(config)

      assert conn.status == 402
      body = decode_json_body(conn)
      assert body["type"] =~ "invalid-payload"
    end

    test "402 responses always include a fresh challenge", %{config: config} do
      conn =
        :get
        |> Plug.Test.conn("/premium")
        |> Plug.Conn.put_req_header("authorization", "Payment !!!bad!!!")
        |> call_plug(config)

      www_auth = get_resp_header(conn, "www-authenticate")
      assert www_auth
      {:ok, challenge} = Headers.parse_challenge(www_auth)
      assert challenge.id
      assert challenge.realm == "api.test.com"
    end
  end

  describe "cross-route replay prevention" do
    test "rejects credential with wrong amount" do
      config_cheap = init_config(amount: "1000")
      config_expensive = init_config(amount: "5000")

      auth_header = build_authorization_header(config_cheap)

      conn =
        :get
        |> Plug.Test.conn("/expensive")
        |> Plug.Conn.put_req_header("authorization", auth_header)
        |> call_plug(config_expensive)

      assert conn.status == 402
      body = decode_json_body(conn)
      assert body["type"] =~ "invalid-challenge"
    end

    test "rejects credential with wrong currency" do
      config_usd = init_config(currency: "usd")
      config_eur = init_config(currency: "eur")

      auth_header = build_authorization_header(config_usd)

      conn =
        :get
        |> Plug.Test.conn("/eur-endpoint")
        |> Plug.Conn.put_req_header("authorization", auth_header)
        |> call_plug(config_eur)

      assert conn.status == 402
      body = decode_json_body(conn)
      assert body["type"] =~ "invalid-challenge"
    end

    test "rejects credential with wrong recipient" do
      config_alice = init_config(recipient: "acct_alice")
      config_bob = init_config(recipient: "acct_bob")

      auth_header = build_authorization_header(config_alice)

      conn =
        :get
        |> Plug.Test.conn("/bob-endpoint")
        |> Plug.Conn.put_req_header("authorization", auth_header)
        |> call_plug(config_bob)

      assert conn.status == 402
      body = decode_json_body(conn)
      assert body["type"] =~ "invalid-challenge"
    end

    test "rejects credential with no recipient on endpoint that requires one" do
      config_no_recipient = init_config()
      config_with_recipient = init_config(recipient: "acct_bob")

      # Credential from an endpoint with no recipient
      auth_header = build_authorization_header(config_no_recipient)

      # Presented to an endpoint that requires a specific recipient
      conn =
        :get
        |> Plug.Test.conn("/bob-endpoint")
        |> Plug.Conn.put_req_header("authorization", auth_header)
        |> call_plug(config_with_recipient)

      assert conn.status == 402
      body = decode_json_body(conn)
      assert body["type"] =~ "invalid-challenge"
    end

    test "rejects credential with wrong realm (shared-secret deployment)" do
      # Both configs use the same secret_key but different realms
      config_a = init_config(realm: "api-a.example.com")
      config_b = init_config(realm: "api-b.example.com")

      auth_header = build_authorization_header(config_a)

      conn =
        :get
        |> Plug.Test.conn("/endpoint-b")
        |> Plug.Conn.put_req_header("authorization", auth_header)
        |> call_plug(config_b)

      assert conn.status == 402
      body = decode_json_body(conn)
      assert body["type"] =~ "invalid-challenge"
    end
  end

  describe "challenge expiration" do
    test "includes expires field by default" do
      config = init_config()

      conn =
        :get
        |> Plug.Test.conn("/premium")
        |> call_plug(config)

      www_auth = get_resp_header(conn, "www-authenticate")
      {:ok, challenge} = Headers.parse_challenge(www_auth)
      assert challenge.expires

      {:ok, expires_dt, _} = DateTime.from_iso8601(challenge.expires)
      diff = DateTime.diff(expires_dt, DateTime.utc_now(), :second)
      assert diff > 290 and diff <= 300
    end

    test "non-expired challenge with expires_in is accepted" do
      config = init_config(expires_in: 300)
      auth_header = build_authorization_header_with_expires(config, 300)

      conn =
        :get
        |> Plug.Test.conn("/premium")
        |> Plug.Conn.put_req_header("authorization", auth_header)
        |> call_plug(config)

      refute conn.halted
    end
  end

  describe "call/2 multi-method 402 response" do
    setup do
      config =
        PaymentPlug.init(
          secret_key: @secret_key,
          realm: "api.test.com",
          methods: [
            [method: MockMethod, amount: "1000", currency: "usd"],
            [method: MockMethodB, amount: "500", currency: "usd"]
          ]
        )

      {:ok, config: config}
    end

    test "returns multiple WWW-Authenticate headers", %{config: config} do
      conn =
        :get
        |> Plug.Test.conn("/premium")
        |> call_plug(config)

      assert conn.status == 402
      headers = get_all_resp_headers(conn, "www-authenticate")
      assert [_, _] = headers
    end

    test "each header has correct method name", %{config: config} do
      conn =
        :get
        |> Plug.Test.conn("/premium")
        |> call_plug(config)

      headers = get_all_resp_headers(conn, "www-authenticate")

      challenges =
        Enum.map(headers, fn h ->
          {:ok, c} = Headers.parse_challenge(h)
          c
        end)

      method_names = challenges |> Enum.map(& &1.method) |> Enum.sort()
      assert method_names == ["mock", "mockb"]
    end

    test "all challenges share the same realm", %{config: config} do
      conn =
        :get
        |> Plug.Test.conn("/premium")
        |> call_plug(config)

      headers = get_all_resp_headers(conn, "www-authenticate")

      # --- Cross-route replay prevention ---
      realms =
        Enum.map(headers, fn h ->
          {:ok, c} = Headers.parse_challenge(h)
          c.realm
        end)

      assert Enum.uniq(realms) == ["api.test.com"]
    end

    test "each challenge has a unique HMAC-bound ID", %{config: config} do
      conn =
        :get
        |> Plug.Test.conn("/premium")
        |> call_plug(config)

      headers = get_all_resp_headers(conn, "www-authenticate")

      ids =
        Enum.map(headers, fn h ->
          {:ok, c} = Headers.parse_challenge(h)
          c.id
        end)

      assert [_, _] = Enum.uniq(ids)
    end
  end

  describe "call/2 Accept-Payment challenge filtering" do
    setup do
      config =
        PaymentPlug.init(
          secret_key: @secret_key,
          realm: "api.test.com",
          methods: [
            [method: MockMethod, amount: "1000", currency: "usd"],
            [method: MockTempoMethod, amount: "500", currency: "usd"]
          ]
        )

      {:ok, config: config}
    end

    defp challenge_methods(conn) do
      conn
      |> get_all_resp_headers("www-authenticate")
      |> Enum.map(fn h ->
        {:ok, c} = Headers.parse_challenge(h)
        c.method
      end)
    end

    test "no-op when Accept-Payment header absent", %{config: config} do
      conn =
        :get
        |> Plug.Test.conn("/premium")
        |> call_plug(config)

      assert Enum.sort(challenge_methods(conn)) == ["mock", "tempo"]
    end

    test "reorders challenges by q-value preference", %{config: config} do
      conn =
        :get
        |> Plug.Test.conn("/premium")
        |> Plug.Conn.put_req_header("accept-payment", "tempo/charge, mock/charge;q=0.5")
        |> call_plug(config)

      assert challenge_methods(conn) == ["tempo", "mock"]
      [first, _] = get_all_resp_headers(conn, "www-authenticate")
      {:ok, challenge} = Headers.parse_challenge(first)
      body = decode_json_body(conn)
      assert body["challengeId"] == challenge.id
      assert body["hint"] =~ "tempo/charge: 500 base units of usd or mock/charge: 1000 base units of usd. Use your wallet"
      assert body["hint"] =~ "Retry the same request with Authorization: Payment <credential>."
    end

    test "q=0 excludes a method", %{config: config} do
      conn =
        :get
        |> Plug.Test.conn("/premium")
        |> Plug.Conn.put_req_header("accept-payment", "mock/charge;q=0, tempo/charge")
        |> call_plug(config)

      assert challenge_methods(conn) == ["tempo"]
      assert decode_json_body(conn)["hint"] =~ "tempo/charge: 500 base units of usd. Use your wallet"
    end

    test "malformed Accept-Payment is ignored (all challenges offered)", %{config: config} do
      conn =
        :get
        |> Plug.Test.conn("/premium")
        |> Plug.Conn.put_req_header("accept-payment", "Not-A-Valid-Header")
        |> call_plug(config)

      assert Enum.sort(challenge_methods(conn)) == ["mock", "tempo"]
    end

    test "no matching Accept-Payment falls back to all challenges", %{config: config} do
      # --- Expiration ---
      conn =
        :get
        |> Plug.Test.conn("/premium")
        |> Plug.Conn.put_req_header("accept-payment", "*/session")
        |> call_plug(config)

      assert Enum.sort(challenge_methods(conn)) == ["mock", "tempo"]
    end
  end

  describe "call/2 multi-method credential routing" do
    setup do
      config =
        PaymentPlug.init(
          secret_key: @secret_key,
          realm: "api.test.com",
          methods: [
            [method: MockMethod, amount: "1000", currency: "usd"],
            [method: MockMethodB, amount: "500", currency: "usd"]
          ]
        )

      {:ok, config: config}
    end

    test "credential for method A routes to A and succeeds", %{config: config} do
      [entry_a, _entry_b] = config.method_entries
      auth_header = build_authorization_header_for_entry(config, entry_a, %{"proof" => "valid"})

      conn =
        :get
        |> Plug.Test.conn("/premium")
        |> Plug.Conn.put_req_header("authorization", auth_header)
        |> call_plug(config)

      refute conn.halted
      conn = send_success(conn)
      {:ok, receipt} = Headers.parse_receipt(get_resp_header(conn, "payment-receipt"))
      assert receipt.method == "mock"
      assert receipt.reference == "ref_1000"
    end

    test "credential for method B routes to B and succeeds", %{config: config} do
      [_entry_a, entry_b] = config.method_entries
      auth_header = build_authorization_header_for_entry(config, entry_b, %{"token" => "valid"})

      conn =
        :get
        |> Plug.Test.conn("/premium")
        |> Plug.Conn.put_req_header("authorization", auth_header)
        |> call_plug(config)

      refute conn.halted
      conn = send_success(conn)
      {:ok, receipt} = Headers.parse_receipt(get_resp_header(conn, "payment-receipt"))
      assert receipt.method == "mockb"
      assert receipt.reference == "ref_b_500"
    end

    test "credential for unknown method returns method_unsupported", %{config: config} do
      # Build a credential with a method name that doesn't match any entry
      challenge =
        Challenge.create(
          [
            realm: config.realm,
            method: "nonexistent",
            intent: "charge",
            request: first_entry(config).request
          ],
          config.secret_key
        )

      credential = %Credential{challenge: challenge, payload: %{"proof" => "valid"}}
      auth_header = Headers.format_credential(credential)

      conn =
        :get
        |> Plug.Test.conn("/premium")
        |> Plug.Conn.put_req_header("authorization", auth_header)
        |> call_plug(config)

      assert conn.status == 400
      body = decode_json_body(conn)
      assert body["type"] =~ "method-unsupported"
      assert get_all_resp_headers(conn, "www-authenticate") == []
    end

    test "method A payload rejected by method B", %{config: config} do
      [_entry_a, entry_b] = config.method_entries
      # Send MockMethod's payload format to MockMethodB (expects "token", not "proof")
      auth_header = build_authorization_header_for_entry(config, entry_b, %{"proof" => "valid"})

      conn =
        :get
        |> Plug.Test.conn("/premium")
        |> Plug.Conn.put_req_header("authorization", auth_header)
        |> call_plug(config)

      assert conn.status == 402
      body = decode_json_body(conn)
      assert body["type"] =~ "invalid-payload"
    end
  end

  describe "multi-method cross-route replay" do
    test "credential for method A at price X rejected when method A has price Y" do
      config_cheap =
        PaymentPlug.init(
          secret_key: @secret_key,
          realm: "api.test.com",
          methods: [
            [method: MockMethod, amount: "1000", currency: "usd"],
            [method: MockMethodB, amount: "500", currency: "usd"]
          ]
        )

      config_expensive =
        PaymentPlug.init(
          secret_key: @secret_key,
          realm: "api.test.com",
          methods: [
            [method: MockMethod, amount: "5000", currency: "usd"],
            [method: MockMethodB, amount: "2500", currency: "usd"]
          ]
        )

      # Build credential for cheap MockMethod
      [entry_a, _] = config_cheap.method_entries
      auth_header = build_authorization_header_for_entry(config_cheap, entry_a, %{"proof" => "valid"})

      # Try on expensive endpoint
      conn =
        :get
        |> Plug.Test.conn("/expensive")
        |> Plug.Conn.put_req_header("authorization", auth_header)
        |> call_plug(config_expensive)

      assert conn.status == 402
      body = decode_json_body(conn)
      assert body["type"] =~ "invalid-challenge"
    end
  end

  describe "verify_credential/4 catch-all error" do
    test "unexpected error type from method returns 500 without a challenge" do
      config = init_config(method: MockMethodUnexpectedError)
      auth_header = build_authorization_header(config, %{"anything" => "value"})

      conn =
        :get
        |> Plug.Test.conn("/premium")
        |> Plug.Conn.put_req_header("authorization", auth_header)
        |> call_plug(config)

      assert conn.status == 500
      body = decode_json_body(conn)
      assert body["type"] =~ "internal-payment-error"
      assert body["detail"] == "An internal payment error occurred."
      assert Plug.Conn.get_resp_header(conn, "www-authenticate") == []
    end
  end

  describe "parse-time malformed expires (mpp-rs #377)" do
    test "malformed expires in an Authorization credential is rejected as malformed-credential" do
      # Challenge.create still accepts a bad expires (server-constructed); the wire
      # parse path now rejects it before Verifier.check_expiration/1. Verifier's
      # invalid-challenge mapping for a directly-built struct is unchanged
      # (see verifier_test.exs).
      config = init_config()
      entry = first_entry(config)

      challenge =
        Challenge.create(
          [
            realm: config.realm,
            method: entry.method.method_name(),
            intent: "charge",
            request: entry.request,
            expires: "not-a-valid-date"
          ],
          config.secret_key
        )

      credential = %Credential{challenge: challenge, payload: %{"proof" => "valid"}}
      auth_header = Headers.format_credential(credential)

      conn =
        :get
        |> Plug.Test.conn("/premium")
        |> Plug.Conn.put_req_header("authorization", auth_header)
        |> call_plug(config)

      assert conn.status == 402
      body = decode_json_body(conn)
      assert body["type"] =~ "malformed-credential"
      refute body["type"] =~ "payment-expired"
      assert body["detail"] =~ "invalid_expires"
    end
  end

  describe "session intent endpoints" do
    setup do
      store_name = :"#{__MODULE__}.session.#{System.unique_integer([:positive])}"
      start_supervised!(ETSStore.child_spec(name: store_name))

      config =
        PaymentPlug.init(
          secret_key: @secret_key,
          realm: "api.test.com",
          intent: "session",
          method: MockSessionMethod,
          amount: "10",
          currency: @session_token,
          recipient: @session_recipient,
          unit_type: "request",
          suggested_deposit: "1000",
          session_store: {ETSStore, [name: store_name]},
          method_config: %{
            "verify_open" => fn _payload, _opts ->
              {:ok,
               %{deposit: 1_000, settled: 0, close_requested: false, finalized: false, opening_commitment: <<0::256>>}}
            end,
            "verify_channel_state" => &MPP.Test.SessionChainState.mirror/2,
            "payer" => @session_payer,
            "token" => @session_token,
            "escrowContract" => @session_escrow,
            "chainId" => 42_431,
            "authorizedSigner" => SessionSigning.signer_address(),
            "verify_top_up" => fn payload, channel, _opts ->
              {:ok,
               %{
                 deposit: channel.deposit + payload.additional_deposit,
                 settled: 0,
                 close_requested: false,
                 finalized: false
               }}
            end,
            "settle_close" => fn _payload, _channel, _opts -> {:ok, %{tx_hash: "0x" <> String.duplicate("cd", 32)}} end
          },
          store: false
        )

      {:ok, config: config}
    end

    test "init builds a session challenge request", %{config: config} do
      assert config.intent == "session"
      assert [%PaymentPlug.MethodEntry{} = entry] = config.method_entries
      assert %Session{amount: "10", unit_type: "request"} = entry.charge
      assert entry.method_config["session_store"]
    end

    test "raises on an unknown intent" do
      assert_raise ArgumentError, ~r/:intent/, fn ->
        PaymentPlug.init(
          secret_key: @secret_key,
          realm: "api.test.com",
          intent: "refund",
          method: MockSessionMethod,
          amount: "10",
          currency: "usd"
        )
      end
    end

    test "402 challenge uses the session intent", %{config: config} do
      conn =
        :get
        |> Plug.Test.conn("/stream")
        |> call_plug(config)

      # --- Multi-method credential routing ---
      assert conn.status == 402
      {:ok, challenge} = Headers.parse_challenge(get_resp_header(conn, "www-authenticate"))
      assert challenge.intent == "session"
      assert decode_json_body(conn)["hint"] =~ "mocksession/session: 10 base units of #{@session_token} per request."
    end

    test "an unattested opening transaction leaves the channel without a verified payer", %{config: config} do
      for payload <- [session_open_payload(80), session_voucher_payload(200)] do
        conn = session_call(config, payload)
        refute conn.halted
        refute Map.has_key?(conn.assigns, :mpp_payer)
      end
    end

    test "open, voucher, topUp, and close succeed through the plug", %{config: config} do
      {:ok, escrow} = Onchain.Address.validate(@session_escrow)

      {:ok, raw} =
        Onchain.Tempo.Transaction.Builder.build_signed_multicall(
          private_key: SubscriptionHelpers.fee_payer_private_key(),
          chain_id: 42_431,
          calls: [%{to: escrow, value: 0, input: <<>>}],
          fee_token: @session_token,
          nonce: 0,
          gas_limit: 100_000,
          rpc_url: "https://moderato.invalid"
        )

      open_conn = session_call(config, Map.put(session_open_payload(80), "transaction", raw))
      refute open_conn.halted
      assert open_conn.assigns.mpp_payer == @session_payer
      assert %MPP.PaymentSuccessContext{intent: %Session{}, payer: @session_payer} = open_conn.assigns.mpp_payment
      open_conn = send_success(open_conn)
      {:ok, open_receipt} = Headers.parse_receipt(get_resp_header(open_conn, "payment-receipt"))
      assert open_receipt.method == "mocksession"
      assert open_receipt.extensions["action"] == "open"
      assert open_receipt.extensions["intent"] == "session"
      assert is_binary(open_receipt.extensions["challengeId"])
      assert open_receipt.extensions["acceptedCumulative"] == "80"
      assert open_receipt.extensions["spent"] == "10"
      refute Map.has_key?(open_receipt.extensions, "txHash")

      voucher_conn = session_call(config, session_voucher_payload(200))
      refute voucher_conn.halted
      assert voucher_conn.assigns.mpp_payer == @session_payer
      voucher_conn = send_success(voucher_conn)
      {:ok, voucher_receipt} = Headers.parse_receipt(get_resp_header(voucher_conn, "payment-receipt"))
      assert voucher_receipt.extensions["action"] == "voucher"
      assert voucher_receipt.extensions["intent"] == "session"
      assert is_binary(voucher_receipt.extensions["challengeId"])
      assert voucher_receipt.extensions["spent"] == "20"
      refute Map.has_key?(voucher_receipt.extensions, "txHash")

      top_up_conn = session_call(config, session_top_up_payload(100))
      refute top_up_conn.halted
      assert top_up_conn.assigns.mpp_payer == @session_payer
      top_up_conn = send_success(top_up_conn)
      {:ok, top_up_receipt} = Headers.parse_receipt(get_resp_header(top_up_conn, "payment-receipt"))
      assert top_up_receipt.extensions["action"] == "topUp"
      assert top_up_receipt.extensions["intent"] == "session"
      assert is_binary(top_up_receipt.extensions["challengeId"])

      close_conn = session_call(config, session_close_payload(200))
      refute close_conn.halted
      assert close_conn.assigns.mpp_payer == @session_payer
      close_conn = send_success(close_conn)
      {:ok, close_receipt} = Headers.parse_receipt(get_resp_header(close_conn, "payment-receipt"))
      assert close_receipt.extensions["action"] == "close"
      assert close_receipt.extensions["intent"] == "session"
      assert is_binary(close_receipt.extensions["challengeId"])
      assert close_receipt.reference == @session_channel_id
      assert close_receipt.extensions["txHash"] == "0x" <> String.duplicate("cd", 32)
    end

    test "equal session vouchers return delta-too-small through HTTP, MCP, and JSON-RPC", %{config: config} do
      refute session_call(config, session_open_payload(80)).halted
      conn = session_call(config, session_voucher_payload(80))
      assert conn.halted
      assert conn.status == 402
      assert decode_json_body(conn)["type"] == "https://paymentauth.org/problems/session/delta-too-small"

      {:ok, credential} =
        config
        |> build_authorization_header(session_voucher_payload(80))
        |> Headers.parse_credential()

      request = %{"jsonrpc" => "2.0", "id" => 1, "method" => "tools/call", "params" => %{}}
      mcp_request = Map.put(request, "params", MPP.Mcp.attach_credential(%{}, credential))
      rpc_request = JsonRpc.attach_credential(request, credential)

      for {transport, request} <- [{MPP.Mcp, mcp_request}, {JsonRpc, rpc_request}] do
        response = transport.call(request, config, fn _ -> flunk("rejected voucher reached the handler") end)
        assert response["error"]["code"] == -32_043
        assert response["error"]["data"]["httpStatus"] == 402
        assert response["error"]["data"]["problem"]["type"] == "https://paymentauth.org/problems/session/delta-too-small"
      end
    end

    test "unknown action returns 402 invalid_payload", %{config: config} do
      conn = session_call(config, %{"action" => "bearer", "channelId" => @session_channel_id})
      assert conn.status == 402
      body = decode_json_body(conn)
      assert body["type"] =~ "invalid-payload"
    end

    test "Accept-Payment */session keeps the session offer", %{config: config} do
      conn =
        :get
        |> Plug.Test.conn("/stream")
        |> Plug.Conn.put_req_header("accept-payment", "*/session")
        |> call_plug(config)

      {:ok, challenge} = Headers.parse_challenge(get_resp_header(conn, "www-authenticate"))
      assert challenge.intent == "session"
    end
  end

  describe "subscription intent endpoints" do
    test "emits a shared subscription request with Tempo access-key details" do
      config = subscription_config()

      conn = :get |> Plug.Test.conn("/subscription") |> call_plug(config)
      assert conn.status == 402

      {:ok, challenge} = Headers.parse_challenge(get_resp_header(conn, "www-authenticate"))
      {:ok, json} = Base.url_decode64(challenge.request, padding: false)
      request = Jason.decode!(json)

      assert challenge.intent == "subscription"
      assert request["periodUnit"] == "day"
      assert request["periodCount"] == "1"
      assert request["subscriptionExpires"]

      assert request["methodDetails"] == %{
               "accessKey" => %{
                 "accessKeyAddress" => SubscriptionHelpers.access_address(),
                 "keyType" => "secp256k1"
               },
               "chainId" => SubscriptionHelpers.chain_id(),
               "feePayer" => false
             }
    end

    test "quotes known Tempo tokens in exact units with the network and billing period" do
      config =
        subscription_config(currency: "0x20c0000000000000000000000000000000000000", amount: "1250000", period_count: "2")

      conn = :get |> Plug.Test.conn("/subscription") |> call_plug(config)
      assert decode_json_body(conn)["hint"] =~ "tempo/subscription: 1.25 pathUSD (testnet) every 2 days."
      refute conn.resp_body =~ SubscriptionHelpers.access_private_key()
    end

    test "rejects Tempo subscription periods that cannot be represented exactly" do
      assert_raise ArgumentError, ~r/periodUnit day or week/, fn ->
        subscription_config(period_unit: "month")
      end
    end
  end

  defp subscription_config(overrides \\ []) do
    expires =
      DateTime.utc_now()
      |> DateTime.truncate(:second)
      |> DateTime.shift(day: 30)
      |> DateTime.to_iso8601()

    opts = [
      secret_key: @secret_key,
      # --- Multi-method cross-route replay ---
      realm: "api.test.com",
      intent: "subscription",
      method: Tempo,
      amount: "1000000",
      currency: SubscriptionHelpers.token(),
      recipient: SubscriptionHelpers.recipient(),
      period_unit: "day",
      period_count: "1",
      subscription_expires: expires,
      method_config: %{
        "rpc_url" => "https://rpc.moderato.tempo.xyz",
        "chain_id" => SubscriptionHelpers.chain_id(),
        "subscription_access_key_private_key" => SubscriptionHelpers.access_private_key()
      },
      store: false
    ]

    opts |> Keyword.merge(overrides) |> PaymentPlug.init()
  end

  defp session_call(config, payload) do
    :get
    |> Plug.Test.conn("/stream")
    |> Plug.Conn.put_req_header("authorization", build_authorization_header(config, payload))
    |> call_plug(config)
  end

  defp session_open_payload(amount) do
    %{
      "action" => "open",
      "type" => "transaction",
      "channelId" => @session_channel_id,
      "transaction" => "0x76abcd",
      "cumulativeAmount" => Integer.to_string(amount),
      "signature" => session_sign(amount)
    }
  end

  # --- Coverage: unexpected verify error and malformed expires ---
  defp session_voucher_payload(amount) do
    %{
      "action" => "voucher",
      "channelId" => @session_channel_id,
      "cumulativeAmount" => Integer.to_string(amount),
      "signature" => session_sign(amount)
    }
  end

  defp session_top_up_payload(amount) do
    %{
      "action" => "topUp",
      "type" => "transaction",
      "channelId" => @session_channel_id,
      "transaction" => "0x76abcd",
      "additionalDeposit" => Integer.to_string(amount)
    }
  end

  defp session_close_payload(amount) do
    %{
      "action" => "close",
      "channelId" => @session_channel_id,
      "cumulativeAmount" => Integer.to_string(amount),
      "signature" => session_sign(amount),
      "closeSignature" => SessionSigning.sign_close_authorization(@session_channel_id, amount, @session_escrow, 42_431)
    }
  end

  defp session_sign(amount) do
    SessionSigning.sign_voucher(@session_channel_id, amount, @session_escrow, 42_431)
  end

  # Rules: refs/mppx/src/server/Mppx.ts `Https.allowsRequest` / `Https.refusal`,
  # refs/mpp-rs/src/https.rs `allows_http_request`.
  describe "require_https" do
    defp assert_https_refusal(conn) do
      assert conn.halted
      assert conn.status == 400
      assert Plug.Conn.get_resp_header(conn, "www-authenticate") == []
      assert Plug.Conn.get_resp_header(conn, "payment-required") == []
      assert Plug.Conn.get_resp_header(conn, "cache-control") == ["no-store"]
      assert ["application/problem+json" <> _] = Plug.Conn.get_resp_header(conn, "content-type")

      assert decode_json_body(conn) == %{
               "type" => "https://paymentauth.org/problems/bad-request",
               "title" => "Bad Request",
               "status" => 400,
               "detail" => "Payment requires HTTPS"
             }
    end

    defp assert_challenged(conn) do
      assert conn.status == 402
      assert [_challenge] = Plug.Conn.get_resp_header(conn, "www-authenticate")
    end

    test "answers plain HTTP to a non-loopback host with 400 and no challenge" do
      config = init_config(require_https: true)

      :get
      |> Plug.Test.conn("http://api.test.com/premium")
      |> call_plug(config)
      |> assert_https_refusal()
    end

    test "does not accept a valid credential over plain HTTP" do
      config = init_config(require_https: true)

      conn =
        :get
        |> Plug.Test.conn("http://api.test.com/premium")
        |> Plug.Conn.put_req_header("authorization", build_authorization_header(config))
        |> call_plug(config)

      assert_https_refusal(conn)
      refute Map.has_key?(conn.assigns, :mpp_receipt)
    end

    test "passes an https request: challenge without and receipt with a credential" do
      config = init_config(require_https: true)

      :get |> Plug.Test.conn("https://api.test.com/premium") |> call_plug(config) |> assert_challenged()

      paid =
        :get
        |> Plug.Test.conn("https://api.test.com/premium")
        |> Plug.Conn.put_req_header("authorization", build_authorization_header(config))
        |> call_plug(config)

      refute paid.halted
      assert %Receipt{} = paid.assigns.mpp_receipt
    end

    test "passes when the first X-Forwarded-Proto value is https" do
      config = init_config(require_https: true)

      for value <- ["https", "HTTPS", " https ", "https, http", " Https ,http"] do
        :get
        |> Plug.Test.conn("http://api.test.com/premium")
        |> Plug.Conn.put_req_header("x-forwarded-proto", value)
        |> call_plug(config)
        |> assert_challenged()
      end
    end

    test "a present X-Forwarded-Proto that is not https refuses, whatever scheme and host say" do
      config = init_config(require_https: true)

      for value <- ["http", "http, https", "", "wss"],
          url <- ["http://api.test.com/premium", "https://api.test.com/premium", "http://localhost/premium"] do
        :get
        |> Plug.Test.conn(url)
        |> Plug.Conn.put_req_header("x-forwarded-proto", value)
        |> call_plug(config)
        |> assert_https_refusal()
      end
    end

    test "passes plain HTTP to a loopback host" do
      config = init_config(require_https: true)

      for url <- [
            "http://localhost/premium",
            "http://LOCALHOST:4000/premium",
            "http://127.0.0.1:4000/premium",
            "http://127.9.9.9/premium",
            "http://[::1]:4000/premium"
          ] do
        :get |> Plug.Test.conn(url) |> call_plug(config) |> assert_challenged()
      end

      # Cowboy hands a bracketed IPv6 host to Plug.
      conn = %{Plug.Test.conn(:get, "/premium") | host: "[::1]"}
      conn |> call_plug(config) |> assert_challenged()
    end

    test "refuses hosts that only look like loopback" do
      config = init_config(require_https: true)

      for host <- ["localhost.", "app.localhost", "127.0.0.1.example.com", "10.0.0.1", "[::ffff:127.0.0.1]"] do
        conn = %{Plug.Test.conn(:get, "/premium") | host: host}
        conn |> call_plug(config) |> assert_https_refusal()
      end
    end

    test "refuses malformed hosts that start like a loopback host" do
      config = init_config(require_https: true)

      for host <- [
            "[::1]evil.com",
            "[::1]:abc",
            "[::1]:65536",
            "[localhost]",
            "[127.0.0.1]",
            "127.0.0.1:abc",
            "127.0.0.1:",
            "localhost:99999",
            "localhost:evil.com",
            "localhost@evil.com",
            " localhost"
          ] do
        conn = %{Plug.Test.conn(:get, "/premium") | host: host}
        conn |> call_plug(config) |> assert_https_refusal()

        paying = Plug.Conn.put_req_header(conn, "authorization", build_authorization_header(config))
        paying = call_plug(paying, config)
        assert_https_refusal(paying)
        refute Map.has_key?(paying.assigns, :mpp_receipt)
      end
    end

    test "refuses an x402 payment over plain HTTP before the facilitator is called" do
      test_pid = self()

      facilitator = %{
        verify: fn payload, _requirements ->
          send(test_pid, {:facilitator, :verify})
          {:ok, %{"isValid" => true, "payer" => get_in(payload, ["payload", "authorization", "from"])}}
        end,
        settle: fn payload, requirements ->
          send(test_pid, {:facilitator, :settle})

          {:ok,
           %{
             "success" => true,
             "transaction" => "0x" <> String.duplicate("ab", 32),
             "network" => requirements["network"],
             "payer" => get_in(payload, ["payload", "authorization", "from"])
           }}
        end
      }

      accept = %{
        "scheme" => "exact",
        "network" => "eip155:84532",
        "amount" => "10000",
        "asset" => "0x036CbD53842c5426634e7929541eC2318f3dCF7e",
        "payTo" => "0x70997970C51812dc3A010C7d01b50e0d17dc79C8",
        "maxTimeoutSeconds" => 300,
        "extra" => %{"name" => "USDC", "version" => "2"}
      }

      config = init_config(require_https: true, x402: [facilitator: facilitator, accepts: [accept]])

      # A payment the route accepts: signed for the offer it makes over HTTPS.
      offered = :get |> Plug.Test.conn("https://api.test.com/premium") |> call_plug(config)
      assert offered.status == 402
      [required] = Plug.Conn.get_resp_header(offered, "payment-required")
      assert {:ok, [challenge]} = MPP.X402.challenges_from_header(required)

      assert {:ok, payload} =
               MPP.X402.Exact.sign(challenge, %{private_key: MPP.Test.EVMAuthorization.private_key(), networks: [84_532]})

      {:ok, signature} = MPP.X402.Headers.encode_payment_signature(payload)

      :get
      |> Plug.Test.conn("http://api.test.com/premium")
      |> Plug.Conn.put_req_header("payment-signature", signature)
      |> call_plug(config)
      |> assert_https_refusal()

      refute_received {:facilitator, _call}

      # The same signature over HTTPS reaches the facilitator and settles.
      paid =
        :get
        |> Plug.Test.conn("https://api.test.com/premium")
        |> Plug.Conn.put_req_header("payment-signature", signature)
        |> call_plug(config)

      refute paid.halted
      assert paid.assigns.x402_settlement["success"]
      assert_received {:facilitator, :verify}
      assert_received {:facilitator, :settle}
    end

    test "is off by default and when false" do
      for config <- [init_config(), init_config(require_https: false)] do
        refute config.require_https
        :get |> Plug.Test.conn("http://api.test.com/premium") |> call_plug(config) |> assert_challenged()
      end
    end

    test "raises on a value that is not a boolean" do
      for value <- ["true", 1, nil, :yes] do
        assert_raise ArgumentError, ~r/MPP.Plug :require_https must be a boolean/, fn ->
          init_config(require_https: value)
        end
      end
    end
  end
end
