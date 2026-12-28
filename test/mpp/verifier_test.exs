defmodule MPP.VerifierTest do
  use ExUnit.Case, async: true

  alias MPP.Challenge
  alias MPP.Credential
  alias MPP.Errors
  # --- Mock Methods (no Plug dependency) ---
  alias MPP.Intents.Charge
  alias MPP.Intents.Session
  alias MPP.JCS
  alias MPP.Methods.Stripe
  alias MPP.Methods.Tempo
  alias MPP.Receipt
  alias MPP.Session.ETSStore
  alias MPP.Test.SessionChainState
  alias MPP.Test.SessionSigning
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

  defmodule MockMethodUnexpected do
    @moduledoc false
    use MPP.Method

    @impl MPP.Method
    def method_name, do: "mockunexpected"

    @impl MPP.Method
    def verify(payload, _charge) do
      {:error, Map.get(payload, "reason", :some_unknown_reason)}
    end
  end

  defmodule MockHashMethod do
    @moduledoc false
    use MPP.Method

    @impl MPP.Method
    def method_name, do: "mockhash"

    @impl MPP.Method
    def credential_types, do: ["hash"]

    @impl MPP.Method
    def verify(%{"type" => "hash", "hash" => hash}, _charge) when is_binary(hash) do
      {:ok, Receipt.new(method: method_name(), reference: hash)}
    end

    def verify(_payload, _charge) do
      {:error, Errors.new(:invalid_payload, "Expected hash payload")}
    end
  end

  defmodule MockNonceMethod do
    @moduledoc false
    use MPP.Method

    @impl MPP.Method
    def method_name, do: "mocknonce"

    @impl MPP.Method
    def verify(_payload, charge) do
      {:ok, Receipt.new(method: method_name(), reference: inspect(charge.method_details["challenge_nonce"]))}
    end
  end

  defmodule MockTransactionMethod do
    @moduledoc false
    use MPP.Method

    @impl MPP.Method
    def method_name, do: "mocktx"

    @impl MPP.Method
    # --- Test Helpers ---
    def credential_types, do: ["transaction"]

    @impl MPP.Method
    def verify(%{"type" => "transaction"}, _charge) do
      {:ok, Receipt.new(method: method_name(), reference: "tx-ok")}
    end

    def verify(_payload, _charge) do
      {:error, Errors.new(:invalid_payload, "Expected transaction payload")}
    end
  end

  @secret_key "test-secret-key-for-verifier-xxx"
  @realm "api.test.com"

  defp build_charge(overrides \\ []) do
    opts =
      Keyword.merge(
        [amount: "1000", currency: "usd"],
        overrides
      )

    {:ok, charge} = Charge.new(opts)
    charge
  end

  defp build_session(overrides \\ []) do
    opts =
      Keyword.merge(
        [
          amount: "10",
          currency: "0x3333333333333333333333333333333333333333",
          recipient: "0x2222222222222222222222222222222222222222"
        ],
        overrides
      )

    {:ok, session} = Session.new(opts)
    session
  end

  defp build_session_credential(session, payload) do
    params = [
      realm: @realm,
      method: "mocksession",
      intent: "session",
      request: encode_request(session),
      expires: future_expires()
    ]

    challenge = Challenge.create(params, @secret_key)
    %Credential{challenge: challenge, payload: payload}
  end

  defp encode_request(%Charge{} = charge) do
    charge
    |> Charge.to_request()
    |> JCS.canonicalize()
    |> Base.url_encode64(padding: false)
  end

  defp encode_request(%Session{} = session) do
    session
    |> Session.to_request()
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
    secret = Keyword.get(opts, :secret_key, @secret_key)
    realm = Keyword.get(opts, :realm, @realm)
    method_name = Keyword.get(opts, :method_name, "mock")
    payload = Keyword.get(opts, :payload, %{"proof" => "valid"})
    expires = Keyword.get(opts, :expires, future_expires())
    digest = Keyword.get(opts, :digest, nil)
    opaque = Keyword.get(opts, :opaque, nil)

    params =
      [
        realm: realm,
        method: method_name,
        intent: "charge",
        request: encode_request(charge)
      ]
      |> then(fn p -> if expires, do: Keyword.put(p, :expires, expires), else: p end)
      |> then(fn p -> if digest, do: Keyword.put(p, :digest, digest), else: p end)
      |> then(fn p -> if opaque, do: Keyword.put(p, :opaque, opaque), else: p end)

    # --- Tests ---
    challenge = Challenge.create(params, secret)
    %Credential{challenge: challenge, payload: payload}
  end

  defp verify_opts(overrides \\ []) do
    Keyword.merge(
      [
        secret_key: @secret_key,
        realm: @realm,
        method: MockMethod,
        charge: build_charge()
      ],
      overrides
    )
  end

  test "an expired challenge requires the Tempo hash marker and a current grace window" do
    marked = MPP.Challenge.Meta.with_hash_grace(nil)
    old = Base.url_encode64(~s({"_mppx_expiry_grace":"1"}), padding: false)
    expires = DateTime.utc_now() |> DateTime.shift(second: -5) |> DateTime.to_iso8601()
    hash = %{"type" => "hash", "hash" => "0x" <> String.duplicate("aa", 32)}

    for {method, opaque, payload, ms} <- [
          {Tempo, nil, hash, 30_000},
          {Tempo, old, hash, 30_000},
          {Tempo, marked, hash, 0},
          {Tempo, marked, hash, 1_000},
          {Tempo, marked, %{"type" => "transaction"}, 30_000},
          {Tempo, marked, %{"type" => "proof"}, 30_000},
          {MockHashMethod, marked, hash, 30_000}
        ] do
      credential =
        build_credential(
          method_name: method.method_name(),
          opaque: opaque,
          expires: expires,
          payload: payload
        )

      opts = verify_opts(method: method, method_config: %{"credential_grace_ms" => ms})
      assert {:error, %Errors{type: type}} = Verifier.verify(credential, opts)
      assert type =~ "payment-expired"
    end
  end

  describe "verify/2 success" do
    test "valid credential returns receipt" do
      credential = build_credential()
      opts = verify_opts()

      assert {:ok, %Receipt{} = receipt} = Verifier.verify(credential, opts)
      assert receipt.method == "mock"
      assert receipt.reference == "ref_1000"
    end

    test "with method_config merges into charge" do
      credential = build_credential()
      opts = verify_opts(method_config: %{"extra" => "data"})

      assert {:ok, %Receipt{}} = Verifier.verify(credential, opts)
    end

    test "with recipient configured and matching" do
      charge = build_charge(recipient: "acct_123")
      credential = build_credential(charge: charge)
      opts = verify_opts(charge: charge)

      assert {:ok, %Receipt{}} = Verifier.verify(credential, opts)
    end

    test "credential and endpoint with matching nil recipient" do
      charge = build_charge()
      credential = build_credential(charge: charge)
      opts = verify_opts(charge: charge)

      assert {:ok, %Receipt{}} = Verifier.verify(credential, opts)
    end
  end

  describe "verify/2 HMAC failure" do
    test "wrong secret key returns invalid_challenge" do
      credential = build_credential()
      opts = verify_opts(secret_key: "wrong-secret-xxxxxxxxxxxxxxxxxxx")

      assert {:error, %Errors{} = error} = Verifier.verify(credential, opts)
      assert error.status == 402
      assert String.contains?(error.type, "invalid-challenge")
    end
  end

  describe "verify/2 key rotation" do
    @previous_key "previous-secret-key-xxxxxxxxxxxxx"
    @unlisted_key "unlisted-secret-key-xxxxxxxxxxxxx"

    test "a challenge issued under the current or a previous key verifies" do
      opts = verify_opts(secret_key: [@secret_key, @previous_key])

      assert {:ok, %Receipt{}} = Verifier.verify(build_credential(), opts)
      assert {:ok, %Receipt{}} = Verifier.verify(build_credential(secret_key: @previous_key), opts)
    end

    test "a challenge issued under an unlisted key is rejected" do
      credential = build_credential(secret_key: @unlisted_key)
      opts = verify_opts(secret_key: [@secret_key, @previous_key])

      assert {:error, %Errors{status: 402} = error} = Verifier.verify(credential, opts)
      assert String.contains?(error.type, "invalid-challenge")
    end

    test "a previous key is no longer accepted once it is dropped from the list" do
      credential = build_credential(secret_key: @previous_key)

      assert {:error, %Errors{} = error} = Verifier.verify(credential, verify_opts(secret_key: [@secret_key]))
      assert String.contains?(error.type, "invalid-challenge")
    end

    test "every listed key is validated before verification" do
      credential = build_credential()

      assert_raise ArgumentError, ~r/secret key list must not be empty/, fn ->
        Verifier.verify(credential, verify_opts(secret_key: []))
      end

      for bad <- ["", String.duplicate("k", 31), :not_a_binary] do
        assert_raise ArgumentError, ~r/every MPP secret key in a list must be a binary of at least 32 bytes/, fn ->
          Verifier.verify(credential, verify_opts(secret_key: [@secret_key, bad]))
        end
      end
    end
  end

  describe "verify/2 method mismatch" do
    test "credential for different method returns invalid_challenge" do
      # Credential was created for "mock" method, but we verify with MockMethodUnexpected ("mockunexpected")
      credential = build_credential(method_name: "mock")
      opts = verify_opts(method: MockMethodUnexpected)

      assert {:error, %Errors{} = error} = Verifier.verify(credential, opts)
      assert String.contains?(error.type, "invalid-challenge")
      assert String.contains?(error.detail, "does not match this route's requirements")
    end
  end

  defmodule MockSessionMethod do
    @moduledoc false
    use MPP.Session.Method

    @impl MPP.Method
    def method_name, do: "mocksession"
  end

  describe "verify/2 intent mismatch" do
    test "session intent credential rejected on charge endpoint" do
      # Build a credential with intent: "session" instead of "charge"
      charge = build_charge()
      request = encode_request(charge)

      params = [
        realm: @realm,
        method: "mock",
        intent: "session",
        request: request,
        expires: future_expires()
      ]

      challenge = Challenge.create(params, @secret_key)
      credential = %Credential{challenge: challenge, payload: %{"proof" => "valid"}}
      opts = verify_opts()

      assert {:error, %Errors{} = error} = Verifier.verify(credential, opts)
      assert String.contains?(error.type, "invalid-challenge")
      assert String.contains?(error.detail, "intent 'session'")
    end

    test "charge intent credential rejected on session endpoint" do
      session = build_session()
      credential = build_credential(method_name: "mocksession")
      opts = verify_opts(method: MockSessionMethod, charge: session)

      assert {:error, %Errors{} = error} = Verifier.verify(credential, opts)
      assert String.contains?(error.type, "invalid-challenge")
      assert String.contains?(error.detail, "intent 'charge'")
    end

    test "session credential is accepted on a session endpoint" do
      store_name = :"#{__MODULE__}.#{System.unique_integer([:positive])}"
      start_supervised!(ETSStore.child_spec(name: store_name))
      session = build_session()

      channel_id = "0x5db832ef1f06a767e0561f2fe53231240f8804895a21d5804ddb15b329c73c5e"
      escrow = "0x4d50500000000000000000000000000000000000"

      payload = %{
        "action" => "open",
        "type" => "transaction",
        "channelId" => channel_id,
        "transaction" => "0x76abcd",
        "cumulativeAmount" => "80",
        "signature" => SessionSigning.sign_voucher(channel_id, 80, escrow, 42_431)
      }

      credential = build_session_credential(session, payload)

      opts =
        verify_opts(
          method: MockSessionMethod,
          charge: session,
          method_config: %{
            "session_store" => {ETSStore, [name: store_name]},
            "verify_open" => fn _payload, _opts ->
              {:ok,
               %{deposit: 1_000, settled: 0, close_requested: false, finalized: false, opening_commitment: <<0::256>>}}
            end,
            "verify_channel_state" => &SessionChainState.mirror/2,
            "payer" => "0x1111111111111111111111111111111111111111",
            "token" => "0x3333333333333333333333333333333333333333",
            "escrowContract" => escrow,
            "chainId" => 42_431,
            "authorizedSigner" => SessionSigning.signer_address()
          }
        )

      other_source = "did:pkh:eip155:42431:" <> SessionSigning.signer_address()
      assert {:error, %Errors{detail: detail}} = Verifier.verify(%{credential | source: other_source}, opts)
      assert detail =~ "source"

      payer_source = "did:pkh:eip155:42431:" <> opts[:method_config]["payer"]
      assert {:error, %Errors{detail: detail}} = Verifier.verify(%{credential | source: payer_source}, opts)
      assert detail =~ "not authenticated"
      assert {:ok, %Receipt{} = receipt} = Verifier.verify(credential, opts)
      assert receipt.extensions["action"] == "open"
    end
  end

  describe "verify/2 reusable session challenges" do
    @reusable_channel_id "0x5db832ef1f06a767e0561f2fe53231240f8804895a21d5804ddb15b329c73c5e"
    @reusable_escrow "0x4d50500000000000000000000000000000000000"
    @binding %{
      "chainId" => 42_431,
      "escrowContract" => @reusable_escrow,
      "operator" => "0x0000000000000000000000000000000000000000",
      "sessionProtocol" => "v2"
    }

    setup do
      store_name = :"#{__MODULE__}.#{System.unique_integer([:positive])}"
      start_supervised!(ETSStore.child_spec(name: store_name))

      config = %{
        "session_store" => {ETSStore, [name: store_name]},
        "verify_open" => fn _payload, _opts ->
          {:ok, %{deposit: 1_000, settled: 0, close_requested: false, finalized: false, opening_commitment: <<0::256>>}}
        end,
        "verify_channel_state" => &SessionChainState.mirror/2,
        "payer" => "0x1111111111111111111111111111111111111111",
        "authorizedSigner" => SessionSigning.signer_address()
      }

      {:ok, config: config}
    end

    test "are rejected by default when the quoted amount differs", %{config: config} do
      assert {:error, %Errors{detail: "Request parameters do not match this endpoint"}} =
               Verifier.verify(quoted(reusable_session("10"), open(80)), route("25", config))
    end

    test "pay for later requests at the route's own price", %{config: config} do
      config = Map.put(config, "reusable_challenges", true)
      quote = reusable_session("10", suggested_deposit: "500")
      challenge = quoted(quote, open(80)).challenge

      assert {:ok, opened} = Verifier.verify(%Credential{challenge: challenge, payload: open(80)}, route("10", config))
      assert opened.extensions["spent"] == "10"

      assert {:ok, charged} =
               Verifier.verify(%Credential{challenge: challenge, payload: voucher(90)}, route("25", config))

      assert charged.extensions["spent"] == "35"
      assert charged.extensions["units"] == 2

      assert {:error, %Errors{detail: "insufficient channel balance"}} =
               Verifier.verify(%Credential{challenge: challenge, payload: voucher(100)}, route("66", config))
    end

    test "stay bound to route and channel terms", %{config: config} do
      config = Map.put(config, "reusable_challenges", true)

      changed = [
        [currency: "0x4444444444444444444444444444444444444444"],
        [recipient: "0x5555555555555555555555555555555555555555"],
        [unit_type: "token"],
        [method_details: %{@binding | "chainId" => 4217}],
        [method_details: %{@binding | "escrowContract" => "0x6666666666666666666666666666666666666666"}],
        [method_details: %{@binding | "operator" => "0x7777777777777777777777777777777777777777"}],
        [method_details: %{@binding | "sessionProtocol" => "v1"}],
        [method_details: Map.delete(@binding, "operator")]
      ]

      for terms <- changed do
        credential = quoted(reusable_session("10", terms), open(80))
        assert {:error, %Errors{type: type}} = Verifier.verify(credential, route("10", config))
        assert String.contains?(type, "invalid-challenge"), "accepted a challenge with #{inspect(terms)}"
      end
    end

    test "still expire, and other opaque values are refused", %{config: config} do
      config = Map.put(config, "reusable_challenges", true)
      past = DateTime.utc_now() |> DateTime.shift(minute: -1) |> DateTime.to_iso8601()

      assert {:error, %Errors{detail: "Challenge has expired"}} =
               Verifier.verify(quoted(reusable_session("10"), open(80), past), route("25", config))

      opaque = Base.url_encode64(~s({"route":"b"}), padding: false)

      assert {:error, %Errors{detail: "Credential opaque data" <> _}} =
               Verifier.verify(quoted(reusable_session("10"), open(80)), [opaque: opaque] ++ route("25", config))
    end

    test "never relax a charge", %{config: _config} do
      credential = build_credential()
      opts = verify_opts(charge: build_charge(amount: "2000"), method_config: %{"reusable_challenges" => true})

      assert {:error, %Errors{detail: "Request parameters do not match this endpoint"}} =
               Verifier.verify(credential, opts)
    end

    defp reusable_session(amount, overrides \\ []),
      do: build_session(Keyword.merge([amount: amount, unit_type: "request", method_details: @binding], overrides))

    defp route(amount, config),
      do: verify_opts(method: MockSessionMethod, charge: reusable_session(amount), method_config: config)

    defp quoted(session, payload, expires \\ future_expires()) do
      params = [
        realm: @realm,
        method: "mocksession",
        intent: "session",
        request: encode_request(session),
        expires: expires
      ]

      %Credential{challenge: Challenge.create(params, @secret_key), payload: payload}
    end

    defp open(amount),
      do: Map.merge(voucher(amount), %{"action" => "open", "type" => "transaction", "transaction" => "0x76abcd"})

    defp voucher(amount) do
      %{
        "action" => "voucher",
        "channelId" => @reusable_channel_id,
        "cumulativeAmount" => Integer.to_string(amount),
        "signature" => SessionSigning.sign_voucher(@reusable_channel_id, amount, @reusable_escrow, 42_431)
      }
    end
  end

  describe "verify/2 realm mismatch" do
    test "tampered echoed realm returns invalid_challenge (Tier-2, HMAC uses server realm)" do
      credential = build_credential()
      tampered = %{credential | challenge: %{credential.challenge | realm: "other.realm.com"}}
      opts = verify_opts()

      assert {:error, %Errors{} = error} = Verifier.verify(tampered, opts)
      assert String.contains?(error.type, "invalid-challenge")
      assert String.contains?(error.detail, "realm 'other.realm.com'")
    end
  end

  describe "verify/2 expiration" do
    test "expired challenge returns payment_expired" do
      expired = DateTime.utc_now() |> DateTime.shift(minute: -1) |> DateTime.to_iso8601()
      credential = build_credential(expires: expired)
      opts = verify_opts()

      assert {:error, %Errors{} = error} = Verifier.verify(credential, opts)
      assert String.contains?(error.type, "payment-expired")
    end

    test "malformed expires is distinguished from expired (invalid_challenge, not payment_expired)" do
      credential = build_credential(expires: "not-a-date")
      opts = verify_opts()

      assert {:error, %Errors{} = error} = Verifier.verify(credential, opts)
      assert String.contains?(error.type, "invalid-challenge")
      refute String.contains?(error.type, "payment-expired")
      assert String.contains?(error.detail, "ISO 8601")
    end

    test "non-expired challenge passes" do
      future = DateTime.utc_now() |> DateTime.shift(minute: 5) |> DateTime.to_iso8601()
      credential = build_credential(expires: future)
      opts = verify_opts()

      assert {:ok, %Receipt{}} = Verifier.verify(credential, opts)
    end

    test "nil expires returns invalid_challenge" do
      charge = build_charge()

      challenge =
        Challenge.create(
          [
            realm: @realm,
            method: "mock",
            intent: "charge",
            request: encode_request(charge)
          ],
          @secret_key
        )

      credential = %Credential{challenge: challenge, payload: %{"proof" => "valid"}}
      assert credential.challenge.expires == nil

      assert {:error, %Errors{} = error} = Verifier.verify(credential, verify_opts(charge: charge))
      assert String.contains?(error.type, "invalid-challenge")
      assert String.contains?(error.detail, "expires")
    end
  end

  describe "verify/2 request mismatch" do
    test "wrong amount returns invalid_challenge" do
      credential = build_credential()
      opts = verify_opts(charge: build_charge(amount: "2000"))

      assert {:error, %Errors{} = error} = Verifier.verify(credential, opts)
      assert String.contains?(error.type, "invalid-challenge")
    end

    test "wrong currency returns invalid_challenge" do
      credential = build_credential()
      opts = verify_opts(charge: build_charge(currency: "eur"))

      assert {:error, %Errors{} = error} = Verifier.verify(credential, opts)
      assert String.contains?(error.type, "invalid-challenge")
    end

    test "wrong recipient returns invalid_challenge" do
      charge = build_charge(recipient: "acct_123")
      credential = build_credential(charge: charge)
      opts = verify_opts(charge: build_charge(recipient: "acct_456"))

      assert {:error, %Errors{} = error} = Verifier.verify(credential, opts)
      assert String.contains?(error.type, "invalid-challenge")
    end

    test "different description prevents cross-route replay" do
      charge_a = build_charge(description: "Service A")
      charge_b = build_charge(description: "Service B")
      credential = build_credential(charge: charge_a)
      opts = verify_opts(charge: charge_b)

      assert {:error, %Errors{} = error} = Verifier.verify(credential, opts)
      assert String.contains?(error.type, "invalid-challenge")
    end

    test "different method_details prevents cross-route replay" do
      charge_a = build_charge(method_details: %{"networkId" => "mainnet"})
      charge_b = build_charge(method_details: %{"networkId" => "testnet"})
      credential = build_credential(charge: charge_a)
      opts = verify_opts(charge: charge_b)

      assert {:error, %Errors{} = error} = Verifier.verify(credential, opts)
      assert String.contains?(error.type, "invalid-challenge")
    end

    test "credential with recipient rejected on endpoint without recipient" do
      charge_with = build_charge(recipient: "acct_123")
      charge_without = build_charge()
      credential = build_credential(charge: charge_with)
      opts = verify_opts(charge: charge_without)

      assert {:error, %Errors{} = error} = Verifier.verify(credential, opts)
      assert String.contains?(error.type, "invalid-challenge")
    end
  end

  describe "verify/2 opaque mismatch" do
    test "matching opaque passes" do
      opaque = "eyJyb3V0ZSI6ImEifQ"
      credential = build_credential(opaque: opaque)
      opts = verify_opts(opaque: opaque)

      assert {:ok, %Receipt{}} = Verifier.verify(credential, opts)
    end

    test "credential opaque rejected when endpoint has none" do
      credential = build_credential(opaque: "eyJyb3V0ZSI6ImEifQ")
      opts = verify_opts()

      assert {:error, %Errors{} = error} = Verifier.verify(credential, opts)
      assert String.contains?(error.type, "invalid-challenge")
      assert String.contains?(error.detail, "opaque")
    end

    test "missing credential opaque rejected when endpoint expects opaque" do
      credential = build_credential()
      opts = verify_opts(opaque: "eyJyb3V0ZSI6ImEifQ")

      assert {:error, %Errors{} = error} = Verifier.verify(credential, opts)
      assert String.contains?(error.type, "invalid-challenge")
      assert String.contains?(error.detail, "opaque")
    end

    test "wrong opaque rejected" do
      credential = build_credential(opaque: "eyJyb3V0ZSI6ImEifQ")
      opts = verify_opts(opaque: "eyJyb3V0ZSI6ImIifQ")

      assert {:error, %Errors{} = error} = Verifier.verify(credential, opts)
      assert String.contains?(error.type, "invalid-challenge")
      assert String.contains?(error.detail, "opaque")
    end
  end

  describe "verify/2 digest mismatch" do
    test "matching digest passes" do
      digest = "sha-256=X48E9qOokqqrvdts8nOJRJN3OWDUoyWxBf7kbu9DBPE"
      credential = build_credential(digest: digest)
      opts = verify_opts(digest: digest, request_body: :none)

      assert {:ok, %Receipt{}} = Verifier.verify(credential, opts)
    end

    test "credential digest rejected when endpoint has none" do
      credential = build_credential(digest: "sha-256=X48E9qOokqqrvdts8nOJRJN3OWDUoyWxBf7kbu9DBPE")
      opts = verify_opts()

      assert {:error, %Errors{} = error} = Verifier.verify(credential, opts)
      assert String.contains?(error.type, "invalid-challenge")
      assert String.contains?(error.detail, "digest")
    end

    test "wrong digest rejected" do
      credential = build_credential(digest: "sha-256=X48E9qOokqqrvdts8nOJRJN3OWDUoyWxBf7kbu9DBPE")
      opts = verify_opts(digest: "sha-256=Y48E9qOokqqrvdts8nOJRJN3OWDUoyWxBf7kbu9DBPE")

      assert {:error, %Errors{} = error} = Verifier.verify(credential, opts)
      assert String.contains?(error.type, "invalid-challenge")
      assert String.contains?(error.detail, "digest")
    end
  end

  describe "verify/2 method verification failure" do
    test "method returns structured error" do
      credential = build_credential(payload: %{"proof" => "invalid"})
      opts = verify_opts()

      assert {:error, %Errors{} = error} = Verifier.verify(credential, opts)
      assert String.contains?(error.type, "verification-failed")
    end

    test "method returns missing payload error" do
      credential = build_credential(payload: %{})
      opts = verify_opts()

      assert {:error, %Errors{} = error} = Verifier.verify(credential, opts)
      assert String.contains?(error.type, "invalid-payload")
    end

    test "unstructured method errors cannot masquerade as challenge failures" do
      for reason <- [:invalid_challenge, :payment_expired, :request_mismatch, "private endpoint", %{secret: "value"}] do
        credential = build_credential(method_name: "mockunexpected", payload: %{"reason" => reason})
        assert {:error, error} = Verifier.verify(credential, verify_opts(method: MockMethodUnexpected))
        assert error == Errors.new(:internal_payment_error, "An internal payment error occurred.")
      end
    end

    test "method returns unexpected error atom" do
      credential = build_credential(method_name: "mockunexpected")
      opts = verify_opts(method: MockMethodUnexpected)

      assert {:error, %Errors{} = error} = Verifier.verify(credential, opts)
      assert String.contains?(error.type, "internal-payment-error")
      assert error.status == 500
      assert error.detail == "An internal payment error occurred."
      refute error.detail =~ "some_unknown_reason"
    end
  end

  describe "verify/2 malformed request payload" do
    test "non-map JSON in challenge request returns structured error" do
      # Craft a credential where the request field is base64url("[]") — valid JSON but not a map
      malformed_request = Base.url_encode64("[]", padding: false)

      params = [
        realm: @realm,
        method: "mock",
        intent: "charge",
        request: malformed_request,
        expires: future_expires()
      ]

      challenge = Challenge.create(params, @secret_key)
      credential = %Credential{challenge: challenge, payload: %{"proof" => "valid"}}
      opts = verify_opts()

      assert {:error, %Errors{} = error} = Verifier.verify(credential, opts)
      assert String.contains?(error.type, "invalid-challenge")
    end
  end

  describe "verify/2 request body digest" do
    setup do
      body = ~s({"amount":"1000"})
      digest = MPP.BodyDigest.compute(body)
      %{body: body, credential: build_credential(digest: digest), opts: verify_opts(digest: digest)}
    end

    test "a matching body passes", %{body: body, credential: credential, opts: opts} do
      assert {:ok, %Receipt{}} = Verifier.verify(credential, opts ++ [request_body: {:ok, body}])
    end

    test "a per-request digest must cover the exact nonempty body", %{body: body, credential: credential} do
      opts = verify_opts(digest: true, request_body: {:ok, body})
      assert {:ok, %Receipt{}} = Verifier.verify(credential, opts)

      for other <- [build_credential(), build_credential(digest: MPP.BodyDigest.compute(body <> " "))] do
        assert {:error, %Errors{detail: "Request body does not match the challenge digest"}} =
                 Verifier.verify(other, opts)
      end
    end

    test "an empty HTTP body accepts no digest or the digest of empty bytes", %{credential: credential} do
      opts = verify_opts(digest: true, request_body: {:ok, ""})
      assert {:ok, %Receipt{}} = Verifier.verify(build_credential(), opts)
      assert {:ok, %Receipt{}} = Verifier.verify(build_credential(digest: MPP.BodyDigest.compute("")), opts)

      assert {:error, %Errors{detail: "Request body does not match the challenge digest"}} =
               Verifier.verify(credential, opts)
    end

    test "a transport without a body accepts a digest-free per-request challenge", %{credential: credential} do
      opts = verify_opts(digest: true, request_body: :none)
      assert {:ok, %Receipt{}} = Verifier.verify(build_credential(), opts)

      assert {:error, %Errors{detail: "Credential digest does not match this endpoint"}} =
               Verifier.verify(credential, opts)
    end

    test "an unavailable body fails per-request verification even without a challenge digest", %{credential: bound} do
      for credential <- [bound, build_credential()], body_opts <- [[], [request_body: :unavailable]] do
        assert {:error, %Errors{detail: detail}} = Verifier.verify(credential, verify_opts([digest: true] ++ body_opts))
        assert detail =~ "not available"
      end
    end

    test "a different body is invalid-challenge", %{credential: credential, opts: opts} do
      for body <- ["", ~s({"amount":"9999"})] do
        assert {:error, %Errors{type: type, detail: "Request body does not match the challenge digest"}} =
                 Verifier.verify(credential, opts ++ [request_body: {:ok, body}])

        assert type =~ "invalid-challenge"
      end
    end

    test "an unavailable body is invalid-challenge", %{credential: credential, opts: opts} do
      assert {:error, %Errors{type: type, detail: detail}} =
               Verifier.verify(credential, opts ++ [request_body: :unavailable])

      assert type =~ "invalid-challenge"
      assert detail =~ "not available"
    end

    test "a transport without a request body says so", %{credential: credential, opts: opts} do
      assert {:ok, %Receipt{}} = Verifier.verify(credential, opts ++ [request_body: :none])
    end

    # mpp-rs refuses a digest-bound credential verified without a body
    # (refs/mpp-rs/src/server/mpp/verify.rs).
    test "leaving the body out is invalid-challenge", %{credential: credential, opts: opts} do
      assert {:error, %Errors{type: type, detail: detail}} = Verifier.verify(credential, opts)
      assert type =~ "invalid-challenge"
      assert detail =~ "not available"
    end

    test "the reference SDKs' digest encodings match", %{body: body} do
      [_digest, hash] = Regex.run(~r/\Asha-256=:(.+):\z/, MPP.BodyDigest.compute(body))

      for digest <- ["sha-256=:#{hash}:", "sha-256=#{hash}", "sha-256=" <> String.trim_trailing(hash, "=")] do
        credential = build_credential(digest: digest)
        opts = verify_opts(digest: digest)

        assert {:ok, %Receipt{}} = Verifier.verify(credential, opts ++ [request_body: {:ok, body}])
        assert {:error, %Errors{}} = Verifier.verify(credential, opts ++ [request_body: {:ok, body <> " "}])
      end
    end

    # mppx compares the submitted digest normalized (refs/mppx/src/server/Mppx.ts,
    # `BodyDigest_internal.normalize`): a challenge in flight keeps the form it
    # was issued with, whatever form the route computes now.
    test "a challenge digest in one form matches a route digest in the other", %{body: body} do
      byte_sequence = MPP.BodyDigest.compute(body)
      [_digest, hash] = Regex.run(~r/\Asha-256=:(.+):\z/, byte_sequence)
      bare = "sha-256=" <> hash
      unpadded = "sha-256=:" <> String.trim_trailing(hash, "=") <> ":"

      pairs = [
        {bare, byte_sequence},
        {byte_sequence, bare},
        {unpadded, byte_sequence},
        {bare, unpadded}
      ]

      for {issued, route} <- pairs do
        credential = build_credential(digest: issued)
        opts = verify_opts(digest: route)

        assert {:ok, %Receipt{}} = Verifier.verify(credential, opts ++ [request_body: {:ok, body}])

        assert {:error, %Errors{detail: "Request body does not match the challenge digest"}} =
                 Verifier.verify(credential, opts ++ [request_body: {:ok, body <> " "}])
      end
    end

    test "digests of different bodies do not match in any form", %{body: body} do
      [_digest, other] = Regex.run(~r/\Asha-256=:(.+):\z/, MPP.BodyDigest.compute(body <> " "))

      for issued <- ["sha-256=" <> other, "sha-256=:#{other}:"] do
        credential = build_credential(digest: issued)
        opts = verify_opts(digest: MPP.BodyDigest.compute(body), request_body: {:ok, body})

        assert {:error, %Errors{detail: "Credential digest does not match this endpoint"}} =
                 Verifier.verify(credential, opts)
      end
    end

    test "a body is ignored when the challenge has no digest", %{body: body} do
      assert {:ok, %Receipt{}} = Verifier.verify(build_credential(), verify_opts(request_body: {:ok, body}))
    end
  end

  describe "verify/2 required opts validation" do
    # mpp-rs `validate_secret_key` (refs/mpp-rs/src/protocol/core/binding.rs).
    test "a secret key shorter than 32 bytes raises" do
      credential = build_credential()

      for key <- ["", String.duplicate("k", 31), :not_a_binary] do
        assert_raise ArgumentError, ~r/secret key must be a binary of at least 32 bytes/, fn ->
          Verifier.verify(credential, verify_opts(secret_key: key))
        end
      end
    end

    test "missing secret_key raises" do
      credential = build_credential()
      opts = Keyword.delete(verify_opts(), :secret_key)

      assert_raise ArgumentError, ~r/secret_key/, fn ->
        Verifier.verify(credential, opts)
      end
    end

    test "missing realm raises" do
      credential = build_credential()
      opts = Keyword.delete(verify_opts(), :realm)

      assert_raise ArgumentError, ~r/realm/, fn ->
        Verifier.verify(credential, opts)
      end
    end

    test "missing method raises" do
      credential = build_credential()
      opts = Keyword.delete(verify_opts(), :method)

      assert_raise ArgumentError, ~r/method/, fn ->
        Verifier.verify(credential, opts)
      end
    end

    test "missing charge raises" do
      credential = build_credential()
      opts = Keyword.delete(verify_opts(), :charge)

      assert_raise ArgumentError, ~r/charge/, fn ->
        Verifier.verify(credential, opts)
      end
    end
  end

  describe "verify/2 issuance nonce" do
    defp opaque(json), do: Base.url_encode64(json, padding: false)

    test "matches the route opaque without the nonce, in either member order" do
      echoed = opaque(~S({"_mpp_nonce":"q83vEjRWeJCrze8SNFZ4kA","route":"a","order":"one"}))
      credential = build_credential(opaque: echoed)

      assert {:ok, %Receipt{}} =
               Verifier.verify(credential, verify_opts(opaque: opaque(~S({"order":"one","route":"a"}))))
    end

    test "ignores the nonce key of earlier mppx releases" do
      credential = build_credential(opaque: opaque(~S({"_mppx_nonce":"legacy","route":"a"})))
      assert {:ok, %Receipt{}} = Verifier.verify(credential, verify_opts(opaque: opaque(~S({"route":"a"}))))
    end

    test "a challenge holding only a nonce matches a route without opaque" do
      credential = build_credential(opaque: opaque(~S({"_mpp_nonce":"q83vEjRWeJCrze8SNFZ4kA"})))
      assert {:ok, %Receipt{}} = Verifier.verify(credential, verify_opts())
    end

    test "rejects another member, a missing member and a nonce-only challenge on a route with opaque" do
      route = verify_opts(opaque: opaque(~S({"route":"a"})))

      for echoed <- [
            ~S({"_mpp_nonce":"q83vEjRWeJCrze8SNFZ4kA","route":"b"}),
            ~S({"_mpp_nonce":"q83vEjRWeJCrze8SNFZ4kA","route":"a","extra":"1"}),
            ~S({"_mpp_nonce":"q83vEjRWeJCrze8SNFZ4kA"})
          ] do
        assert {:error, %Errors{type: type, detail: detail}} =
                 Verifier.verify(build_credential(opaque: opaque(echoed)), route)

        assert type =~ "invalid-challenge"
        assert detail =~ "opaque"
      end
    end

    test "rejects a challenge with members on a route without opaque" do
      credential = build_credential(opaque: opaque(~S({"_mpp_nonce":"q83vEjRWeJCrze8SNFZ4kA","route":"a"})))
      assert {:error, %Errors{detail: detail}} = Verifier.verify(credential, verify_opts())
      assert detail =~ "opaque"
    end

    test "tells the method whether the verified challenge carries a nonce" do
      opts = verify_opts(method: MockNonceMethod)

      with_nonce = build_credential(method_name: "mocknonce", opaque: opaque(~S({"_mpp_nonce":"q83vEjRWeJCrze8SNFZ4kA"})))
      assert {:ok, %Receipt{reference: "true"}} = Verifier.verify(with_nonce, opts)

      without = build_credential(method_name: "mocknonce")
      assert {:ok, %Receipt{reference: "false"}} = Verifier.verify(without, opts)
    end

    test "a method_config value cannot stand in for the challenge's nonce" do
      opts = verify_opts(method: MockNonceMethod, method_config: %{"challenge_nonce" => true})
      credential = build_credential(method_name: "mocknonce")

      assert {:ok, %Receipt{reference: "false"}} = Verifier.verify(credential, opts)
    end
  end

  describe "verify/2 hash credential type" do
    # mpp-rs PaymentPayload hash vector (refs/mpp-rs/src/protocol/core/challenge.rs)
    @mpp_rs_hash %{"type" => "hash", "hash" => "0xdef123"}
    # mppx Tempo Methods.test.ts `schema: validates hash payload`
    @mppx_hash %{
      "type" => "hash",
      "hash" => "0x1a2b3c4d5e6f7890abcdef1234567890abcdef1234567890abcdef1234567890"
    }

    test "accepts the mpp-rs hash vector on a hash-capable method" do
      credential = build_credential(method_name: "mockhash", payload: @mpp_rs_hash)
      opts = verify_opts(method: MockHashMethod)

      assert {:ok, %Receipt{method: "mockhash", reference: "0xdef123"}} =
               Verifier.verify(credential, opts)
    end

    test "accepts the mppx Tempo hash vector on a hash-capable method" do
      credential = build_credential(method_name: "mockhash", payload: @mppx_hash)
      opts = verify_opts(method: MockHashMethod)

      assert {:ok, %Receipt{reference: "0x1a2b3c4d5e6f7890abcdef1234567890abcdef1234567890abcdef1234567890"}} =
               Verifier.verify(credential, opts)
    end

    test "rejects a well-formed hash credential against a method that does not accept hash" do
      credential = build_credential(payload: @mpp_rs_hash)
      opts = verify_opts()

      assert {:error, %Errors{} = error} = Verifier.verify(credential, opts)
      assert String.contains?(error.type, "invalid-payload")
      assert error.detail == ~s(type="hash" is not accepted by this payment method)
    end

    test "rejects a well-formed hash credential against Stripe (SPT, not hash)" do
      credential = build_credential(method_name: "stripe", payload: @mpp_rs_hash)
      opts = verify_opts(method: Stripe)

      assert {:error, %Errors{} = error} = Verifier.verify(credential, opts)
      assert String.contains?(error.type, "invalid-payload")
      assert error.detail == ~s(type="hash" is not accepted by this payment method)
    end

    test "rejects the mpp-rs hash-with-signature vector as malformed" do
      credential = build_credential(method_name: "mockhash", payload: %{"type" => "hash", "signature" => "0xdef123"})
      opts = verify_opts(method: MockHashMethod)

      assert {:error, %Errors{} = error} = Verifier.verify(credential, opts)
      assert String.contains?(error.type, "invalid-payload")
      assert error.detail == "hash payload requires 'hash' field"
    end

    test "rejects type=hash with an empty or non-string hash field" do
      for bad <- [%{"type" => "hash", "hash" => ""}, %{"type" => "hash", "hash" => 1}] do
        credential = build_credential(method_name: "mockhash", payload: bad)
        opts = verify_opts(method: MockHashMethod)

        assert {:error, %Errors{} = error} = Verifier.verify(credential, opts)
        assert String.contains?(error.type, "invalid-payload")
        assert error.detail == "hash payload requires 'hash' field"
      end
    end

    test "does not type-gate an untyped payload" do
      untyped = build_credential(payload: %{"proof" => "valid"})
      assert {:ok, %Receipt{}} = Verifier.verify(untyped, verify_opts())
    end

    test "rejects any typed payload whose type the method does not accept" do
      for type <- ["transaction", "proof"] do
        credential = build_credential(payload: %{"type" => type, "signature" => "0xabc"})

        assert {:error, %Errors{} = error} = Verifier.verify(credential, verify_opts())
        assert String.contains?(error.type, "invalid-payload")
        assert error.detail == ~s(type="#{type}" is not accepted by this payment method)
      end
    end

    test "rejects a typed non-hash payload against Stripe (SPT, not typed)" do
      credential = build_credential(method_name: "stripe", payload: %{"type" => "transaction", "signature" => "0xabc"})
      opts = verify_opts(method: Stripe)

      assert {:error, %Errors{} = error} = Verifier.verify(credential, opts)
      assert String.contains?(error.type, "invalid-payload")
      assert error.detail == ~s(type="transaction" is not accepted by this payment method)
    end

    test "accepts a typed payload the method declares in credential_types/0" do
      credential = build_credential(method_name: "mocktx", payload: %{"type" => "transaction", "signature" => "0xabc"})
      opts = verify_opts(method: MockTransactionMethod)

      assert {:ok, %Receipt{method: "mocktx", reference: "tx-ok"}} = Verifier.verify(credential, opts)
    end

    test "rejects a payload whose type is not a string" do
      credential = build_credential(payload: %{"type" => 123, "proof" => "valid"})

      assert {:error, %Errors{} = error} = Verifier.verify(credential, verify_opts())
      assert String.contains?(error.type, "invalid-payload")
      assert error.detail == "credential payload 'type' must be a string"
    end
  end
end
