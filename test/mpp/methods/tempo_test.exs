defmodule MPP.Methods.TempoTest do
  # async: false — these tests start MPP.Test.TempoMemoryStore, whose Agent is
  # registered under the global name __MODULE__. Two async modules starting it
  # concurrently raise {:already_started, pid} and, worse, share one dedup table.
  use ExUnit.Case, async: false
  use ExUnitProperties

  import MPP.Test.TempoTestHelpers

  alias MPP.Errors
  alias MPP.Intents.Charge
  alias MPP.Methods.Tempo
  alias MPP.Methods.Tempo.CredentialGrace
  alias MPP.Methods.Tempo.FeePayerPolicy
  alias MPP.Methods.Tempo.HostedFeePayer
  alias MPP.Methods.Tempo.MachineToken
  alias MPP.Receipt
  alias MPP.Tempo.ConCacheStore
  alias MPP.Test.BroadcastRecordFaultStore
  alias MPP.Test.FailingPutStore
  alias MPP.Test.FaultyDeleteStore
  alias MPP.Test.HostedRecordFaultStore
  alias MPP.Test.SubscriptionHelpers
  alias MPP.Test.TempoMemoryStore
  alias MPP.Test.TempoTestHelpers
  alias Onchain.Signer.Secp256k1
  alias Onchain.Tempo.Transaction
  alias Onchain.Tempo.Transaction.Builder, as: TempoTxBuilder

  @rpc_url "https://rpc.moderato.tempo.xyz"
  @token_address "0x20C0000000000000000000000000000000000000"
  @recipient "0x1234567890AbcdEF1234567890aBcDeF12345678"
  @tx_hash "0x" <> String.duplicate("ab", 32)
  @property_runs 20
  @evm_address_bytes 20
  @payer "0x1111111111111111111111111111111111111111"
  @realm "api.test.com"
  @challenge_id "challenge-test-1"

  defmodule SponsorLifecycleStore do
    @moduledoc false
    @behaviour MPP.Tempo.Store

    alias MPP.Tempo.Store

    @state_key {__MODULE__, :state}
    @update_count_key {__MODULE__, :update_count}
    @fail_on_update_key {__MODULE__, :fail_on_update}
    @hooks_key {__MODULE__, :hooks}

    @spec configure(pos_integer(), map()) :: :ok
    def configure(fail_on_update, hooks \\ %{}) do
      Process.put(@state_key, %{})
      Process.put(@update_count_key, 0)
      Process.put(@fail_on_update_key, fail_on_update)
      Process.put(@hooks_key, hooks)
      :ok
    end

    # Hooks run before the store call they name (`:check_and_mark` or
    # `{:update, n}`), so a test can model a slow store at an exact step.
    defp run_hook(event) do
      case Map.fetch(Process.get(@hooks_key, %{}), event) do
        {:ok, hook} -> hook.()
        :error -> :ok
      end
    end

    @impl Store
    def get(key) do
      case Map.fetch(state(), key) do
        {:ok, value} -> {:ok, value}
        :error -> :not_found
      end
    end

    @impl Store
    def put(key, value) do
      Process.put(@state_key, Map.put(state(), key, value))
      :ok
    end

    @impl Store
    def put(key, value, opts) do
      send(self(), {:put_with_ttl, key, value, Keyword.fetch!(opts, :ttl_ms)})
      put(key, value)
    end

    @impl Store
    def check_and_mark(key, value) do
      run_hook(:check_and_mark)

      if Map.has_key?(state(), key) do
        {:error, :already_exists}
      else
        put(key, value)
      end
    end

    @impl Store
    def check_and_mark_ttl(key, value, ttl_ms) do
      send(self(), {:claim_ttl, key, ttl_ms})
      check_and_mark(key, value)
    end

    @impl Store
    def update(key, fun, _opts) do
      update_count = Process.get(@update_count_key, 0) + 1
      Process.put(@update_count_key, update_count)
      run_hook({:update, update_count})

      if update_count == Process.get(@fail_on_update_key) do
        {:error, :forced_failure}
      else
        # ERC-20 Transfer(address,address,uint256) topic
        apply_update(key, fun.(Map.get(state(), key, :not_found)))
      end
    end

    # TIP-20 TransferWithMemo(address,address,uint256,bytes32) topic
    defp apply_update(key, {:put, value, result}) do
      Process.put(@state_key, Map.put(state(), key, value))
      {:ok, result}
    end

    defp apply_update(key, {:delete, result}) do
      Process.put(@state_key, Map.delete(state(), key))
      {:ok, result}
    end

    # Simulate what Plug does: merge method_config into charge.method_details.
    # Dedup is on by default now; these verification-logic tests opt out
    # (`store: false`) so the app-started shared default store doesn't carry the
    # fixed @tx_hash across async tests. Dedup is covered by the dedicated dedup
    # describes below (which set their own store).
    defp apply_update(_key, {:noop, result}), do: {:ok, result}
    defp state, do: Process.get(@state_key, %{})
  end

  @transfer_topic "0xddf252ad1be2c89b69c2b068fc378daa952ba7f163c4a11628f55a4df523b3ef"
  @transfer_with_memo_topic "0x57bc7354aa85aed339e000bccffabbc529466af35f0772c8f8ee1145927de7f0"

  @test_memo "0x" <> String.duplicate("ab", 32)

  setup do
    {:ok, charge} =
      Charge.new(
        amount: "1000000",
        currency: @token_address,
        recipient: @recipient
      )

    charge = %{
      charge
      | method_details: %{
          "rpc_url" => @rpc_url,
          "chain_id" => 42_431,
          "req_options" => [plug: {Req.Test, Tempo}],
          "store" => false,
          "confirmation_timeout_ms" => 200,
          "receipt_poll_interval_ms" => 5
        }
    }

    {:ok, charge: charge}
  end

  describe "method_name/0" do
    test "returns \"tempo\"" do
      assert Tempo.method_name() == "tempo"
    end
  end

  describe "validate_config!/1" do
    test "returns :ok with valid config" do
      assert :ok = Tempo.validate_config!(%{"rpc_url" => @rpc_url})
    end

    test "raises on missing rpc_url" do
      assert_raise ArgumentError, ~r/rpc_url/, fn ->
        Tempo.validate_config!(%{})
      end
    end

    test "raises on nil rpc_url" do
      assert_raise ArgumentError, ~r/rpc_url/, fn ->
        Tempo.validate_config!(%{"rpc_url" => nil})
      end
    end

    test "the presentation window ends exactly at expiry plus grace" do
      expiry = ~U[2026-01-01 00:00:00.000000Z]
      deadline = DateTime.add(expiry, 500, :millisecond)
      assert CredentialGrace.before_deadline?(expiry, 500, DateTime.add(deadline, -1, :microsecond))
      refute CredentialGrace.before_deadline?(expiry, 500, deadline)
      refute CredentialGrace.before_deadline?(expiry, 0, expiry)
      assert {:error, %Errors{type: type}} = CredentialGrace.presentation_expiry(%{"challenge_expires" => "not-a-date"})
      assert type =~ "invalid-challenge"

      assert {:error, %Errors{type: internal}} =
               CredentialGrace.check_settlement(%{}, %{block_hash: nil}, DateTime.shift(DateTime.utc_now(), second: -5))

      assert internal =~ "internal-payment-error"
    end

    test "Plug.init validates grace and marks only challenges issued with it enabled" do
      opts = [
        secret_key: String.duplicate("k", 32),
        realm: @realm,
        method: Tempo,
        amount: "1000000",
        currency: @token_address,
        recipient: @recipient
      ]

      init = fn config -> MPP.Plug.init(opts ++ [method_config: Map.put(config, "rpc_url", @rpc_url)]) end

      for invalid <- [-1, 300_001, 1.5, nil, "1000"] do
        assert_raise ArgumentError, ~r/credential_grace_ms/, fn -> init.(%{"credential_grace_ms" => invalid}) end
      end

      for {config, enabled} <- [
            {%{}, false},
            {%{"credential_grace_ms" => 0}, false},
            {%{"credential_grace_ms" => 300_000}, true}
          ] do
        route = init.(config)
        [entry] = route.method_entries
        challenge = MPP.Plug.generate_challenge(route, entry)
        assert MPP.Challenge.Meta.hash_grace?(challenge.opaque) == enabled
        assert MPP.Challenge.verify(challenge, route.secret_key) == :ok
      end
    end

    test "accepts nil memo" do
      assert :ok = Tempo.validate_config!(%{"rpc_url" => @rpc_url, "memo" => nil})
    end

    test "raises when a static memo is configured" do
      for memo <- ["0x" <> String.duplicate("ab", 32), String.duplicate("ab", 32), "0xdead", 12_345] do
        assert_raise ArgumentError, ~r/static "memo" option was removed/, fn ->
          Tempo.validate_config!(%{"rpc_url" => @rpc_url, "memo" => memo})
        end
      end
    end

    test "Plug.init rejects a static memo and names the challenge's attribution memo" do
      assert_raise ArgumentError, ~r/bound by the challenge's attribution memo/, fn ->
        MPP.Plug.init(
          secret_key: String.duplicate("k", 32),
          realm: @realm,
          method: Tempo,
          amount: "1000000",
          currency: @token_address,
          method_config: %{"rpc_url" => @rpc_url, "memo" => @test_memo}
        )
      end
    end

    test "Plug.init requires a pull mode and sufficient validity for sponsored charges" do
      init = fn amount, expires_in, extra ->
        MPP.Plug.init(
          secret_key: String.duplicate("k", 32),
          realm: @realm,
          method: Tempo,
          amount: amount,
          currency: @token_address,
          recipient: @recipient,
          expires_in: expires_in,
          method_config:
            Map.merge(
              %{
                "rpc_url" => @rpc_url,
                "fee_payer" => true,
                "fee_payer_private_key" => String.duplicate("11", 32),
                "fee_token" => @token_address,
                "store" => ConCacheStore
              },
              extra
            )
        )
      end

      for extra <- [%{}, %{"supported_modes" => ["pull", "push"]}] do
        assert_raise ArgumentError, ~r/must expire at least 15 seconds after issuance \(expires_in 14\)/, fn ->
          init.("1000000", 14, extra)
        end
      end

      assert %{} = init.("1000000", 15, %{})
      assert %{} = init.("0", 14, %{})
      assert %{} = init.("1000000", 15, %{"supported_modes" => ["push", "pull"]})

      assert_raise ArgumentError, ~r/fee-sponsored routes require "pull" in "supported_modes"/, fn ->
        init.("1000000", 300, %{"supported_modes" => ["push"]})
      end

      # The floor follows the TTL challenges are issued with, not a
      # method_config "expires_in" override in either direction.
      assert_raise ArgumentError, ~r/must expire at least 15 seconds after issuance \(expires_in 14\)/, fn ->
        init.("1000000", 14, %{"expires_in" => 300})
      end

      config = init.("1000000", 15, %{"expires_in" => 5})
      before = DateTime.utc_now()
      conn = MPP.Plug.call(Plug.Test.conn(:get, "/resource"), config)
      issued_by = DateTime.utc_now()
      assert conn.status == 402
      [header] = Plug.Conn.get_resp_header(conn, "www-authenticate")
      {:ok, challenge} = MPP.Headers.parse_challenge(header)
      {:ok, expires, _offset} = DateTime.from_iso8601(challenge.expires)
      assert DateTime.diff(expires, before) >= 14
      assert DateTime.diff(expires, issued_by) <= 15
    end

    test "accepts boolean require_presenter_binding" do
      assert :ok = Tempo.validate_config!(%{"rpc_url" => @rpc_url, "require_presenter_binding" => true})
      assert :ok = Tempo.validate_config!(%{"rpc_url" => @rpc_url, "require_presenter_binding" => false})
    end

    test "accepts a zero-arity clock and rejects other clock values" do
      assert :ok = Tempo.validate_config!(%{"rpc_url" => @rpc_url, "clock" => fn -> 0 end})

      for clock <- [1_000, fn _arg -> 0 end, "now"] do
        assert_raise ArgumentError, ~r/clock must be a zero-arity function/, fn ->
          Tempo.validate_config!(%{"rpc_url" => @rpc_url, "clock" => clock})
        end
      end
    end

    test "accepts positive receipt timing overrides and rejects anything else" do
      for key <- ["confirmation_timeout_ms", "receipt_poll_interval_ms"] do
        assert :ok = Tempo.validate_config!(%{"rpc_url" => @rpc_url, key => 250})

        for value <- [0, -1, 1.5, "250"] do
          assert_raise ArgumentError, ~r/#{key} must be a positive integer, got: /, fn ->
            Tempo.validate_config!(%{"rpc_url" => @rpc_url, key => value})
          end
        end
      end
    end

    test "default_currencies/1 has no default for a chain that is not Tempo" do
      assert [_ousd, _usdc_e] = Tempo.default_currencies(4217)
      assert [_ousd, _path_usd] = Tempo.default_currencies(42_431)

      assert_raise ArgumentError, ~r/explicit currency required for chain ID 1\b/, fn ->
        Tempo.default_currencies(1)
      end
    end

    test "raises on non-boolean require_presenter_binding" do
      assert_raise ArgumentError, ~r/require_presenter_binding.*boolean/, fn ->
        Tempo.validate_config!(%{"rpc_url" => @rpc_url, "require_presenter_binding" => "yes"})
      end
    end

    test "rejects either machine token as charge currency regardless of opt-in" do
      for chain_id <- [4217, 42_431], deployment <- MachineToken.deployments(chain_id), enabled <- [true, false] do
        assert_raise ArgumentError, ~r/settlement currency.*machine_token_enabled/, fn ->
          Tempo.validate_config!(%{
            "rpc_url" => @rpc_url,
            "chain_id" => chain_id,
            "currency" => String.downcase(deployment.token),
            "machine_token_enabled" => enabled
          })
        end
      end
    end

    test "accepts machine_token_enabled true on Moderato (default chain)" do
      assert :ok = Tempo.validate_config!(%{"rpc_url" => @rpc_url, "machine_token_enabled" => true})
    end

    test "accepts machine_token_enabled true on Tempo mainnet" do
      assert :ok = Tempo.validate_config!(%{"rpc_url" => @rpc_url, "chain_id" => 4217, "machine_token_enabled" => true})
    end

    test "accepts machine_token_enabled false" do
      assert :ok = Tempo.validate_config!(%{"rpc_url" => @rpc_url, "machine_token_enabled" => false})
    end

    test "raises when machine_token_enabled is true on an unsupported chain" do
      assert_raise ArgumentError, ~r/machine tokens are not supported on chain ID 1/, fn ->
        Tempo.validate_config!(%{"rpc_url" => @rpc_url, "chain_id" => 1, "machine_token_enabled" => true})
      end
    end

    test "raises on non-boolean machine_token_enabled" do
      assert_raise ArgumentError, ~r/machine_token_enabled.*boolean/, fn ->
        Tempo.validate_config!(%{"rpc_url" => @rpc_url, "machine_token_enabled" => "yes"})
      end
    end

    test "accepts supported_modes lists of pull and/or push" do
      assert :ok = Tempo.validate_config!(%{"rpc_url" => @rpc_url, "supported_modes" => ["pull"]})
      assert :ok = Tempo.validate_config!(%{"rpc_url" => @rpc_url, "supported_modes" => ["push"]})
      assert :ok = Tempo.validate_config!(%{"rpc_url" => @rpc_url, "supported_modes" => ["push", "pull"]})
    end

    test "raises on empty or invalid supported_modes" do
      assert_raise ArgumentError, ~r/"supported_modes" must be a non-empty list/, fn ->
        Tempo.validate_config!(%{"rpc_url" => @rpc_url, "supported_modes" => []})
      end

      assert_raise ArgumentError, ~r/"supported_modes" must be a non-empty list/, fn ->
        Tempo.validate_config!(%{"rpc_url" => @rpc_url, "supported_modes" => ["Pull"]})
      end

      assert_raise ArgumentError, ~r/"supported_modes" must be a non-empty list/, fn ->
        Tempo.validate_config!(%{"rpc_url" => @rpc_url, "supported_modes" => "pull"})
      end
    end

    test "rejects malformed sponsorship store references and policy containers" do
      sponsor_config = %{
        "rpc_url" => @rpc_url,
        "fee_payer" => true,
        "fee_payer_private_key" => "59c6995e998f97a5a0044966f0945389dc9e86dae88c7a8412f4603b6b78690d",
        "fee_token" => @token_address
      }

      assert_raise ArgumentError, ~r/:store tuple form/, fn ->
        Tempo.validate_config!(Map.put(sponsor_config, "store", {TempoMemoryStore, []}))
      end

      assert_raise ArgumentError, ~r/fee_payer_policy must be a map/, fn ->
        Tempo.validate_config!(Map.merge(sponsor_config, %{"store" => ConCacheStore, "fee_payer_policy" => :invalid}))
      end
    end
  end

  describe "challenge_method_details/1" do
    test "returns chainId and feePayer with defaults", %{charge: charge} do
      charge = %{charge | method_details: %{"rpc_url" => @rpc_url}}
      details = Tempo.challenge_method_details(charge)

      assert details["chainId"] == 42_431
      assert details["feePayer"] == false
      refute Map.has_key?(details, "memo")
      refute Map.has_key?(details, "supportedModes")
    end

    test "uses configured chain_id", %{charge: charge} do
      charge = %{charge | method_details: %{"chain_id" => 4217}}
      details = Tempo.challenge_method_details(charge)

      assert details["chainId"] == 4217
    end

    test "includes feePayer when configured", %{charge: charge} do
      charge = %{charge | method_details: %{"fee_payer" => true}}
      details = Tempo.challenge_method_details(charge)

      assert details["feePayer"] == true
    end

    test "never emits memo, even when method_details still carries one", %{charge: charge} do
      memo = "0x" <> String.duplicate("ab", 32)
      charge = %{charge | method_details: %{"memo" => memo}}
      details = Tempo.challenge_method_details(charge)

      refute Map.has_key?(details, "memo")
    end

    test "omits memo when not configured", %{charge: charge} do
      details = Tempo.challenge_method_details(charge)

      refute Map.has_key?(details, "memo")
    end

    test "handles nil method_details" do
      {:ok, charge} = Charge.new(amount: "1000", currency: @token_address)
      details = Tempo.challenge_method_details(charge)

      assert details["chainId"] == 42_431
      assert details["feePayer"] == false
    end

    test "includes presenterBinding when required", %{charge: charge} do
      charge = %{charge | method_details: %{"require_presenter_binding" => true}}
      details = Tempo.challenge_method_details(charge)

      assert details["presenterBinding"] == true
    end

    test "omits presenterBinding when not required", %{charge: charge} do
      refute Map.has_key?(Tempo.challenge_method_details(charge), "presenterBinding")

      charge = %{charge | method_details: %{"require_presenter_binding" => false}}
      refute Map.has_key?(Tempo.challenge_method_details(charge), "presenterBinding")
    end

    test "includes machineTokenEnabled only when enabled", %{charge: charge} do
      refute Map.has_key?(Tempo.challenge_method_details(charge), "machineTokenEnabled")

      charge = %{charge | method_details: %{"machine_token_enabled" => false}}
      refute Map.has_key?(Tempo.challenge_method_details(charge), "machineTokenEnabled")

      charge = %{charge | method_details: %{"machine_token_enabled" => true}}
      assert Tempo.challenge_method_details(charge)["machineTokenEnabled"] == true
    end

    test "includes supportedModes only when configured", %{charge: charge} do
      refute Map.has_key?(Tempo.challenge_method_details(charge), "supportedModes")

      charge = %{charge | method_details: %{"supported_modes" => ["push", "pull"]}}
      assert Tempo.challenge_method_details(charge)["supportedModes"] == ["push", "pull"]

      charge = %{charge | method_details: %{"supported_modes" => ["pull"]}}
      assert Tempo.challenge_method_details(charge)["supportedModes"] == ["pull"]
    end
  end

  describe "verify/2 — hash credential" do
    setup %{charge: charge}, do: {:ok, charge: bind_challenge(charge)}

    test "is refused for a challenge without an issuance nonce", %{charge: charge} do
      stub_receipt(bound_receipt())
      charge = put_in(charge.method_details["challenge_nonce"], false)

      assert {:error, %Errors{type: type, detail: "hash credentials need a challenge with a nonce"}} =
               TempoTestHelpers.verify_nonced(%{"type" => "hash", "hash" => @tx_hash}, charge)

      assert type =~ "invalid-challenge"
    end

    test "is refused when nothing reports a nonce for the challenge", %{charge: charge} do
      stub_receipt(bound_receipt())

      for details <- [charge.method_details, Map.put(charge.method_details, "challenge_nonce", "true")] do
        assert {:error, %Errors{type: type, detail: "hash credentials need a challenge with a nonce"}} =
                 Tempo.verify(%{"type" => "hash", "hash" => @tx_hash}, %{charge | method_details: details})

        assert type =~ "invalid-challenge"
      end
    end

    test "requires a non-empty challenge id and realm before RPC", %{charge: charge} do
      parent = self()

      Req.Test.stub(Tempo, fn conn ->
        send(parent, :rpc_called)
        Req.Test.json(conn, receipt_body(bound_receipt()))
      end)

      details = Map.put(charge.method_details, "challenge_nonce", true)

      keys = ["challenge_id", "realm"]
      invalid_details = for key <- keys, value <- [nil, "", 123], do: Map.put(details, key, value)
      missing_details = [Map.drop(details, keys) | Enum.map(keys, &Map.delete(details, &1))]

      for invalid <- missing_details ++ invalid_details do
        assert {:error, %Errors{type: type, detail: "hash credentials need a challenge_id and realm"}} =
                 Tempo.verify(%{"type" => "hash", "hash" => @tx_hash}, %{charge | method_details: invalid})

        assert type =~ "invalid-challenge"
        refute_received :rpc_called
      end
    end

    test "is verified for a challenge with an issuance nonce", %{charge: charge} do
      stub_receipt(bound_receipt())
      charge = put_in(charge.method_details["challenge_nonce"], true)

      assert {:ok, %Receipt{reference: @tx_hash}} =
               TempoTestHelpers.verify_nonced(%{"type" => "hash", "hash" => @tx_hash}, charge)
    end

    test "returns receipt on successful Transfer match", %{charge: charge} do
      stub_receipt(bound_receipt())

      payload = %{"type" => "hash", "hash" => @tx_hash}
      assert {:ok, %Receipt{} = receipt} = TempoTestHelpers.verify_nonced(payload, charge)
      assert receipt.method == "tempo"
      assert receipt.reference == @tx_hash
      assert receipt.status == "success"
      assert receipt.timestamp
    end

    test "accepts hash credential source matching transfer sender", %{charge: charge} do
      charge = %{
        charge
        | method_details: Map.put(charge.method_details, "credential_source", "did:pkh:eip155:42431:#{@payer}")
      }

      stub_receipt(bound_receipt(from: @payer))

      payload = %{"type" => "hash", "hash" => @tx_hash}
      assert {:ok, %Receipt{}} = TempoTestHelpers.verify_nonced(payload, charge)
    end

    test "a marked hash claim lasts through the maximum grace on a server with a shorter window", %{charge: charge} do
      :ok = SponsorLifecycleStore.configure(0)
      expires = DateTime.shift(DateTime.utc_now(), second: 30)

      charge = %{
        charge
        | method_details:
            Map.merge(charge.method_details, %{
              "challenge_id" => @challenge_id,
              "realm" => @realm,
              "challenge_expires" => DateTime.to_iso8601(expires),
              "challenge_hash_grace" => true,
              "credential_grace_ms" => 5000,
              "store" => SponsorLifecycleStore
            })
      }

      payload = %{"type" => "hash", "hash" => @tx_hash}
      stub_receipt(success_receipt(logs: [transfer_with_memo_log(memo: attribution_memo(@realm, @challenge_id))]))
      before = DateTime.utc_now()
      assert {:ok, %Receipt{}} = TempoTestHelpers.verify_nonced(payload, charge)
      assert_received {:claim_ttl, "mpp:charge:" <> @tx_hash, ttl_ms}
      assert ttl_ms >= DateTime.diff(expires, DateTime.utc_now(), :millisecond) + 330_000
      assert ttl_ms <= DateTime.diff(expires, before, :millisecond) + 330_000
    end

    test "late hashes require a matching inclusion block strictly before expiry, down to the millisecond", %{
      charge: charge
    } do
      sec = System.os_time(:second) - 5
      expiry_ms = sec * 1000 + 500
      expires = expiry_ms |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601()

      charge = %{
        charge
        | method_details:
            Map.merge(charge.method_details, %{
              "challenge_id" => @challenge_id,
              "realm" => @realm,
              "challenge_expires" => expires,
              "challenge_hash_grace" => true,
              "credential_grace_ms" => 30_000
            })
      }

      receipt = success_receipt(logs: [transfer_with_memo_log(memo: attribution_memo(@realm, @challenge_id))])
      hash = receipt["blockHash"]
      payload = %{"type" => "hash", "hash" => @tx_hash}

      for timestamp <- [expiry_ms - 1, expiry_ms, expiry_ms + 1, nil] do
        Req.Test.stub(Tempo, fn conn ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          request = Jason.decode!(body)

          result =
            case request do
              %{"method" => "eth_getTransactionReceipt", "params" => [@tx_hash]} ->
                receipt

              %{"method" => "eth_getBlockByHash", "params" => [^hash, false]} ->
                %{
                  "hash" => hash,
                  "timestamp" => Onchain.Hex.encode_quantity(sec),
                  "timestampMillis" => timestamp && Onchain.Hex.encode_quantity(timestamp)
                }

              %{"method" => "eth_getTransactionByHash", "params" => [@tx_hash]} ->
                nil
            end

          Req.Test.json(conn, %{"jsonrpc" => "2.0", "id" => request["id"], "result" => result})
        end)

        case timestamp do
          nil ->
            assert {:error, %Errors{type: type}} = TempoTestHelpers.verify_nonced(payload, charge)
            assert type =~ "internal"

          ms when ms < expiry_ms ->
            assert {:ok, %Receipt{reference: @tx_hash}} = TempoTestHelpers.verify_nonced(payload, charge)

          _late ->
            assert {:error, %Errors{type: type}} = TempoTestHelpers.verify_nonced(payload, charge)
            assert type =~ "payment-expired"
        end
      end
    end

    test "accepts auto-attribution memo bound to the challenge", %{charge: charge} do
      memo = attribution_memo(@realm, @challenge_id)
      stub_receipt(success_receipt(logs: [transfer_with_memo_log(memo: memo)]))

      payload = %{"type" => "hash", "hash" => @tx_hash}
      assert {:ok, %Receipt{}} = TempoTestHelpers.verify_nonced(payload, charge)
    end

    test "rejects plain transfer when challenge binding context requires attribution memo", %{charge: charge} do
      stub_receipt(success_receipt())

      payload = %{"type" => "hash", "hash" => @tx_hash}
      assert {:error, %Errors{} = error} = TempoTestHelpers.verify_nonced(payload, charge)
      assert error.type =~ "verification-failed"
      assert error.detail =~ "No matching Transfer"
    end

    test "rejects auto-attribution memo bound to a different challenge", %{charge: charge} do
      memo = attribution_memo(@realm, "other-challenge")
      stub_receipt(success_receipt(logs: [transfer_with_memo_log(memo: memo)]))

      payload = %{"type" => "hash", "hash" => @tx_hash}
      assert {:error, %Errors{} = error} = TempoTestHelpers.verify_nonced(payload, charge)
      assert error.type =~ "verification-failed"
      assert error.detail =~ "No matching Transfer"
    end

    test "rejects a memo whose bytes are the right length but not attribution-tagged", %{charge: charge} do
      # 32 bytes (correct memo length) but without the "mpp" attribution tag/version prefix.
      untagged_memo = "0x" <> String.duplicate("00", 32)
      stub_receipt(success_receipt(logs: [transfer_with_memo_log(memo: untagged_memo)]))

      payload = %{"type" => "hash", "hash" => @tx_hash}
      assert {:error, %Errors{} = error} = TempoTestHelpers.verify_nonced(payload, charge)
      assert error.type =~ "verification-failed"
      assert error.detail =~ "No matching Transfer"
    end

    test "rejects a memo whose byte length is not the attribution length", %{charge: charge} do
      # Too short to be a valid 32-byte attribution memo.
      short_memo = "0xabcd"
      stub_receipt(success_receipt(logs: [transfer_with_memo_log(memo: short_memo)]))

      payload = %{"type" => "hash", "hash" => @tx_hash}
      assert {:error, %Errors{} = error} = TempoTestHelpers.verify_nonced(payload, charge)
      assert error.type =~ "verification-failed"
      assert error.detail =~ "No matching Transfer"
    end

    test "rejects hash credential source with wrong chain", %{charge: charge} do
      charge = %{
        charge
        | method_details: Map.put(charge.method_details, "credential_source", "did:pkh:eip155:1:#{@payer}")
      }

      payload = %{"type" => "hash", "hash" => @tx_hash}
      assert {:error, %Errors{} = error} = TempoTestHelpers.verify_nonced(payload, charge)
      assert error.type =~ "invalid-payload"
      assert error.detail =~ "source"
    end

    test "rejects hash credential source that does not match transfer sender", %{charge: charge} do
      charge = %{
        charge
        | method_details: Map.put(charge.method_details, "credential_source", "did:pkh:eip155:42431:#{@payer}")
      }

      wrong_payer = "0x2222222222222222222222222222222222222222"

      stub_receipt(bound_receipt(from: wrong_payer))

      payload = %{"type" => "hash", "hash" => @tx_hash}
      assert {:error, %Errors{} = error} = TempoTestHelpers.verify_nonced(payload, charge)
      assert error.type =~ "verification-failed"
      assert error.detail =~ "No matching Transfer"
    end

    test "returns error on missing hash field", %{charge: charge} do
      payload = %{"type" => "hash"}
      assert {:error, %Errors{} = error} = TempoTestHelpers.verify_nonced(payload, charge)
      assert error.type =~ "invalid-payload"
    end

    test "returns error on empty hash", %{charge: charge} do
      payload = %{"type" => "hash", "hash" => ""}
      assert {:error, %Errors{} = error} = TempoTestHelpers.verify_nonced(payload, charge)
      assert error.type =~ "invalid-payload"
    end

    test "returns error on invalid hash format", %{charge: charge} do
      payload = %{"type" => "hash", "hash" => "0xnothex"}
      assert {:error, %Errors{} = error} = TempoTestHelpers.verify_nonced(payload, charge)
      assert error.type =~ "invalid-payload"
    end

    test "returns error on missing type field", %{charge: charge} do
      payload = %{"hash" => @tx_hash}
      assert {:error, %Errors{} = error} = TempoTestHelpers.verify_nonced(payload, charge)
      assert error.type =~ "invalid-payload"
    end

    test "returns error for unsupported type", %{charge: charge} do
      payload = %{"type" => "unknown"}
      assert {:error, %Errors{} = error} = TempoTestHelpers.verify_nonced(payload, charge)
      assert error.type =~ "invalid-payload"
    end

    test "returns error when transaction not found", %{charge: charge} do
      stub_receipt_response(%{"jsonrpc" => "2.0", "result" => nil, "id" => 1})

      payload = %{"type" => "hash", "hash" => @tx_hash}
      assert {:error, %Errors{} = error} = TempoTestHelpers.verify_nonced(payload, charge)
      assert error.type =~ "internal-payment-error"
      assert error.detail == "An internal payment error occurred."
    end

    test "returns error when transaction reverted", %{charge: charge} do
      stub_receipt(reverted_receipt())

      payload = %{"type" => "hash", "hash" => @tx_hash}
      assert {:error, %Errors{} = error} = TempoTestHelpers.verify_nonced(payload, charge)
      assert error.type =~ "verification-failed"
      assert error.detail =~ "reverted"
    end

    test "returns error when amount mismatches", %{charge: charge} do
      # Receipt has transfer for 999999 instead of 1000000
      receipt = bound_receipt(amount: 999_999)
      stub_receipt(receipt)

      payload = %{"type" => "hash", "hash" => @tx_hash}
      assert {:error, %Errors{} = error} = TempoTestHelpers.verify_nonced(payload, charge)
      assert error.type =~ "verification-failed"
      assert error.detail =~ "No matching Transfer"
    end

    test "returns error when recipient mismatches", %{charge: charge} do
      receipt = bound_receipt(to: "0x0000000000000000000000000000000000000000")
      stub_receipt(receipt)

      payload = %{"type" => "hash", "hash" => @tx_hash}
      assert {:error, %Errors{} = error} = TempoTestHelpers.verify_nonced(payload, charge)
      assert error.type =~ "verification-failed"
    end

    property "rejects generated amount and recipient mismatches", %{charge: charge} do
      check all(
              fault <- StreamData.member_of([:amount, :recipient]),
              wrong_amount <- StreamData.integer(1..999_999),
              wrong_recipient <- generated_address_except(@recipient),
              max_runs: @property_runs
            ) do
        receipt =
          case fault do
            :amount -> bound_receipt(amount: wrong_amount)
            :recipient -> bound_receipt(to: wrong_recipient)
          end

        stub_receipt(receipt)

        assert {:error, %Errors{} = error} =
                 TempoTestHelpers.verify_nonced(%{"type" => "hash", "hash" => @tx_hash}, charge)

        assert error.detail =~ "No matching Transfer"
      end
    end

    property "rejects generated unsupported authorization dispatch types", %{charge: charge} do
      check all(
              type <-
                :alphanumeric
                |> StreamData.string(min_length: 1, max_length: 20)
                |> StreamData.filter(&(&1 not in Tempo.credential_types())),
              max_runs: @property_runs
            ) do
        assert {:error, %Errors{} = error} = TempoTestHelpers.verify_nonced(%{"type" => type}, charge)
        assert error.type =~ "invalid-payload"
      end
    end

    test "returns error when token mismatches", %{charge: charge} do
      receipt = bound_receipt(token: "0x0000000000000000000000000000000000000001")
      stub_receipt(receipt)

      payload = %{"type" => "hash", "hash" => @tx_hash}
      assert {:error, %Errors{} = error} = TempoTestHelpers.verify_nonced(payload, charge)
      assert error.type =~ "verification-failed"
    end

    test "returns error when no Transfer events in logs", %{charge: charge} do
      receipt = success_receipt(logs: [])
      stub_receipt(receipt)

      payload = %{"type" => "hash", "hash" => @tx_hash}
      assert {:error, %Errors{} = error} = TempoTestHelpers.verify_nonced(payload, charge)
      assert error.type =~ "verification-failed"
    end

    test "returns error on RPC error response", %{charge: charge} do
      stub_receipt_response(%{
        "jsonrpc" => "2.0",
        "error" => %{"code" => -32_000, "message" => "internal error"},
        "id" => 1
      })

      payload = %{"type" => "hash", "hash" => @tx_hash}
      assert {:error, %Errors{} = error} = TempoTestHelpers.verify_nonced(payload, charge)
      assert error.type =~ "internal-payment-error"
      assert error.detail == "An internal payment error occurred."
    end

    test "returns error on network failure", %{charge: charge} do
      Req.Test.stub(Tempo, fn conn ->
        Req.Test.transport_error(conn, :econnrefused)
      end)

      payload = %{"type" => "hash", "hash" => @tx_hash}
      assert {:error, %Errors{} = error} = TempoTestHelpers.verify_nonced(payload, charge)
      assert error.type =~ "internal-payment-error"
      assert error.detail == "An internal payment error occurred."
    end

    test "returns error on unexpected RPC response body", %{charge: charge} do
      Req.Test.stub(Tempo, fn conn ->
        conn
        |> Plug.Conn.put_status(500)
        |> Req.Test.json(%{"oops" => true})
      end)

      payload = %{"type" => "hash", "hash" => @tx_hash}
      assert {:error, %Errors{} = error} = TempoTestHelpers.verify_nonced(payload, charge)
      assert error.type =~ "internal-payment-error"
      assert error.detail == "An internal payment error occurred."
    end

    test "rejects transaction with invalid hex in signature field", %{charge: charge} do
      payload = %{"type" => "transaction", "signature" => "0xdeadbeef"}
      assert {:error, %Errors{} = error} = TempoTestHelpers.verify_nonced(payload, charge)
      assert error.type =~ "verification-failed"
      assert error.detail =~ "Not a Tempo transaction"
    end

    test "preserves external_id in receipt", %{charge: charge} do
      charge = %{charge | external_id: "order-42"}
      stub_receipt(bound_receipt())

      payload = %{"type" => "hash", "hash" => @tx_hash}
      assert {:ok, %Receipt{} = receipt} = TempoTestHelpers.verify_nonced(payload, charge)
      assert receipt.external_id == "order-42"
    end

    test "returns error on non-numeric charge amount", %{charge: charge} do
      charge = %{charge | amount: "not_a_number"}
      stub_receipt(bound_receipt())

      payload = %{"type" => "hash", "hash" => @tx_hash}
      assert {:error, %Errors{} = error} = TempoTestHelpers.verify_nonced(payload, charge)
      assert error.type =~ "verification-failed"
      assert error.detail =~ "not a valid integer"
    end

    test "verifies RPC request body contains correct method and hash", %{charge: charge} do
      test_pid = self()

      Req.Test.stub(Tempo, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        send(test_pid, {:rpc_request, Jason.decode!(body)})
        Req.Test.json(conn, %{"jsonrpc" => "2.0", "result" => bound_receipt(), "id" => 1})
      end)

      payload = %{"type" => "hash", "hash" => @tx_hash}
      assert {:ok, %Receipt{}} = TempoTestHelpers.verify_nonced(payload, charge)

      assert_received {:rpc_request, request}
      assert request["method"] == "eth_getTransactionReceipt"
      assert request["params"] == [@tx_hash]
    end
  end

  describe "verify/2 — static memo cannot disable attribution binding" do
    setup %{charge: charge} do
      charge = %{
        charge
        | method_details:
            Map.merge(charge.method_details, %{
              "memo" => @test_memo,
              "challenge_id" => @challenge_id,
              "realm" => @realm
            })
      }

      {:ok, charge: charge}
    end

    test "rejects a receipt whose memo is only the configured static value", %{charge: charge} do
      stub_receipt(success_receipt(logs: [transfer_with_memo_log(memo: @test_memo)]))

      assert {:error, %Errors{} = error} = TempoTestHelpers.verify_nonced(%{"type" => "hash", "hash" => @tx_hash}, charge)
      assert error.type =~ "verification-failed"
      assert error.detail =~ "No matching Transfer"
    end

    test "accepts a challenge-bound attribution memo despite a static memo in method_details", %{charge: charge} do
      memo = attribution_memo(@realm, @challenge_id)
      stub_receipt(success_receipt(logs: [transfer_with_memo_log(memo: memo)]))

      assert {:ok, %Receipt{}} = TempoTestHelpers.verify_nonced(%{"type" => "hash", "hash" => @tx_hash}, charge)
    end

    test "rejects a plain transfer even when a static memo is configured", %{charge: charge} do
      stub_receipt(success_receipt())

      assert {:error, %Errors{} = error} = TempoTestHelpers.verify_nonced(%{"type" => "hash", "hash" => @tx_hash}, charge)
      assert error.detail =~ "No matching Transfer"
    end

    test "rejects a transaction call whose attribution memo is for another challenge or realm, before any RPC",
         %{charge: charge} do
      test_pid = self()

      Req.Test.stub(Tempo, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        send(test_pid, {:rpc, Jason.decode!(body)["method"]})
        Req.Test.json(conn, %{"jsonrpc" => "2.0", "result" => success_receipt(), "id" => 1})
      end)

      for memo <- [attribution_memo(@realm, "another-challenge"), attribution_memo("other.example", @challenge_id)] do
        calldata = transfer_with_memo_calldata(@recipient, 1_000_000, memo)
        tx_hex = build_tempo_tx(calls: [build_call(@token_address, calldata)], chain_id: 42_431)

        assert {:error, %Errors{} = error} =
                 TempoTestHelpers.verify_nonced(%{"type" => "transaction", "signature" => tx_hex}, charge)

        assert error.type =~ "verification-failed"
        assert error.detail =~ "not bound to this challenge"
      end

      refute_received {:rpc, _}
    end

    test "an unsponsored payment call requires the bound memo before simulation", %{charge: charge} do
      record_chain_mismatch_rpc_calls()
      bound = attribution_memo(@realm, @challenge_id)
      other_version = "0x" <> binary_part(strip_0x(bound), 0, 8) <> "02" <> binary_part(strip_0x(bound), 10, 54)

      for calldata <- [
            transfer_calldata(@recipient, 1_000_000),
            transfer_with_memo_calldata(@recipient, 1_000_000, @test_memo),
            transfer_with_memo_calldata(@recipient, 1_000_000, other_version)
          ] do
        tx_hex = build_tempo_tx(calls: [build_call(@token_address, calldata)], chain_id: 42_431)

        assert {:error, %Errors{detail: "Payment memo is not bound to this challenge"}} =
                 TempoTestHelpers.verify_nonced(%{"type" => "transaction", "signature" => tx_hex}, charge)
      end

      refute_received {:rpc_call, _method}
    end

    test "a transaction with partial challenge context cannot settle", %{charge: charge} do
      {payload, _key} = bound_transaction_payload()
      record_chain_mismatch_rpc_calls()

      for missing <- ["realm", "challenge_id"] do
        partial = update_in(charge.method_details, &Map.delete(&1, missing))

        assert {:error, %Errors{detail: "Payment memo is not bound to this challenge"}} =
                 TempoTestHelpers.verify_nonced(payload, partial)
      end

      refute_received {:rpc_call, _method}
    end

    test "an unsponsored payment receipt requires the bound memo", %{charge: charge} do
      {payload, _key} = bound_transaction_payload()

      for logs <- [
            [transfer_log(from: test_sender_address())],
            [transfer_with_memo_log(memo: @test_memo)],
            [transfer_log(from: test_sender_address()), transfer_with_memo_log(memo: attribution_memo(@realm, "other"))]
          ] do
        stub_broadcast_and_receipt(success_receipt(logs: logs))

        assert {:error, %Errors{detail: "No matching Transfer event found in transaction"}} =
                 TempoTestHelpers.verify_nonced(payload, charge)
      end

      stub_broadcast_and_receipt(bound_receipt())
      assert {:ok, %Receipt{}} = TempoTestHelpers.verify_nonced(payload, charge)
    end

    test "a bound transfer does not pay while another counted transfer carries another challenge's memo",
         %{charge: charge} do
      bound = attribution_memo(@realm, @challenge_id)
      foreign = attribution_memo(@realm, "another-challenge")

      stub_receipt(
        success_receipt(
          logs: [
            transfer_with_memo_log(memo: bound),
            transfer_with_memo_log(memo: foreign)
          ]
        )
      )

      assert {:error, %Errors{} = error} =
               TempoTestHelpers.verify_nonced(%{"type" => "hash", "hash" => @tx_hash}, charge)

      assert error.detail =~ "No matching Transfer"
    end

    test "a hash credential needs the bound memo: a memo not in attribution format or for another challenge fails",
         %{charge: charge} do
      for memo <- [
            @test_memo,
            attribution_memo(@realm, "another-challenge"),
            attribution_memo("other.example", @challenge_id)
          ] do
        stub_receipt(success_receipt(logs: [transfer_with_memo_log(memo: memo)]))

        assert {:error, %Errors{} = error} =
                 TempoTestHelpers.verify_nonced(%{"type" => "hash", "hash" => @tx_hash}, charge)

        assert error.type =~ "verification-failed"
      end
    end

    test "rejects a machine-token route whose swap memo is bound to another challenge", %{charge: charge} do
      charge = enable_machine_token(charge)

      tx_hex =
        build_tempo_tx(
          calls: machine_token_calls(1_000_000, attribution_memo(@realm, "another-challenge")),
          chain_id: 42_431
        )

      assert {:error, %Errors{} = error} =
               TempoTestHelpers.verify_nonced(%{"type" => "transaction", "signature" => tx_hex}, charge)

      assert error.detail =~ "not bound to this challenge"
    end

    test "fee-payer pre-cosign rejects another challenge's memo before broadcast", %{charge: charge} do
      start_supervised!(TempoMemoryStore)

      charge = %{
        charge
        | method_details:
            Map.merge(charge.method_details, %{
              "fee_payer" => true,
              "fee_payer_private_key" => String.duplicate("ab", 32),
              "fee_token" => @token_address,
              "store" => TempoMemoryStore
            })
      }

      calldata = transfer_with_memo_calldata(@recipient, 1_000_000, attribution_memo(@realm, "another-challenge"))

      tx_hex =
        build_tempo_tx(calls: [build_call(@token_address, calldata)], chain_id: 42_431, fee_payer: true)

      test_pid = self()

      Req.Test.stub(Tempo, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        send(test_pid, {:rpc, Jason.decode!(body)["method"]})
        Req.Test.json(conn, %{"jsonrpc" => "2.0", "result" => success_receipt(), "id" => 1})
      end)

      assert {:error, %Errors{} = error} =
               TempoTestHelpers.verify_nonced(%{"type" => "transaction", "signature" => tx_hex}, charge)

      assert error.detail =~ "not bound to this challenge"
      refute_received {:rpc, "eth_sendRawTransactionSync"}
      refute_received {:rpc, "eth_sendRawTransaction"}
    end
  end

  describe "verify/2 — hash credential with machine tokens" do
    setup %{charge: charge}, do: {:ok, charge: bind_challenge(charge)}

    test "derives direct funding from the on-chain route", %{charge: charge} do
      stub_receipt_and_transaction_from(bound_receipt(), @payer)
      assert {:ok, %Receipt{} = receipt} = TempoTestHelpers.verify_nonced(%{"type" => "hash", "hash" => @tx_hash}, charge)
      assert receipt.funding_currency == charge.currency
    end

    test "derives legacy funding from transaction.to when calls are absent", %{charge: charge} do
      stub_hash_transaction(bound_receipt(), %{"from" => @payer, "to" => charge.currency})

      assert {:ok, %Receipt{} = receipt} = TempoTestHelpers.verify_nonced(%{"type" => "hash", "hash" => @tx_hash}, charge)
      assert receipt.funding_currency == charge.currency
    end

    test "attributes a relayed transfer to the debited account without direct funding metadata", %{charge: charge} do
      charge = %{
        charge
        | method_details: Map.put(charge.method_details, "credential_source", "did:pkh:eip155:42431:#{@payer}")
      }

      stub_hash_transaction(
        bound_receipt(from: @payer),
        %{
          "from" => "0x2222222222222222222222222222222222222222",
          "calls" => [%{"to" => charge.currency}]
        }
      )

      charge = put_in(charge.method_details["challenge_nonce"], true)

      assert {:ok, %Receipt{funding_currency: nil}, @payer} =
               Tempo.verify_with_payer(%{"type" => "hash", "hash" => @tx_hash}, charge)
    end

    test "omits funding metadata when the route has extra calls", %{charge: charge} do
      stub_hash_transaction(bound_receipt(), %{
        "from" => @payer,
        "to" => charge.currency,
        "calls" => [%{"to" => charge.currency}, %{"to" => "0x20c0000000000000000000000000000000000001"}]
      })

      assert {:ok, %Receipt{funding_currency: nil}} =
               TempoTestHelpers.verify_nonced(%{"type" => "hash", "hash" => @tx_hash}, charge)
    end

    test "omits funding metadata when the transaction route is unavailable", %{charge: charge} do
      Req.Test.stub(Tempo, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        result = if Jason.decode!(body)["method"] == "eth_getTransactionReceipt", do: bound_receipt()
        Req.Test.json(conn, %{"jsonrpc" => "2.0", "result" => result, "id" => 1})
      end)

      assert {:ok, %Receipt{funding_currency: nil}} =
               TempoTestHelpers.verify_nonced(%{"type" => "hash", "hash" => @tx_hash}, charge)
    end

    test "accepts TransferWithMemo from the canonical swapper when the tx sender is the payer", %{charge: charge} do
      charge = enable_machine_token(charge)
      swapper = machine_token_swapper()
      memo = attribution_memo(@realm, @challenge_id)

      stub_receipt_and_transaction_from(
        success_receipt(logs: [transfer_with_memo_log(from: swapper, memo: memo)]),
        @payer
      )

      charge = put_in(charge.method_details["challenge_nonce"], true)

      assert {:ok, %Receipt{} = receipt, @payer} =
               Tempo.verify_with_payer(%{"type" => "hash", "hash" => @tx_hash}, charge)

      assert receipt.funding_currency == MachineToken.token(42_431)
    end

    test "MACH hash receipts bind payer and challenge memo", %{charge: charge} do
      [mach, _legacy] = MachineToken.deployments(42_431)
      charge = enable_machine_token(charge)

      charge = %{
        charge
        | method_details: Map.merge(charge.method_details, %{"realm" => @realm, "challenge_id" => @challenge_id})
      }

      charge = %{
        charge
        | method_details: Map.put(charge.method_details, "credential_source", "did:pkh:eip155:42431:#{@payer}")
      }

      payload = %{"type" => "hash", "hash" => @tx_hash}
      memo = attribution_memo(@realm, @challenge_id)

      receipt =
        success_receipt(logs: [transfer_with_memo_log(from: mach.swapper, memo: memo)])

      stub_receipt_and_transaction_from(receipt, @payer)
      assert {:ok, %Receipt{funding_currency: funding}} = TempoTestHelpers.verify_nonced(payload, charge)
      assert funding == mach.token

      stub_receipt_and_transaction_from(receipt, "0x2222222222222222222222222222222222222222")
      assert {:error, %Errors{detail: detail}} = TempoTestHelpers.verify_nonced(payload, charge)
      assert detail =~ "No matching Transfer"

      stub_receipt_and_transaction_from(
        success_receipt(logs: [transfer_with_memo_log(from: mach.swapper, memo: "0x" <> String.duplicate("ff", 32))]),
        @payer
      )

      assert {:error, %Errors{detail: detail}} = TempoTestHelpers.verify_nonced(payload, charge)
      assert detail =~ "No matching Transfer"

      stub_receipt_and_transaction_from(receipt, @payer)
      disabled = %{charge | method_details: Map.put(charge.method_details, "machine_token_enabled", false)}
      assert {:error, %Errors{detail: detail}} = TempoTestHelpers.verify_nonced(payload, disabled)
      assert detail =~ "No matching Transfer"
    end

    test "accepts an ordinary payer Transfer when machine tokens are enabled", %{charge: charge} do
      charge = enable_machine_token(charge)

      charge = %{
        charge
        | method_details: Map.put(charge.method_details, "credential_source", "did:pkh:eip155:42431:#{@payer}")
      }

      stub_receipt_and_transaction_from(
        bound_receipt(from: @payer),
        @payer
      )

      assert {:ok, %Receipt{} = receipt} = TempoTestHelpers.verify_nonced(%{"type" => "hash", "hash" => @tx_hash}, charge)
      assert receipt.funding_currency == charge.currency
    end

    test "rejects a swapper settlement when the tx sender is not the credential source", %{charge: charge} do
      charge = enable_machine_token(charge)
      swapper = machine_token_swapper()
      memo = attribution_memo(@realm, @challenge_id)

      charge = %{
        charge
        | method_details: Map.put(charge.method_details, "credential_source", "did:pkh:eip155:42431:#{@payer}")
      }

      stub_receipt_and_transaction_from(
        success_receipt(logs: [transfer_with_memo_log(from: swapper, memo: memo)]),
        "0x2222222222222222222222222222222222222222"
      )

      assert {:error, %Errors{} = error} = TempoTestHelpers.verify_nonced(%{"type" => "hash", "hash" => @tx_hash}, charge)
      assert error.type =~ "verification-failed"
      assert error.detail =~ "No matching Transfer"
    end

    test "rejects machine tokens on an unsupported chain at verify time", %{charge: charge} do
      charge = %{
        charge
        | method_details: Map.merge(charge.method_details, %{"machine_token_enabled" => true, "chain_id" => 1})
      }

      stub_receipt(bound_receipt())

      assert {:error, %Errors{} = error} = TempoTestHelpers.verify_nonced(%{"type" => "hash", "hash" => @tx_hash}, charge)
      assert error.detail =~ "Machine tokens are not supported on chain ID 1"
    end

    test "returns a verification error when the transaction is missing on-chain", %{charge: charge} do
      charge = enable_machine_token(charge)

      Req.Test.stub(Tempo, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        request = Jason.decode!(body)

        result =
          case request["method"] do
            "eth_getTransactionReceipt" -> bound_receipt()
            "eth_getTransactionByHash" -> nil
            _other -> nil
          end

        Req.Test.json(conn, %{"jsonrpc" => "2.0", "result" => result, "id" => request["id"]})
      end)

      assert {:error, %Errors{} = error} = TempoTestHelpers.verify_nonced(%{"type" => "hash", "hash" => @tx_hash}, charge)
      assert error.detail =~ "Transaction not found on-chain"
    end

    test "returns an internal error when the sender lookup fails in transport", %{charge: charge} do
      charge = enable_machine_token(charge)

      Req.Test.stub(Tempo, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        request = Jason.decode!(body)

        case request["method"] do
          "eth_getTransactionByHash" ->
            Req.Test.transport_error(conn, :econnrefused)

          _other ->
            Req.Test.json(conn, %{"jsonrpc" => "2.0", "result" => bound_receipt(), "id" => request["id"]})
        end
      end)

      assert {:error, %Errors{} = error} = TempoTestHelpers.verify_nonced(%{"type" => "hash", "hash" => @tx_hash}, charge)
      assert error.type =~ "internal-payment-error"
      assert error.detail == "An internal payment error occurred."
    end

    test "returns a verification error when eth_getTransactionByHash omits from", %{charge: charge} do
      charge = enable_machine_token(charge)

      Req.Test.stub(Tempo, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        request = Jason.decode!(body)

        result =
          case request["method"] do
            "eth_getTransactionReceipt" -> bound_receipt()
            "eth_getTransactionByHash" -> %{"hash" => @tx_hash}
            _other -> nil
          end

        Req.Test.json(conn, %{"jsonrpc" => "2.0", "result" => result, "id" => request["id"]})
      end)

      assert {:error, %Errors{} = error} = TempoTestHelpers.verify_nonced(%{"type" => "hash", "hash" => @tx_hash}, charge)
      assert error.detail == "An internal payment error occurred."
    end
  end

  describe "verify/2 — transaction credential" do
    setup %{charge: charge} do
      # Build a valid 0x76 transaction with a transfer call matching the charge
      calldata = bound_calldata()
      call = build_call(@token_address, calldata)

      tx_hex = build_tempo_tx(calls: [call], chain_id: 42_431)
      {:ok, tx_hex: tx_hex, charge: bind_challenge(charge)}
    end

    test "returns receipt on valid transaction credential", %{charge: charge, tx_hex: tx_hex} do
      stub_broadcast_and_receipt(bound_receipt())

      payload = %{"type" => "transaction", "signature" => tx_hex}
      assert {:ok, %Receipt{} = receipt} = TempoTestHelpers.verify_nonced(payload, charge)
      assert receipt.method == "tempo"
      assert receipt.status == "success"
    end

    test "accepts a transaction credential when supported_modes includes pull", %{charge: charge, tx_hex: tx_hex} do
      stub_broadcast_and_receipt(bound_receipt())
      charge = %{charge | method_details: Map.put(charge.method_details, "supported_modes", ["pull"])}

      assert {:ok, %Receipt{}} = TempoTestHelpers.verify_nonced(%{"type" => "transaction", "signature" => tx_hex}, charge)
    end

    test "preserves external_id in transaction receipt", %{charge: charge, tx_hex: tx_hex} do
      charge = %{charge | external_id: "tx-order-99"}
      stub_broadcast_and_receipt(bound_receipt())

      payload = %{"type" => "transaction", "signature" => tx_hex}
      assert {:ok, %Receipt{} = receipt} = TempoTestHelpers.verify_nonced(payload, charge)
      assert receipt.external_id == "tx-order-99"
    end

    test "returns error on missing signature field", %{charge: charge} do
      payload = %{"type" => "transaction"}
      assert {:error, %Errors{} = error} = TempoTestHelpers.verify_nonced(payload, charge)
      assert error.type =~ "invalid-payload"
      assert error.detail =~ "signature"
    end

    test "returns error on empty signature field", %{charge: charge} do
      payload = %{"type" => "transaction", "signature" => ""}
      assert {:error, %Errors{} = error} = TempoTestHelpers.verify_nonced(payload, charge)
      assert error.type =~ "invalid-payload"
      assert error.detail =~ "signature"
    end

    test "returns error on chain_id mismatch", %{charge: charge} do
      record_chain_mismatch_rpc_calls()

      # Build tx with wrong chain_id
      calldata = bound_calldata()
      call = build_call(@token_address, calldata)
      wrong_chain_tx = build_tempo_tx(calls: [call], chain_id: 9999)

      payload = %{"type" => "transaction", "signature" => wrong_chain_tx}
      result = TempoTestHelpers.verify_nonced(payload, charge)

      refute_received {:rpc_call, _method}, "Chain ID mismatch: must reject before simulation or any RPC call"

      assert {:error, %Errors{} = error} = result
      assert error.type =~ "verification-failed"
      assert error.detail =~ "Chain ID mismatch"
    end

    property "rejects every generated non-Moderato transaction chain", %{charge: charge} do
      record_chain_mismatch_rpc_calls()

      check all(
              chain_id <- 1..100_000 |> StreamData.integer() |> StreamData.filter(&(&1 != 42_431)),
              max_runs: @property_runs
            ) do
        calldata = bound_calldata()
        tx_hex = build_tempo_tx(calls: [build_call(@token_address, calldata)], chain_id: chain_id)

        result = TempoTestHelpers.verify_nonced(%{"type" => "transaction", "signature" => tx_hex}, charge)

        refute_received {:rpc_call, _method}, "Chain ID mismatch: must reject before simulation or any RPC call"

        assert {:error, %Errors{} = error} = result
        assert error.type =~ "verification-failed"
        assert error.detail =~ "Chain ID mismatch"
      end
    end

    test "returns error when no matching transfer call", %{charge: charge} do
      # Build tx with transfer to wrong recipient
      wrong_recipient = "0x3C44CdDdB6a900fa2b585dd299e03d12FA4293BC"
      calldata = transfer_calldata(wrong_recipient, 1_000_000)
      call = build_call(@token_address, calldata)
      bad_tx = build_tempo_tx(calls: [call], chain_id: 42_431)

      payload = %{"type" => "transaction", "signature" => bad_tx}
      assert {:error, %Errors{} = error} = TempoTestHelpers.verify_nonced(payload, charge)
      assert error.type =~ "verification-failed"
      assert error.detail =~ "No matching transfer call"
    end

    test "returns error on broadcast failure", %{charge: charge, tx_hex: tx_hex} do
      Req.Test.stub(Tempo, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        request = Jason.decode!(body)

        case request["method"] do
          "eth_getTransactionReceipt" ->
            Req.Test.json(conn, %{"jsonrpc" => "2.0", "result" => nil, "id" => 1})

          "eth_simulateV1" ->
            Req.Test.json(conn, simulate_success_body())

          "eth_sendRawTransactionSync" ->
            Req.Test.json(conn, %{
              "jsonrpc" => "2.0",
              "error" => %{"code" => -32_000, "message" => "nonce too low"},
              "id" => 1
            })
        end
      end)

      payload = %{"type" => "transaction", "signature" => tx_hex}
      assert {:error, %Errors{} = error} = TempoTestHelpers.verify_nonced(payload, charge)
      assert error.type =~ "internal-payment-error"
      assert error.detail == "An internal payment error occurred."
    end

    test "returns error when transaction reverts on-chain", %{charge: charge, tx_hex: tx_hex} do
      stub_broadcast_and_receipt(reverted_receipt())

      payload = %{"type" => "transaction", "signature" => tx_hex}
      assert {:error, %Errors{} = error} = TempoTestHelpers.verify_nonced(payload, charge)
      assert error.type =~ "verification-failed"
      assert error.detail =~ "reverted"
    end

    test "returns error on non-0x76 transaction", %{charge: charge} do
      # Build something that starts with 0x02 (EIP-1559)
      body = ExRLP.encode([<<1>>, <<>>, <<>>, <<>>, [], [], <<>>, <<>>, <<>>])
      bad_hex = "0x02" <> Base.encode16(body, case: :lower)

      payload = %{"type" => "transaction", "signature" => bad_hex}
      assert {:error, %Errors{} = error} = TempoTestHelpers.verify_nonced(payload, charge)
      assert error.type =~ "verification-failed"
      assert error.detail =~ "Not a Tempo transaction"
    end

    test "sends raw hex via eth_sendRawTransactionSync and uses the signed transaction hash", %{
      charge: charge,
      tx_hex: tx_hex
    } do
      test_pid = self()

      Req.Test.stub(Tempo, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        request = Jason.decode!(body)
        send(test_pid, {:rpc_call, request["method"], request["params"]})

        case request["method"] do
          # Asked before the send: the chain does not hold the transaction yet.
          "eth_getTransactionReceipt" ->
            Req.Test.json(conn, %{"jsonrpc" => "2.0", "result" => nil, "id" => 1})

          "eth_simulateV1" ->
            Req.Test.json(conn, simulate_success_body())

          _ ->
            # eth_sendRawTransactionSync returns the full receipt directly
            Req.Test.json(conn, %{"jsonrpc" => "2.0", "result" => sent_receipt(request, bound_receipt()), "id" => 1})
        end
      end)

      payload = %{"type" => "transaction", "signature" => tx_hex}
      assert {:ok, %Receipt{} = receipt} = TempoTestHelpers.verify_nonced(payload, charge)
      assert receipt.reference == keccak256_hex(tx_hex)

      # Verify the sync RPC method was called with raw tx hex
      assert_received {:rpc_call, "eth_sendRawTransactionSync", [sent_hex]}
      assert sent_hex == tx_hex

      # One receipt lookup, ahead of the send; the sync send returns the receipt itself.
      assert_received {:rpc_call, "eth_getTransactionReceipt", [looked_up]}
      assert looked_up == keccak256_hex(tx_hex)
      refute_received {:rpc_call, "eth_getTransactionReceipt", _}
    end

    test "returns receipt on a valid transferWithMemo transaction", %{charge: charge} do
      calldata = bound_calldata()
      call = build_call(@token_address, calldata)
      tx_hex = build_tempo_tx(calls: [call], chain_id: 42_431)

      receipt = bound_receipt()
      stub_broadcast_and_receipt(receipt)

      payload = %{"type" => "transaction", "signature" => tx_hex}
      assert {:ok, %Receipt{} = receipt} = TempoTestHelpers.verify_nonced(payload, charge)
      assert receipt.reference == keccak256_hex(tx_hex)
    end

    test "returns error on broadcast network failure", %{charge: charge, tx_hex: tx_hex} do
      Req.Test.stub(Tempo, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        request = Jason.decode!(body)

        case request["method"] do
          "eth_getTransactionReceipt" ->
            Req.Test.json(conn, %{"jsonrpc" => "2.0", "result" => nil, "id" => 1})

          "eth_simulateV1" ->
            Req.Test.json(conn, simulate_success_body())

          "eth_sendRawTransactionSync" ->
            Req.Test.transport_error(conn, :econnrefused)
        end
      end)

      payload = %{"type" => "transaction", "signature" => tx_hex}
      assert {:error, %Errors{} = error} = TempoTestHelpers.verify_nonced(payload, charge)
      assert error.type =~ "internal-payment-error"
      assert error.detail =~ "Broadcast outcome is unknown for transaction 0x"
      assert Errors.client_detail(error) == "An internal payment error occurred."
    end

    test "returns error on unexpected broadcast response body", %{charge: charge, tx_hex: tx_hex} do
      Req.Test.stub(Tempo, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        request = Jason.decode!(body)

        case request["method"] do
          "eth_getTransactionReceipt" ->
            Req.Test.json(conn, %{"jsonrpc" => "2.0", "result" => nil, "id" => 1})

          "eth_simulateV1" ->
            Req.Test.json(conn, simulate_success_body())

          "eth_sendRawTransactionSync" ->
            conn
            |> Plug.Conn.put_status(500)
            |> Req.Test.json(%{"oops" => true})
        end
      end)

      payload = %{"type" => "transaction", "signature" => tx_hex}
      assert {:error, %Errors{} = error} = TempoTestHelpers.verify_nonced(payload, charge)
      assert error.type =~ "internal-payment-error"
      assert error.detail =~ "Broadcast outcome is unknown for transaction 0x"
      assert Errors.client_detail(error) == "An internal payment error occurred."
    end
  end

  describe "verify/2 — pre-broadcast simulation gate (fee-payer DoS guard)" do
    setup %{charge: charge} do
      calldata = bound_calldata()
      call = build_call(@token_address, calldata)
      tx_hex = build_tempo_tx(calls: [call], chain_id: 42_431)
      {:ok, tx_hex: tx_hex, charge: bind_challenge(charge)}
    end

    test "confirmation path rejects a reverting transaction BEFORE broadcasting", %{charge: charge, tx_hex: tx_hex} do
      test_pid = self()

      Req.Test.stub(Tempo, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        request = Jason.decode!(body)
        send(test_pid, {:rpc_call, request["method"]})

        case request["method"] do
          # Asked before the send: the chain does not hold the transaction yet.
          "eth_getTransactionReceipt" ->
            Req.Test.json(conn, %{"jsonrpc" => "2.0", "result" => nil, "id" => 1})

          "eth_simulateV1" ->
            # Underfunded gas → the call runs out of gas on-chain → status 0x0.
            # This is the drain vector: without this gate the fee payer broadcasts,
            # pays the gas, and the client pays nothing.
            Req.Test.json(conn, %{
              "jsonrpc" => "2.0",
              "result" => [%{"calls" => [%{"status" => "0x0"}]}],
              "id" => 1
            })

          _ ->
            Req.Test.json(conn, %{"jsonrpc" => "2.0", "result" => nil, "id" => 1})
        end
      end)

      payload = %{"type" => "transaction", "signature" => tx_hex}
      assert {:error, %Errors{} = error} = TempoTestHelpers.verify_nonced(payload, charge)
      assert error.type =~ "verification-failed"
      assert error.detail =~ "Pre-broadcast simulation rejected"

      # The fee payer never commits gas — broadcast is never attempted.
      assert_received {:rpc_call, "eth_simulateV1"}
      refute_received {:rpc_call, "eth_sendRawTransactionSync"}
      refute_received {:rpc_call, "eth_sendRawTransaction"}
    end

    test "falls back to a final-envelope eth_call when the node lacks eth_simulateV1 (-32601)", %{
      charge: charge,
      tx_hex: tx_hex
    } do
      sender = test_sender_address()
      payload = %{"type" => "transaction", "signature" => tx_hex}

      stub_unsupported_simulate(self(), %{"jsonrpc" => "2.0", "result" => "0x", "id" => 1})
      assert {:ok, %Receipt{}} = TempoTestHelpers.verify_nonced(payload, charge)
      assert_received {:rpc_call, "eth_simulateV1", _}
      assert_received {:rpc_call, "eth_call", [call, "latest"]}
      assert Onchain.Address.equal?(call["from"], sender)
      assert Onchain.Address.equal?(call["to"], @token_address)
      assert call["input"] == "0x" <> Base.encode16(bound_calldata(), case: :lower)
      assert call["calls"] == []
      # The signed gas budget is simulated, so an underfunded envelope fails.
      assert {:ok, %Transaction{gas_limit: gas_limit, nonce: nonce}} = Transaction.deserialize(tx_hex)
      assert call["gas"] == "0x" <> String.downcase(Integer.to_string(gas_limit, 16))
      assert call["nonce"] == "0x" <> String.downcase(Integer.to_string(nonce, 16))
      assert call["type"] == "0x76"
      assert_received {:rpc_call, "eth_sendRawTransactionSync", _}

      reverted = %{"code" => 3, "message" => "execution reverted: InsufficientBalance"}
      stub_unsupported_simulate(self(), %{"jsonrpc" => "2.0", "error" => reverted, "id" => 1})
      assert {:error, %Errors{} = rejected} = TempoTestHelpers.verify_nonced(payload, charge)
      assert rejected.detail =~ "Pre-broadcast simulation rejected"
      refute_received {:rpc_call, "eth_sendRawTransactionSync", _}

      out_of_gas = %{"code" => -32_003, "message" => "out of gas: gas exhausted during precompiled contract execution"}
      stub_unsupported_simulate(self(), %{"jsonrpc" => "2.0", "error" => out_of_gas, "id" => 1})
      assert {:error, %Errors{} = underfunded} = TempoTestHelpers.verify_nonced(payload, charge)
      assert underfunded.detail =~ "An internal payment error occurred."
      refute_received {:rpc_call, "eth_sendRawTransactionSync", _}

      unavailable = %{"code" => -32_000, "message" => "header not found"}
      stub_unsupported_simulate(self(), %{"jsonrpc" => "2.0", "error" => unavailable, "id" => 1})
      assert {:error, %Errors{} = failed} = TempoTestHelpers.verify_nonced(payload, charge)
      assert failed.detail =~ "An internal payment error occurred."
      refute_received {:rpc_call, "eth_sendRawTransactionSync", _}
    end
  end

  defp stub_unsupported_simulate(test_pid, eth_call_response) do
    Req.Test.stub(Tempo, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      request = Jason.decode!(body)
      send(test_pid, {:rpc_call, request["method"], request["params"]})

      case request["method"] do
        # Asked before the send: the chain does not hold the transaction yet.
        "eth_getTransactionReceipt" ->
          Req.Test.json(conn, %{"jsonrpc" => "2.0", "result" => nil, "id" => 1})

        "eth_simulateV1" ->
          Req.Test.json(conn, %{
            "jsonrpc" => "2.0",
            "error" => %{"code" => -32_601, "message" => "the method eth_simulateV1 does not exist"},
            "id" => 1
          })

        "eth_call" ->
          Req.Test.json(conn, eth_call_response)

        "eth_sendRawTransactionSync" ->
          Req.Test.json(conn, %{"jsonrpc" => "2.0", "result" => sent_receipt(request, bound_receipt()), "id" => 1})
      end
    end)
  end

  describe "verify/2 — optimistic broadcast (wait_for_confirmation: false)" do
    setup %{charge: charge} do
      # Enable optimistic mode
      charge = %{
        charge
        | method_details: Map.put(charge.method_details, "wait_for_confirmation", false)
      }

      # Build a valid 0x76 transaction with a transfer call matching the charge
      calldata = bound_calldata()
      call = build_call(@token_address, calldata)
      tx_hex = build_tempo_tx(calls: [call], chain_id: 42_431)

      {:ok, charge: bind_challenge(charge), tx_hex: tx_hex}
    end

    test "returns optimistic receipt after simulation + async broadcast", %{charge: charge, tx_hex: tx_hex} do
      stub_optimistic_flow()

      payload = %{"type" => "transaction", "signature" => tx_hex}
      assert {:ok, %Receipt{} = receipt, payer} = Tempo.verify_with_payer(payload, charge)
      assert payer == test_sender_address()
      assert receipt.method == "tempo"
      assert receipt.status == "success"
      assert receipt.reference == keccak256_hex(tx_hex)
    end

    test "a pending keychain transaction cannot attest its root account", %{charge: charge, tx_hex: tx_hex} do
      stub_optimistic_flow()
      {:ok, tx} = Transaction.deserialize(tx_hex)
      {:ok, root} = Onchain.Address.validate(@payer)
      {:ok, raw} = Transaction.serialize(%{tx | signature: {:keychain, 1, root, tx.signature}})
      payload = %{"type" => "transaction", "signature" => raw}

      assert {:ok, %Receipt{reference: reference}, nil} = Tempo.verify_with_payer(payload, charge)
      assert reference == keccak256_hex(raw)
    end

    test "preserves external_id in optimistic receipt", %{charge: charge, tx_hex: tx_hex} do
      charge = %{charge | external_id: "optimistic-order-1"}
      stub_optimistic_flow()

      payload = %{"type" => "transaction", "signature" => tx_hex}
      assert {:ok, %Receipt{} = receipt} = TempoTestHelpers.verify_nonced(payload, charge)
      assert receipt.external_id == "optimistic-order-1"
    end

    test "returns error when simulation fails (never broadcasts)", %{charge: charge, tx_hex: tx_hex} do
      test_pid = self()

      Req.Test.stub(Tempo, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        request = Jason.decode!(body)
        send(test_pid, {:rpc_call, request["method"]})

        case request["method"] do
          # Asked before the send: the chain does not hold the transaction yet.
          "eth_getTransactionReceipt" ->
            Req.Test.json(conn, %{"jsonrpc" => "2.0", "result" => nil, "id" => 1})

          "eth_simulateV1" ->
            # Simulation reports the transaction would revert (the gas-drain DoS guard)
            Req.Test.json(conn, %{
              "jsonrpc" => "2.0",
              "result" => [%{"calls" => [%{"status" => "0x0"}]}],
              "id" => 1
            })

          _ ->
            Req.Test.json(conn, %{"jsonrpc" => "2.0", "result" => nil, "id" => 1})
        end
      end)

      payload = %{"type" => "transaction", "signature" => tx_hex}
      assert {:error, %Errors{} = error} = TempoTestHelpers.verify_nonced(payload, charge)
      assert error.type =~ "verification-failed"
      assert error.detail =~ "Pre-broadcast simulation rejected"

      # Verify simulation was called but broadcast was NOT
      assert_received {:rpc_call, "eth_simulateV1"}
      refute_received {:rpc_call, "eth_sendRawTransaction"}
    end

    test "returns error when async broadcast fails after successful simulation", %{charge: charge, tx_hex: tx_hex} do
      Req.Test.stub(Tempo, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        request = Jason.decode!(body)

        case request["method"] do
          "eth_getTransactionReceipt" ->
            Req.Test.json(conn, %{"jsonrpc" => "2.0", "result" => nil, "id" => 1})

          "eth_simulateV1" ->
            Req.Test.json(conn, simulate_success_body())

          "eth_sendRawTransaction" ->
            Req.Test.json(conn, %{
              "jsonrpc" => "2.0",
              "error" => %{"code" => -32_000, "message" => "nonce too low"},
              "id" => 1
            })
        end
      end)

      payload = %{"type" => "transaction", "signature" => tx_hex}
      assert {:error, %Errors{} = error} = TempoTestHelpers.verify_nonced(payload, charge)
      assert error.type =~ "internal-payment-error"
      assert error.detail == "An internal payment error occurred."
    end

    test "calls eth_simulateV1 then eth_sendRawTransaction (not sync variant)", %{charge: charge, tx_hex: tx_hex} do
      test_pid = self()

      Req.Test.stub(Tempo, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        request = Jason.decode!(body)
        send(test_pid, {:rpc_call, request["method"], request["params"]})

        case request["method"] do
          # Asked before the send: the chain does not hold the transaction yet.
          "eth_getTransactionReceipt" ->
            Req.Test.json(conn, %{"jsonrpc" => "2.0", "result" => nil, "id" => 1})

          "eth_simulateV1" ->
            Req.Test.json(conn, simulate_success_body())

          "eth_sendRawTransaction" ->
            Req.Test.json(conn, %{"jsonrpc" => "2.0", "result" => sent_hash(request), "id" => 1})
        end
      end)

      payload = %{"type" => "transaction", "signature" => tx_hex}
      assert {:ok, %Receipt{}} = TempoTestHelpers.verify_nonced(payload, charge)

      # Verify the correct RPC methods were called with the raw tx
      assert_received {:rpc_call, "eth_simulateV1", _}
      assert_received {:rpc_call, "eth_sendRawTransaction", [sent_hex]}
      assert sent_hex == tx_hex

      # Verify sync variant was NOT called
      refute_received {:rpc_call, "eth_sendRawTransactionSync", _}
    end

    test "simulation network failure returns error", %{charge: charge, tx_hex: tx_hex} do
      Req.Test.stub(Tempo, fn conn ->
        Req.Test.transport_error(conn, :econnrefused)
      end)

      payload = %{"type" => "transaction", "signature" => tx_hex}
      assert {:error, %Errors{} = error} = TempoTestHelpers.verify_nonced(payload, charge)
      assert error.type =~ "internal-payment-error"
      assert error.detail =~ "An internal payment error occurred."
    end

    test "async broadcast network failure returns error", %{charge: charge, tx_hex: tx_hex} do
      Req.Test.stub(Tempo, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        request = Jason.decode!(body)

        case request["method"] do
          "eth_getTransactionReceipt" ->
            Req.Test.json(conn, %{"jsonrpc" => "2.0", "result" => nil, "id" => 1})

          "eth_simulateV1" ->
            # Simulation succeeds
            Req.Test.json(conn, simulate_success_body())

          "eth_sendRawTransaction" ->
            # Broadcast hits network error
            Req.Test.transport_error(conn, :econnrefused)
        end
      end)

      payload = %{"type" => "transaction", "signature" => tx_hex}
      assert {:error, %Errors{} = error} = TempoTestHelpers.verify_nonced(payload, charge)
      assert error.type =~ "internal-payment-error"
      assert error.detail =~ "Broadcast outcome is unknown for transaction 0x"
      assert Errors.client_detail(error) == "An internal payment error occurred."
    end

    test "async broadcast unexpected response status returns error", %{charge: charge, tx_hex: tx_hex} do
      Req.Test.stub(Tempo, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        request = Jason.decode!(body)

        case request["method"] do
          "eth_getTransactionReceipt" ->
            Req.Test.json(conn, %{"jsonrpc" => "2.0", "result" => nil, "id" => 1})

          "eth_simulateV1" ->
            Req.Test.json(conn, simulate_success_body())

          "eth_sendRawTransaction" ->
            # Return 503 with no error/result fields
            conn
            |> Plug.Conn.put_status(503)
            |> Req.Test.json(%{"jsonrpc" => "2.0", "id" => 1})
        end
      end)

      payload = %{"type" => "transaction", "signature" => tx_hex}
      assert {:error, %Errors{} = error} = TempoTestHelpers.verify_nonced(payload, charge)
      assert error.type =~ "internal-payment-error"
      assert error.detail =~ "Broadcast outcome is unknown for transaction 0x"
      assert Errors.client_detail(error) == "An internal payment error occurred."
    end

    test "multicall: simulates the full co-signed transaction before broadcast", %{charge: charge} do
      # Build a 3-call multicall: [approve(dex), swap(dex), transfer(token)].
      # The full transaction (all calls) is simulated via eth_simulateV1 — there is
      # no longer a per-call eth_call that could target the wrong call in the batch.
      dex_address = dex_address()
      approve_call = build_call(@token_address, approve_calldata(dex_address, 1_000_000))
      swap_call = build_call(dex_address, swap_calldata(@token_address, @token_address, 1_000_000, 1_000_000))
      transfer_call = build_call(@token_address, bound_calldata())

      tx_hex = build_tempo_tx(calls: [approve_call, swap_call, transfer_call], chain_id: 42_431)

      test_pid = self()

      Req.Test.stub(Tempo, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        request = Jason.decode!(body)
        send(test_pid, {:rpc_call, request["method"]})

        case request["method"] do
          # Asked before the send: the chain does not hold the transaction yet.
          "eth_getTransactionReceipt" ->
            Req.Test.json(conn, %{"jsonrpc" => "2.0", "result" => nil, "id" => 1})

          "eth_simulateV1" ->
            Req.Test.json(conn, simulate_success_body())

          "eth_sendRawTransaction" ->
            Req.Test.json(conn, %{"jsonrpc" => "2.0", "result" => sent_hash(request), "id" => 1})
        end
      end)

      payload = %{"type" => "transaction", "signature" => tx_hex}
      assert {:ok, %Receipt{}} = TempoTestHelpers.verify_nonced(payload, charge)

      # The full tx is simulated once, then broadcast.
      assert_received {:rpc_call, "eth_simulateV1"}
      assert_received {:rpc_call, "eth_sendRawTransaction"}
    end
  end

  describe "verify/2 — transaction credential with machine tokens" do
    test "accepts the canonical [approve, swapTo] route", %{charge: charge} do
      charge = charge |> bind_challenge() |> enable_machine_token()
      memo = attribution_memo(@realm, @challenge_id)
      tx_hex = build_tempo_tx(calls: machine_token_calls(1_000_000, memo), chain_id: 42_431)

      stub_broadcast_and_receipt(
        success_receipt(logs: [transfer_with_memo_log(from: machine_token_swapper(), memo: memo)])
      )

      assert {:ok, %Receipt{} = receipt} =
               TempoTestHelpers.verify_nonced(%{"type" => "transaction", "signature" => tx_hex}, charge)

      assert receipt.funding_currency == MachineToken.token(42_431)
    end

    test "MACH transaction route preserves funding currency and memo checks", %{charge: charge} do
      [mach, _legacy] = MachineToken.deployments(42_431)
      charge = charge |> bind_challenge() |> enable_machine_token()

      for {memo, expected} <- [
            {attribution_memo(@realm, @challenge_id), :ok},
            {"0x" <> String.duplicate("ff", 32), :error},
            {attribution_memo(@realm, "another-challenge"), :error}
          ] do
        calls = [
          build_call(mach.token, approve_calldata(mach.swapper, 1_000_000)),
          build_call(mach.swapper, swap_to_calldata(mach.token, 1_000_000, @token_address, @recipient, memo))
        ]

        tx_hex = build_tempo_tx(calls: calls, chain_id: 42_431)
        stub_broadcast_and_receipt(success_receipt(logs: [transfer_with_memo_log(from: mach.swapper, memo: memo)]))
        result = TempoTestHelpers.verify_nonced(%{"type" => "transaction", "signature" => tx_hex}, charge)

        case expected do
          :ok ->
            assert {:ok, %Receipt{funding_currency: funding}} = result
            assert funding == mach.token

          :error ->
            assert {:error, %Errors{detail: "Payment memo is not bound to this challenge"}} = result
        end
      end
    end

    test "falls through to TIP-20 transfer matching when the route does not match", %{charge: charge} do
      charge = charge |> bind_challenge() |> enable_machine_token()
      calldata = bound_calldata()
      tx_hex = build_tempo_tx(calls: [build_call(@token_address, calldata)], chain_id: 42_431)
      stub_broadcast_and_receipt(bound_receipt())

      assert {:ok, %Receipt{} = receipt} =
               TempoTestHelpers.verify_nonced(%{"type" => "transaction", "signature" => tx_hex}, charge)

      assert receipt.funding_currency == charge.currency
    end

    test "rejects a mutated machine-token route that is not a TIP-20 transfer", %{charge: charge} do
      charge = charge |> bind_challenge() |> enable_machine_token()
      memo = attribution_memo(@realm, @challenge_id)
      [_approve, swap] = machine_token_calls(1_000_000, memo)
      tx_hex = build_tempo_tx(calls: [swap], chain_id: 42_431)

      assert {:error, %Errors{} = error} =
               TempoTestHelpers.verify_nonced(%{"type" => "transaction", "signature" => tx_hex}, charge)

      assert error.detail =~ "No matching transfer"
    end
  end

  describe "verify/2 — dedup store" do
    setup %{charge: charge} do
      start_supervised!(TempoMemoryStore)

      charge = %{
        charge
        | method_details: Map.put(charge.method_details, "store", TempoMemoryStore)
      }

      {:ok, charge: charge}
    end

    test "hash path rejects replay of already-used hash", %{charge: charge} do
      charge = bind_challenge(charge)
      stub_receipt(bound_receipt())

      payload = %{"type" => "hash", "hash" => @tx_hash}

      # First call succeeds
      assert {:ok, %Receipt{}} = TempoTestHelpers.verify_nonced(payload, charge)

      # The same credential again is a replay, which a client reads as final
      assert {:error, %Errors{} = error} = TempoTestHelpers.verify_nonced(payload, charge)
      assert error.type == "https://paymentauth.org/problems/invalid-challenge"
      assert error.detail =~ "already used"
    end

    # refs/mpp-specs/specs/methods/tempo/draft-tempo-charge-00.md, Accepted-Transfer
    # Record: a transfer counted toward one challenge does not pay another.
    test "hash path answers a transfer counted toward another challenge with verification-failed", %{charge: charge} do
      charge = bind_challenge(charge)
      stub_receipt(bound_receipt())
      payload = %{"type" => "hash", "hash" => @tx_hash}
      second = put_in(charge.method_details["challenge_id"], "challenge-two")

      assert {:ok, %Receipt{}} = TempoTestHelpers.verify_nonced(payload, charge)

      assert {:error, %Errors{} = error} = TempoTestHelpers.verify_nonced(payload, second)
      assert error.type == "https://paymentauth.org/problems/verification-failed"
      assert error.detail =~ "already used"
    end

    test "transaction path rejects replay of already-used signed tx", %{charge: charge} do
      charge = bind_challenge(charge)
      calldata = bound_calldata()
      call = build_call(@token_address, calldata)
      tx_hex = build_tempo_tx(calls: [call], chain_id: 42_431)

      stub_broadcast_and_receipt(bound_receipt())

      payload = %{"type" => "transaction", "signature" => tx_hex}

      # First call succeeds
      assert {:ok, %Receipt{}} = TempoTestHelpers.verify_nonced(payload, charge)

      # Second call with same signed tx is rejected before broadcast
      assert {:error, %Errors{} = error} = TempoTestHelpers.verify_nonced(payload, charge)
      assert error.type =~ "invalid-challenge"
      assert error.detail =~ "already used"
    end

    test "two encodings of the same signed tx reserve one slot and yield one receipt", %{charge: charge} do
      charge = bind_challenge(charge)
      calldata = bound_calldata()
      call = build_call(@token_address, calldata)
      canonical_hex = build_tempo_tx(calls: [call], chain_id: 42_431)
      raw_hex = to_raw_recovery_id(canonical_hex)
      canonical_hash = keccak256_hex(canonical_hex)
      raw_hash = keccak256_hex(raw_hex)

      refute String.downcase(raw_hex) == String.downcase(canonical_hex)
      refute canonical_hash == raw_hash

      test_pid = self()

      Req.Test.stub(Tempo, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        request = Jason.decode!(body)
        send(test_pid, {:rpc_call, request["method"], request["params"]})

        case request["method"] do
          # Asked before the send: the chain does not hold the transaction yet.
          "eth_getTransactionReceipt" ->
            Req.Test.json(conn, %{"jsonrpc" => "2.0", "result" => nil, "id" => 1})

          "eth_simulateV1" ->
            Req.Test.json(conn, simulate_success_body())

          "eth_sendRawTransactionSync" ->
            Req.Test.json(conn, %{"jsonrpc" => "2.0", "result" => sent_receipt(request, bound_receipt()), "id" => 1})
        end
      end)

      assert {:ok, %Receipt{}} =
               TempoTestHelpers.verify_nonced(%{"type" => "transaction", "signature" => raw_hex}, charge)

      assert_received {:rpc_call, "eth_simulateV1", _}
      assert_received {:rpc_call, "eth_sendRawTransactionSync", [broadcast_hex]}
      assert String.downcase(broadcast_hex) == String.downcase(canonical_hex)

      assert {:error, %Errors{} = error} =
               TempoTestHelpers.verify_nonced(%{"type" => "transaction", "signature" => canonical_hex}, charge)

      assert error.detail =~ "already used"
      refute_received {:rpc_call, "eth_sendRawTransactionSync", _}

      assert {:ok, _} = TempoMemoryStore.get("mpp:charge:" <> canonical_hash)
      assert :not_found = TempoMemoryStore.get("mpp:charge:" <> raw_hash)
      assert :not_found = TempoMemoryStore.get("mpp:charge:" <> String.downcase(raw_hex))
    end

    test "alternate encodings of the same signed tx reserve one slot and yield one receipt", %{charge: charge} do
      charge = bind_challenge(charge)
      calldata = bound_calldata()
      call = build_call(@token_address, calldata)
      canonical_hex = build_tempo_tx(calls: [call], chain_id: 42_431)
      alternate_hex = with_alternate_signature_encoding(canonical_hex)
      canonical_hash = keccak256_hex(canonical_hex)
      alternate_hash = keccak256_hex(alternate_hex)

      refute String.downcase(alternate_hex) == String.downcase(canonical_hex)
      refute canonical_hash == alternate_hash

      test_pid = self()

      Req.Test.stub(Tempo, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        request = Jason.decode!(body)
        send(test_pid, {:rpc_call, request["method"], request["params"]})

        case request["method"] do
          # Asked before the send: the chain does not hold the transaction yet.
          "eth_getTransactionReceipt" ->
            Req.Test.json(conn, %{"jsonrpc" => "2.0", "result" => nil, "id" => 1})

          "eth_simulateV1" ->
            Req.Test.json(conn, simulate_success_body())

          "eth_sendRawTransactionSync" ->
            Req.Test.json(conn, %{"jsonrpc" => "2.0", "result" => sent_receipt(request, bound_receipt()), "id" => 1})
        end
      end)

      assert {:ok, %Receipt{}} =
               TempoTestHelpers.verify_nonced(%{"type" => "transaction", "signature" => alternate_hex}, charge)

      assert_received {:rpc_call, "eth_simulateV1", _}
      assert_received {:rpc_call, "eth_sendRawTransactionSync", [broadcast_hex]}
      assert String.downcase(broadcast_hex) == String.downcase(canonical_hex)

      assert {:error, %Errors{} = error} =
               TempoTestHelpers.verify_nonced(%{"type" => "transaction", "signature" => canonical_hex}, charge)

      assert error.detail =~ "already used"
      refute_received {:rpc_call, "eth_sendRawTransactionSync", _}

      assert {:ok, _} = TempoMemoryStore.get("mpp:charge:" <> canonical_hash)
      assert :not_found = TempoMemoryStore.get("mpp:charge:" <> alternate_hash)
    end

    test "a padded-zero re-encoding of a signed tx is rejected before it can claim a reserve key", %{charge: charge} do
      charge = bind_challenge(charge)
      calldata = bound_calldata()
      call = build_call(@token_address, calldata)
      canonical_hex = build_tempo_tx(calls: [call], chain_id: 42_431)
      padded_hex = with_padded_zero_nonce(canonical_hex)
      canonical_hash = keccak256_hex(canonical_hex)

      refute String.downcase(padded_hex) == String.downcase(canonical_hex)
      refute canonical_hash == keccak256_hex(padded_hex)

      stub_broadcast_and_receipt(bound_receipt())

      assert {:error, %Errors{} = error} =
               TempoTestHelpers.verify_nonced(%{"type" => "transaction", "signature" => padded_hex}, charge)

      assert error.detail =~ "leading zero"
      assert :not_found = TempoMemoryStore.get("mpp:charge:" <> canonical_hash)
      assert :not_found = TempoMemoryStore.get("mpp:charge:" <> keccak256_hex(padded_hex))

      assert {:ok, %Receipt{}} =
               TempoTestHelpers.verify_nonced(%{"type" => "transaction", "signature" => canonical_hex}, charge)

      assert {:ok, _} = TempoMemoryStore.get("mpp:charge:" <> canonical_hash)
    end

    test "hash path rejects replay of an already-used hash", %{charge: charge} do
      charge = bind_challenge(charge)
      stub_receipt(bound_receipt())

      payload = %{"type" => "hash", "hash" => @tx_hash}

      assert {:ok, %Receipt{}} = TempoTestHelpers.verify_nonced(payload, charge)

      assert {:error, %Errors{} = error} = TempoTestHelpers.verify_nonced(payload, charge)
      assert error.type =~ "invalid-challenge"
      assert error.detail =~ "already used"
    end

    test "hash path dedups every spelling of one hash and reports the canonical reference",
         %{charge: charge} do
      charge = bind_challenge(charge)
      stub_receipt(bound_receipt())
      "0x" <> hex = @tx_hash

      assert {:ok, %Receipt{reference: reference}} =
               TempoTestHelpers.verify_nonced(%{"type" => "hash", "hash" => "0x" <> String.upcase(hex)}, charge)

      assert reference == "0x" <> String.downcase(hex)

      for spelling <- [hex, String.upcase(hex), @tx_hash] do
        assert {:error, %Errors{} = error} =
                 TempoTestHelpers.verify_nonced(%{"type" => "hash", "hash" => spelling}, charge),
               "spelling #{inspect(spelling)} was not deduplicated"

        assert error.detail =~ "already used"
      end
    end

    test "hash path allows retry after transient RPC failure", %{charge: charge} do
      charge = bind_challenge(charge)
      # First attempt: RPC returns error (transient failure)
      stub_receipt_response(%{"jsonrpc" => "2.0", "error" => %{"code" => -32_000, "message" => "timeout"}, "id" => 1})

      payload = %{"type" => "hash", "hash" => @tx_hash}
      assert {:error, %Errors{}} = TempoTestHelpers.verify_nonced(payload, charge)

      # Hash should NOT be burned — store should have no entry
      expected_key = "mpp:charge:" <> String.downcase(@tx_hash)
      assert :not_found = TempoMemoryStore.get(expected_key)

      # Second attempt: RPC succeeds — retry should work
      stub_receipt(bound_receipt())
      assert {:ok, %Receipt{}} = TempoTestHelpers.verify_nonced(payload, charge)

      # Now the hash IS marked
      assert {:ok, _timestamp} = TempoMemoryStore.get(expected_key)
    end

    test "hash path records key in store after success", %{charge: charge} do
      charge = bind_challenge(charge)
      stub_receipt(bound_receipt())

      payload = %{"type" => "hash", "hash" => @tx_hash}
      assert {:ok, %Receipt{}} = TempoTestHelpers.verify_nonced(payload, charge)

      expected_key = "mpp:charge:" <> String.downcase(@tx_hash)
      assert {:ok, _timestamp} = TempoMemoryStore.get(expected_key)
    end

    test "post-broadcast dedup never claims a different hash returned by either send mode", %{charge: charge} do
      other = "0x" <> String.duplicate("cd", 32)
      parent = self()

      for wait? <- [true, false] do
        store = start_sponsor_store()
        charge = bind_challenge(charge)
        charge = put_in(charge.method_details["store"], store)
        charge = put_in(charge.method_details["wait_for_confirmation"], wait?)
        {charge, payload} = sponsored_payment(charge)

        Req.Test.stub(Tempo, fn conn ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          request = Jason.decode!(body)

          case request["method"] do
            "eth_getTransactionReceipt" ->
              Req.Test.json(conn, receipt_body(nil))

            "eth_call" ->
              Req.Test.json(conn, eth_call_success_body())

            method ->
              send(parent, {:broadcast, method, sent_hash(request)})
              result = if wait?, do: receipt_for_hash(bound_receipt(), other), else: other
              Req.Test.json(conn, receipt_body(result))
          end
        end)

        log =
          ExUnit.CaptureLog.capture_log(fn ->
            assert {:error,
                    %Errors{type: type, detail: "Broadcast transaction hash does not match the signed transaction"}} =
                     Tempo.verify(payload, charge)

            assert type =~ "verification-failed"
          end)

        method = if wait?, do: "eth_sendRawTransactionSync", else: "eth_sendRawTransaction"
        assert_received {:broadcast, ^method, hash}
        assert log =~ "broadcast hash mismatch for signed transaction #{hash}"
        record = "mpp:charge:broadcast:" <> hash
        assert {:ok, @challenge_id} = MPP.Tempo.Store.get(store, record)
        assert :not_found = MPP.Tempo.Store.get(store, "mpp:charge:" <> other)
        assert :not_found = MPP.Tempo.Store.get(store, "mpp:charge:" <> hash)
        assert :not_found = MPP.Tempo.Store.get(store, "mpp:charge:" <> keccak256_hex(payload["signature"]))

        key = charge.method_details["fee_payer_private_key"]
        assert {:ok, state} = sponsor_budget_state(charge, key)
        assert [%{phase: :pending, tx_hash: ^hash}] = Map.values(state.reservations)

        Req.Test.stub(Tempo, fn conn ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)

          case Jason.decode!(body) do
            %{"method" => "eth_call"} ->
              Req.Test.json(conn, eth_call_success_body())

            %{"method" => "eth_getTransactionReceipt", "params" => [^hash]} ->
              Req.Test.json(conn, receipt_body(receipt_for_hash(bound_receipt(), hash)))
          end
        end)

        assert {:ok, %Receipt{reference: ^hash}} = Tempo.verify(payload, charge)
        assert {:ok, _} = MPP.Tempo.Store.get(store, "mpp:charge:" <> hash)
        assert :not_found = MPP.Tempo.Store.get(store, record)
        assert :not_found = MPP.Tempo.Store.get(store, "mpp:charge:" <> other)
        assert :not_found = sponsor_budget_state(charge, key)
      end
    end

    test "keeps a distinct on-chain hash marked until the challenge expires, past the store TTL", %{charge: charge} do
      cache = :"#{__MODULE__}.OnchainHashTtl.#{System.unique_integer([:positive])}"
      start_supervised!(ConCacheStore.child_spec(name: cache, ttl: 20, ttl_check_interval: 10), id: cache)
      expires = DateTime.utc_now() |> DateTime.shift(hour: 1) |> DateTime.to_iso8601()
      store = {ConCacheStore, name: cache}

      charge = %{
        charge
        | method_details: Map.merge(charge.method_details, %{"store" => store, "challenge_expires" => expires})
      }

      {charge, payload} = sponsored_payment(charge)
      stub_broadcast_and_receipt(success_receipt())
      assert {:ok, %Receipt{reference: reference}} = Tempo.verify(payload, charge)

      canonical_key = "mpp:charge:" <> keccak256_hex(payload["signature"])
      onchain_key = "mpp:charge:" <> reference
      refute canonical_key == onchain_key
      Process.sleep(150)
      assert {:ok, _} = MPP.Tempo.Store.get(store, canonical_key)
      assert {:ok, _} = MPP.Tempo.Store.get(store, onchain_key)
    end

    test "store get error surfaces as verification_failed", %{charge: charge} do
      # Override store with a failing module
      defmodule FailingStore do
        @moduledoc false
        @behaviour Store

        def get(_key), do: {:error, :connection_refused}
        def put(_key, _value), do: :ok
        # Required by the contract; unreached here (get fails first).
        def check_and_mark(_key, _value), do: :ok
      end

      charge = %{
        charge
        | method_details: Map.put(charge.method_details, "store", FailingStore)
      }

      charge = bind_challenge(charge)
      stub_receipt(bound_receipt())

      payload = %{"type" => "hash", "hash" => @tx_hash}
      assert {:error, %Errors{} = error} = TempoTestHelpers.verify_nonced(payload, charge)
      assert error.type =~ "internal-payment-error"
      assert error.detail =~ "An internal payment error occurred."
    end

    test "concurrent requests with same signed tx — only one succeeds", %{charge: charge} do
      charge = bind_challenge(charge)
      calldata = bound_calldata()
      call = build_call(@token_address, calldata)
      tx_hex = build_tempo_tx(calls: [call], chain_id: 42_431)

      stub_broadcast_and_receipt(bound_receipt())

      payload = %{"type" => "transaction", "signature" => tx_hex}

      # Fire two concurrent verify calls with identical signed tx
      tasks =
        for _ <- 1..2 do
          Task.async(fn -> TempoTestHelpers.verify_nonced(payload, charge) end)
        end

      results = Task.await_many(tasks)

      ok_count = Enum.count(results, &match?({:ok, _}, &1))
      error_count = Enum.count(results, &match?({:error, _}, &1))

      assert ok_count == 1, "Expected exactly 1 success, got #{ok_count}: #{inspect(results)}"
      assert error_count == 1, "Expected exactly 1 rejection, got #{error_count}: #{inspect(results)}"

      # The rejected one should cite "already used"
      [{:error, %Errors{} = error}] =
        Enum.filter(results, &match?({:error, _}, &1))

      assert error.detail =~ "already used"
    end

    test "definitive simulate rejection releases the slot so the same bytes retry", %{charge: charge} do
      charge = bind_challenge(charge)
      calldata = bound_calldata()
      call = build_call(@token_address, calldata)
      tx_hex = build_tempo_tx(calls: [call], chain_id: 42_431)
      payload = %{"type" => "transaction", "signature" => tx_hex}
      expected_key = "mpp:charge:" <> keccak256_hex(tx_hex)

      Req.Test.stub(Tempo, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        request = Jason.decode!(body)

        case request["method"] do
          # Asked before the send: the chain does not hold the transaction yet.
          "eth_getTransactionReceipt" ->
            Req.Test.json(conn, %{"jsonrpc" => "2.0", "result" => nil, "id" => 1})

          "eth_simulateV1" ->
            Req.Test.json(conn, %{
              "jsonrpc" => "2.0",
              "result" => [%{"calls" => [%{"status" => "0x0"}]}],
              "id" => 1
            })

          _ ->
            Req.Test.json(conn, %{"jsonrpc" => "2.0", "result" => nil, "id" => 1})
        end
      end)

      assert {:error, %Errors{} = error} = TempoTestHelpers.verify_nonced(payload, charge)
      assert error.detail =~ "Pre-broadcast simulation rejected"
      assert :not_found = TempoMemoryStore.get(expected_key)

      stub_broadcast_and_receipt(bound_receipt())
      assert {:ok, %Receipt{}} = TempoTestHelpers.verify_nonced(payload, charge)
      assert {:ok, _} = TempoMemoryStore.get(expected_key)
    end

    test "stale release does not remove a later attempt's reservation", %{charge: charge} do
      charge = bind_challenge(charge)
      calldata = bound_calldata()
      call = build_call(@token_address, calldata)
      tx_hex = build_tempo_tx(calls: [call], chain_id: 42_431)
      payload = %{"type" => "transaction", "signature" => tx_hex}
      expected_key = "mpp:charge:" <> keccak256_hex(tx_hex)
      later_token = "later-attempt-token"

      Req.Test.stub(Tempo, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        request = Jason.decode!(body)

        case request["method"] do
          # Asked before the send: the chain does not hold the transaction yet.
          "eth_getTransactionReceipt" ->
            Req.Test.json(conn, %{"jsonrpc" => "2.0", "result" => nil, "id" => 1})

          "eth_simulateV1" ->
            TempoMemoryStore.put(expected_key, later_token)

            Req.Test.json(conn, %{
              "jsonrpc" => "2.0",
              "result" => [%{"calls" => [%{"status" => "0x0"}]}],
              "id" => 1
            })

          _ ->
            Req.Test.json(conn, %{"jsonrpc" => "2.0", "result" => nil, "id" => 1})
        end
      end)

      assert {:error, %Errors{} = error} = TempoTestHelpers.verify_nonced(payload, charge)
      assert error.detail =~ "Pre-broadcast simulation rejected"
      assert {:ok, ^later_token} = TempoMemoryStore.get(expected_key)
    end

    test "raising delete/2 keeps the original error and the reserved slot", %{charge: charge} do
      charge = bind_challenge(charge)
      start_supervised!({FaultyDeleteStore, [mode: :raise]})

      charge = %{
        charge
        | method_details: Map.put(charge.method_details, "store", FaultyDeleteStore)
      }

      {payload, expected_key} = bound_transaction_payload()
      stub_simulate_reject()

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert {:error, %Errors{} = error} = TempoTestHelpers.verify_nonced(payload, charge)
          assert error.detail =~ "Pre-broadcast simulation rejected"
        end)

      assert log =~ "dedup reserve release failed"
      assert {:ok, _} = FaultyDeleteStore.get(expected_key)

      stub_broadcast_and_receipt(bound_receipt())
      assert {:error, %Errors{} = retry_error} = TempoTestHelpers.verify_nonced(payload, charge)
      assert retry_error.detail =~ "already used"
    end

    test "exiting delete/2 keeps the original error and the reserved slot", %{charge: charge} do
      charge = bind_challenge(charge)
      start_supervised!({FaultyDeleteStore, [mode: :exit]})

      charge = %{
        charge
        | method_details: Map.put(charge.method_details, "store", FaultyDeleteStore)
      }

      {payload, expected_key} = bound_transaction_payload()
      stub_simulate_reject()

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert {:error, %Errors{} = error} = TempoTestHelpers.verify_nonced(payload, charge)
          assert error.detail =~ "Pre-broadcast simulation rejected"
        end)

      assert log =~ "dedup reserve release exited"
      assert {:ok, _} = FaultyDeleteStore.get(expected_key)

      stub_broadcast_and_receipt(bound_receipt())
      assert {:error, %Errors{} = retry_error} = TempoTestHelpers.verify_nonced(payload, charge)
      assert retry_error.detail =~ "already used"
    end

    test "delete/2 error return keeps the original error and the reserved slot", %{charge: charge} do
      charge = bind_challenge(charge)
      start_supervised!({FaultyDeleteStore, [mode: :error]})

      charge = %{
        charge
        | method_details: Map.put(charge.method_details, "store", FaultyDeleteStore)
      }

      {payload, expected_key} = bound_transaction_payload()
      stub_simulate_reject()

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert {:error, %Errors{} = error} = TempoTestHelpers.verify_nonced(payload, charge)
          assert error.detail =~ "Pre-broadcast simulation rejected"
        end)

      assert log =~ "dedup reserve release failed"
      assert log =~ "store_failure"
      assert {:ok, _} = FaultyDeleteStore.get(expected_key)
    end

    test "an ambiguous sync send recovers the confirmed receipt within the polling bound", %{charge: charge} do
      charge = bind_challenge(charge)
      {payload, expected_key} = bound_transaction_payload()
      test_pid = self()
      {:ok, lookups} = Agent.start_link(fn -> 0 end)

      stub_send_outcome(
        fn conn, "eth_sendRawTransactionSync" ->
          send(test_pid, :broadcast_issued)
          Req.Test.transport_error(conn, :timeout)
        end,
        fn ->
          # The receipt shows up on the third lookup.
          if Agent.get_and_update(lookups, &{&1, &1 + 1}) >= 2, do: bound_receipt()
        end
      )

      assert {:ok, %Receipt{reference: reference}} = TempoTestHelpers.verify_nonced(payload, charge)
      assert reference == keccak256_hex(payload["signature"])
      assert_received :broadcast_issued
      assert Agent.get(lookups, & &1) == 3
      assert {:ok, _} = TempoMemoryStore.get(expected_key)
    end

    test "each ambiguous send error recovers the receipt", %{charge: charge} do
      charge = bind_challenge(charge)

      outcomes = [
        &Req.Test.transport_error(&1, :timeout),
        &Req.Test.transport_error(&1, :closed),
        &(&1 |> Plug.Conn.put_status(502) |> Plug.Conn.send_resp(502, "error code: 502\n")),
        &Req.Test.json(&1, %{"jsonrpc" => "2.0", "error" => %{"code" => 4, "message" => "timeout"}, "id" => 1}),
        &Req.Test.json(&1, %{"jsonrpc" => "2.0", "error" => %{"code" => -32_000, "message" => "already known"}, "id" => 1}),
        &Req.Test.json(&1, %{
          "jsonrpc" => "2.0",
          "error" => %{"code" => -32_000, "message" => "ExpiringNonceReplay"},
          "id" => 1
        }),
        &Req.Test.json(&1, %{
          "jsonrpc" => "2.0",
          "error" => %{"code" => -32_000, "message" => "expiring nonce transaction already included"},
          "id" => 1
        }),
        &Req.Test.json(&1, %{"jsonrpc" => "2.0", "error" => %{"code" => -32_000, "message" => "nonce too low"}, "id" => 1})
      ]

      for {outcome, nonce} <- Enum.with_index(outcomes) do
        {payload, _key} = bound_transaction_payload(gas_limit: 21_000 + nonce)
        stub_send_outcome(fn conn, _method -> outcome.(conn) end, fn -> bound_receipt() end)
        assert {:ok, %Receipt{}} = TempoTestHelpers.verify_nonced(payload, charge)
      end
    end

    test "a definitive rejection is not polled for a receipt", %{charge: charge} do
      charge = bind_challenge(charge)
      {payload, expected_key} = bound_transaction_payload()
      test_pid = self()

      stub_send_outcome(
        fn conn, _method ->
          Req.Test.json(conn, %{
            "jsonrpc" => "2.0",
            "error" => %{"code" => -32_003, "message" => "insufficient funds for gas"},
            "id" => 1
          })
        end,
        fn ->
          send(test_pid, :receipt_lookup)
          nil
        end
      )

      assert {:error, %Errors{detail: "An internal payment error occurred."}} =
               TempoTestHelpers.verify_nonced(payload, charge)

      refute_received :receipt_lookup
      assert :not_found = TempoMemoryStore.get(expected_key)
    end

    test "an unresolved sync send names the transaction hash and validBefore", %{charge: charge} do
      charge = bind_challenge(charge)
      valid_before = System.os_time(:second) + 600
      {payload, _key} = bound_transaction_payload(valid_before: valid_before, nonce_key: expiring_nonce_key())
      stub_send_outcome(fn conn, _method -> Req.Test.transport_error(conn, :timeout) end, fn -> nil end)

      assert {:error, %Errors{} = error} = TempoTestHelpers.verify_nonced(payload, charge)
      hash = keccak256_hex(payload["signature"])
      assert error.detail == unresolved_detail(hash, valid_before)
      assert Errors.client_detail(error) == "An internal payment error occurred."
    end

    test "an unresolved async send names the transaction hash and validBefore", %{charge: charge} do
      charge = bind_challenge(charge)
      charge = put_in(charge.method_details["wait_for_confirmation"], false)
      valid_before = System.os_time(:second) + 600
      {payload, _key} = bound_transaction_payload(valid_before: valid_before, nonce_key: expiring_nonce_key())
      stub_send_outcome(fn conn, "eth_sendRawTransaction" -> Req.Test.transport_error(conn, :timeout) end, fn -> nil end)

      assert {:error, %Errors{} = error} = TempoTestHelpers.verify_nonced(payload, charge)
      assert error.detail == unresolved_detail(keccak256_hex(payload["signature"]), valid_before)
    end

    test "an expired validBefore ends polling with one final lookup", %{charge: charge} do
      charge = bind_challenge(charge)
      charge = put_in(charge.method_details["confirmation_timeout_ms"], 60_000)
      valid_before = System.os_time(:second) - 10
      {payload, _key} = bound_transaction_payload(valid_before: valid_before, nonce_key: expiring_nonce_key())
      {:ok, lookups} = Agent.start_link(fn -> 0 end)

      stub_send_outcome(fn conn, _method -> Req.Test.transport_error(conn, :timeout) end, fn ->
        Agent.update(lookups, &(&1 + 1))
        nil
      end)

      assert {:error, %Errors{detail: "Broadcast outcome is unknown" <> _}} =
               TempoTestHelpers.verify_nonced(payload, charge)

      assert Agent.get(lookups, & &1) == 2
    end

    test "a retry after an unresolved send recovers the receipt, and only once", %{charge: charge} do
      charge = bind_challenge(charge)
      {payload, expected_key} = bound_transaction_payload()
      {:ok, mined?} = Agent.start_link(fn -> false end)
      test_pid = self()

      stub_send_outcome(
        fn conn, "eth_sendRawTransactionSync" ->
          send(test_pid, :broadcast_issued)

          if Agent.get(mined?, & &1) do
            Req.Test.json(conn, %{
              "jsonrpc" => "2.0",
              "error" => %{"code" => -32_000, "message" => "expiring nonce transaction already included"},
              "id" => 1
            })
          else
            Req.Test.transport_error(conn, :timeout)
          end
        end,
        fn -> if Agent.get(mined?, & &1), do: bound_receipt() end
      )

      assert {:error, %Errors{detail: "Broadcast outcome is unknown" <> _}} =
               TempoTestHelpers.verify_nonced(payload, charge)

      # Only a settled payment consumes the credential.
      assert :not_found = TempoMemoryStore.get(expected_key)

      # The retry finds the transaction included and settles it as this
      # server's own broadcast, without sending it again.
      Agent.update(mined?, fn _ -> true end)
      assert {:ok, %Receipt{}} = TempoTestHelpers.verify_nonced(payload, charge)
      assert {:ok, _} = TempoMemoryStore.get(expected_key)
      assert :not_found = TempoMemoryStore.get("mpp:charge:broadcast:" <> keccak256_hex(payload["signature"]))

      # A settled transaction is never accepted again, whether resent or presented by hash.
      assert {:error, %Errors{detail: "Transaction hash already used"}} = TempoTestHelpers.verify_nonced(payload, charge)

      hash_payload = %{"type" => "hash", "hash" => keccak256_hex(payload["signature"])}

      assert {:error, %Errors{detail: "Transaction hash already used"}} =
               TempoTestHelpers.verify_nonced(hash_payload, charge)

      assert_received :broadcast_issued
      refute_received :broadcast_issued
    end

    test "a recorded unsponsored send can settle its original challenge with a plain transfer", %{charge: charge} do
      charge = bind_challenge(charge)

      for {already_included?, gas} <- [{true, 21_000}, {false, 22_000}] do
        {payload, key} = plain_transaction_payload(gas_limit: gas)
        hash = keccak256_hex(payload["signature"])
        record = "mpp:charge:broadcast:" <> hash
        :ok = TempoMemoryStore.put(record, @challenge_id)

        other = put_in(charge.method_details["challenge_id"], "another-challenge")

        assert {:error, %Errors{detail: "Payment memo is not bound to this challenge"}} =
                 TempoTestHelpers.verify_nonced(payload, other)

        if already_included? do
          Req.Test.stub(Tempo, fn conn ->
            {:ok, body, conn} = Plug.Conn.read_body(conn)

            case Jason.decode!(body)["method"] do
              "eth_simulateV1" ->
                Req.Test.json(conn, simulate_success_body())

              "eth_getTransactionReceipt" ->
                Req.Test.json(conn, %{
                  "jsonrpc" => "2.0",
                  "result" => receipt_for_hash(success_receipt(), hd(Jason.decode!(body)["params"])),
                  "id" => 1
                })
            end
          end)
        else
          stub_send_outcome(fn conn, _method -> Req.Test.json(conn, already_known_body()) end, fn -> success_receipt() end)
        end

        assert {:ok, %Receipt{reference: ^hash}} = TempoTestHelpers.verify_nonced(payload, charge)
        assert {:ok, _holder} = TempoMemoryStore.get(key)
        assert :not_found = TempoMemoryStore.get(record)
      end
    end

    test "a concurrent retry during an in-flight send is rejected, so one send settles once", %{charge: charge} do
      charge = bind_challenge(charge)
      {payload, _key} = bound_transaction_payload()
      parent = self()

      stub_send_outcome(
        fn conn, "eth_sendRawTransactionSync" ->
          send(parent, {:send_entered, self()})

          receive do
            :release_send -> Req.Test.transport_error(conn, :timeout)
          after
            to_timeout(second: 5) -> Req.Test.transport_error(conn, :timeout)
          end
        end,
        fn -> bound_receipt() end
      )

      first = Task.async(fn -> TempoTestHelpers.verify_nonced(payload, charge) end)
      assert_receive {:send_entered, send_pid}, to_timeout(second: 5)
      assert {:error, %Errors{detail: "Transaction hash already used"}} = TempoTestHelpers.verify_nonced(payload, charge)
      send(send_pid, :release_send)
      assert {:ok, %Receipt{}} = Task.await(first, to_timeout(second: 5))
    end

    test "a transaction that is already included is a replayed credential and is not sent", %{charge: charge} do
      charge = bind_challenge(charge)
      {payload, expected_key} = bound_transaction_payload()
      test_pid = self()

      Req.Test.stub(Tempo, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)

        case Jason.decode!(body)["method"] do
          method when method in ["eth_simulateV1", "eth_sendRawTransactionSync"] ->
            send(test_pid, {:rpc, method})

            Req.Test.json(conn, %{
              "jsonrpc" => "2.0",
              "error" => %{"code" => -32_003, "message" => "expiring nonce transaction already included"},
              "id" => 1
            })

          "eth_getTransactionReceipt" ->
            Req.Test.json(conn, %{
              "jsonrpc" => "2.0",
              "result" => receipt_for_hash(bound_receipt(), hd(Jason.decode!(body)["params"])),
              "id" => 1
            })
        end
      end)

      assert {:error, %Errors{detail: "Transaction hash already used"} = error} =
               TempoTestHelpers.verify_nonced(payload, charge)

      assert error.type =~ "invalid-challenge"
      refute_received {:rpc, "eth_sendRawTransactionSync"}
      assert :not_found = TempoMemoryStore.get(expected_key)
    end

    test "a rejected simulation of an included transaction is a replay, and its hash still pays once", %{charge: charge} do
      charge = bind_challenge(charge)

      for {simulation, gas} <- [{:revert, 21_000}, {:eth_call_revert, 22_000}] do
        {payload, key} = bound_transaction_payload(gas_limit: gas)
        hash = keccak256_hex(payload["signature"])

        stub_rejected_simulation_with_receipt(simulation)

        assert {:error, %Errors{detail: "Transaction hash already used", funding_url: nil} = error} =
                 TempoTestHelpers.verify_nonced(payload, charge)

        assert error.type =~ "invalid-challenge"
        assert_received {:rpc, "eth_getTransactionReceipt", [^hash]}
        refute_received {:rpc, "eth_sendRawTransactionSync", _params}
        assert :not_found = TempoMemoryStore.get(key)

        # The rejection accepted no payment, so the transfer still pays by its hash, once.
        hash_payload = %{"type" => "hash", "hash" => hash}
        assert {:ok, %Receipt{reference: ^hash}} = TempoTestHelpers.verify_nonced(hash_payload, charge)

        assert {:error, %Errors{detail: "Transaction hash already used"} = error} =
                 TempoTestHelpers.verify_nonced(hash_payload, charge)

        assert error.type =~ "invalid-challenge"
      end
    end

    test "a rejected simulation looks up the canonical hash of an alternate encoding", %{charge: charge} do
      charge = bind_challenge(charge)
      {%{"signature" => canonical_tx}, _key} = bound_transaction_payload()
      canonical_hash = keccak256_hex(canonical_tx)

      for alternate_tx <- [with_alternate_signature_encoding(canonical_tx), to_raw_recovery_id(canonical_tx)] do
        refute keccak256_hex(alternate_tx) == canonical_hash

        stub_rejected_simulation_with_receipt(:revert)

        assert {:error, %Errors{} = error} =
                 TempoTestHelpers.verify_nonced(%{"type" => "transaction", "signature" => alternate_tx}, charge)

        assert error.type =~ "invalid-challenge"
        assert_received {:rpc, "eth_getTransactionReceipt", [^canonical_hash]}
        refute_received {:rpc, "eth_getTransactionReceipt", _params}
      end
    end

    test "a rejected simulation of an included transaction is a replay without a store", %{charge: charge} do
      charge = charge |> bind_challenge() |> put_in([Access.key(:method_details), "store"], false)
      {payload, _key} = bound_transaction_payload()

      stub_rejected_simulation_with_receipt(:revert)

      assert {:error, %Errors{detail: "Transaction hash already used"} = error} =
               TempoTestHelpers.verify_nonced(payload, charge)

      assert error.type =~ "invalid-challenge"
    end

    test "a rejected simulation without a visible receipt keeps its answer and frees the hash", %{charge: charge} do
      charge = bind_challenge(charge)
      {payload, key} = bound_transaction_payload()

      for lookup <- [
            fn conn, _ -> Req.Test.json(conn, receipt_body(nil)) end,
            fn conn, _ -> Req.Test.transport_error(conn, :timeout) end
          ] do
        stub_rejected_simulation_with_receipt(:revert, lookup)

        assert {:error, %Errors{detail: "Pre-broadcast simulation rejected the transaction"} = error} =
                 TempoTestHelpers.verify_nonced(payload, charge)

        assert error.type =~ "verification-failed"
        assert_received {:rpc, "eth_getTransactionReceipt", _params}
        assert :not_found = TempoMemoryStore.get(key)
      end
    end

    test "a rejected simulation of this server's own included broadcast settles by its receipt", %{charge: charge} do
      charge = bind_challenge(charge)
      {payload, key} = bound_transaction_payload()
      hash = keccak256_hex(payload["signature"])
      record = "mpp:charge:broadcast:" <> hash
      :ok = TempoMemoryStore.put(record, @challenge_id)

      stub_rejected_simulation_with_receipt(:revert)

      assert {:ok, %Receipt{reference: ^hash}} = TempoTestHelpers.verify_nonced(payload, charge)

      # One lookup decides: a second one that missed would send a rejected transaction.
      assert_received {:rpc, "eth_getTransactionReceipt", [^hash]}
      refute_received {:rpc, "eth_getTransactionReceipt", _params}
      refute_received {:rpc, "eth_sendRawTransactionSync", _params}
      assert {:ok, _holder} = TempoMemoryStore.get(key)
      assert :not_found = TempoMemoryStore.get(record)
    end

    test "a rejected simulation of an included transaction with an unreadable record is a store fault", %{charge: charge} do
      charge = charge |> bind_challenge() |> put_in([Access.key(:method_details), "store"], BroadcastRecordFaultStore)
      {payload, key} = bound_transaction_payload()

      stub_rejected_simulation_with_receipt(:revert)

      Process.put(:broadcast_read_fault, true)

      assert {:error, %Errors{} = error} = TempoTestHelpers.verify_nonced(payload, charge)
      assert error.type =~ "internal-payment-error"
      assert :not_found = TempoMemoryStore.get(key)
    end

    test "a transaction another party submitted counts only with this challenge's memo", %{charge: charge} do
      charge = bind_challenge(charge)
      bound = attribution_memo(@realm, @challenge_id)
      duplicate = fn conn, _method -> Req.Test.json(conn, already_known_body()) end

      # No memo: the node holds it already, so it was not this server's send.
      {payload, key} = bound_transaction_payload()
      record = "mpp:charge:broadcast:" <> keccak256_hex(payload["signature"])
      stub_send_outcome(duplicate, fn -> success_receipt(logs: [transfer_log(from: test_sender_address())]) end)

      assert {:error, %Errors{} = error} = TempoTestHelpers.verify_nonced(payload, charge)
      assert error.type =~ "verification-failed"
      assert :not_found = TempoMemoryStore.get(key)
      assert :not_found = TempoMemoryStore.get(record)

      # A retry finds it included and holds no record of its own for it.
      assert {:error, %Errors{detail: "Transaction hash already used"}} = TempoTestHelpers.verify_nonced(payload, charge)

      call = build_call(@token_address, transfer_with_memo_calldata(@recipient, 1_000_000, bound))
      tx_hex = build_tempo_tx(calls: [call], chain_id: 42_431)

      stub_send_outcome(duplicate, fn ->
        success_receipt(logs: [transfer_with_memo_log(from: test_sender_address(), memo: bound)])
      end)

      assert {:ok, %Receipt{}} =
               TempoTestHelpers.verify_nonced(%{"type" => "transaction", "signature" => tx_hex}, charge)
    end

    test "a duplicate answer without a receipt leaves nothing a retry could settle as its own", %{charge: charge} do
      charge = charge |> bind_challenge() |> put_in([Access.key(:method_details), "wait_for_confirmation"], false)
      {payload, key} = bound_transaction_payload()
      record = "mpp:charge:broadcast:" <> keccak256_hex(payload["signature"])
      {:ok, mined?} = Agent.start_link(fn -> false end)

      stub_send_outcome(
        fn conn, "eth_sendRawTransaction" -> Req.Test.json(conn, already_known_body()) end,
        fn -> if Agent.get(mined?, & &1), do: bound_receipt() end
      )

      assert {:error, %Errors{detail: "Broadcast outcome is unknown" <> _}} =
               TempoTestHelpers.verify_nonced(payload, charge)

      assert :not_found = TempoMemoryStore.get(record)

      Agent.update(mined?, fn _ -> true end)
      assert {:error, %Errors{detail: "Transaction hash already used"}} = TempoTestHelpers.verify_nonced(payload, charge)
      assert :not_found = TempoMemoryStore.get(key)
    end

    test "the broadcast record belongs to one challenge and ends with a definitive rejection", %{charge: charge} do
      charge = bind_challenge(charge)
      {payload, _key} = bound_transaction_payload()
      record = "mpp:charge:broadcast:" <> keccak256_hex(payload["signature"])
      {:ok, mined?} = Agent.start_link(fn -> false end)

      stub_send_outcome(
        fn conn, _method -> Req.Test.transport_error(conn, :timeout) end,
        fn -> if Agent.get(mined?, & &1), do: bound_receipt() end
      )

      assert {:error, %Errors{detail: "Broadcast outcome is unknown" <> _}} =
               TempoTestHelpers.verify_nonced(payload, charge)

      assert {:ok, @challenge_id} = TempoMemoryStore.get(record)

      # The recorded transaction belongs to the original challenge.
      Agent.update(mined?, fn _ -> true end)
      other = put_in(charge.method_details["challenge_id"], "another-challenge")

      assert {:error, %Errors{detail: "Payment memo is not bound to this challenge"}} =
               TempoTestHelpers.verify_nonced(payload, other)

      assert {:ok, @challenge_id} = TempoMemoryStore.get(record)

      # The challenge that sent it settles it, once.
      assert {:ok, %Receipt{}} = TempoTestHelpers.verify_nonced(payload, charge)
      assert :not_found = TempoMemoryStore.get(record)
      assert {:error, %Errors{detail: "Transaction hash already used"}} = TempoTestHelpers.verify_nonced(payload, charge)

      {rejected, _key} = bound_transaction_payload(gas_limit: 22_000)
      rejected_record = "mpp:charge:broadcast:" <> keccak256_hex(rejected["signature"])

      stub_send_outcome(
        fn conn, _method ->
          Req.Test.json(conn, %{
            "jsonrpc" => "2.0",
            "error" => %{"code" => -32_003, "message" => "insufficient funds"},
            "id" => 1
          })
        end,
        fn -> nil end
      )

      assert {:error, %Errors{detail: "An internal payment error occurred."}} =
               TempoTestHelpers.verify_nonced(rejected, charge)

      assert :not_found = TempoMemoryStore.get(rejected_record)
    end

    test "a pending broadcast another challenge holds is not sent for this one", %{charge: charge} do
      charge = bind_challenge(charge)
      {payload, expected_key} = bound_transaction_payload()
      record = "mpp:charge:broadcast:" <> keccak256_hex(payload["signature"])
      test_pid = self()

      stub_send_outcome(
        fn conn, method ->
          send(test_pid, {:sent, method})
          Req.Test.transport_error(conn, :timeout)
        end,
        fn -> nil end
      )

      :ok = TempoMemoryStore.put(record, "another-challenge")

      assert {:error, %Errors{detail: "Transaction hash already used"}} =
               TempoTestHelpers.verify_nonced(payload, charge)

      refute_received {:sent, _method}
      assert {:ok, "another-challenge"} = TempoMemoryStore.get(record)
      assert :not_found = TempoMemoryStore.get(expected_key)
    end

    test "an unreadable broadcast record is a store fault, never a used hash", %{charge: charge} do
      charge = charge |> bind_challenge() |> put_in([Access.key(:method_details), "store"], BroadcastRecordFaultStore)
      {payload, expected_key} = bound_transaction_payload()
      test_pid = self()

      Req.Test.stub(Tempo, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)

        case Jason.decode!(body)["method"] do
          "eth_simulateV1" ->
            Req.Test.json(conn, simulate_success_body())

          "eth_getTransactionReceipt" ->
            Req.Test.json(conn, %{
              "jsonrpc" => "2.0",
              "result" => receipt_for_hash(success_receipt(), hd(Jason.decode!(body)["params"])),
              "id" => 1
            })

          method ->
            send(test_pid, {:sent, method})
            Req.Test.transport_error(conn, :timeout)
        end
      end)

      Process.put(:broadcast_read_fault, true)

      assert {:error, %Errors{detail: "An internal payment error occurred."}} =
               TempoTestHelpers.verify_nonced(payload, charge)

      Process.delete(:broadcast_read_fault)

      assert {:error, %Errors{detail: "Transaction hash already used"}} =
               TempoTestHelpers.verify_nonced(payload, charge)

      refute_received {:sent, _method}
      assert :not_found = TempoMemoryStore.get(expected_key)
    end

    test "a failed duplicate receipt keeps the reservation until its broadcast record is cleared", %{charge: charge} do
      charge = charge |> bind_challenge() |> put_in([Access.key(:method_details), "store"], BroadcastRecordFaultStore)
      {payload, key} = bound_transaction_payload()
      stub_send_outcome(fn conn, _method -> Req.Test.json(conn, already_known_body()) end, fn -> success_receipt() end)
      Process.put(:broadcast_delete_fault, true)

      assert {:error, %Errors{detail: "No matching Transfer event found in transaction"}} =
               TempoTestHelpers.verify_nonced(payload, charge)

      assert {:ok, _reservation} = TempoMemoryStore.get(key)
      Process.delete(:broadcast_delete_fault)
      assert {:error, %Errors{detail: "Transaction hash already used"}} = TempoTestHelpers.verify_nonced(payload, charge)
    end

    test "a refused send whose broadcast record cannot be removed keeps its reservation", %{charge: charge} do
      charge = charge |> bind_challenge() |> put_in([Access.key(:method_details), "store"], BroadcastRecordFaultStore)
      {payload, expected_key} = bound_transaction_payload()
      record = "mpp:charge:broadcast:" <> keccak256_hex(payload["signature"])
      {:ok, mined?} = Agent.start_link(fn -> false end)

      stub_send_outcome(
        fn conn, _method ->
          Req.Test.json(conn, %{
            "jsonrpc" => "2.0",
            "error" => %{"code" => -32_003, "message" => "insufficient funds"},
            "id" => 1
          })
        end,
        fn -> if Agent.get(mined?, & &1), do: bound_receipt() end
      )

      Process.put(:broadcast_delete_fault, true)

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert {:error, %Errors{detail: "An internal payment error occurred."}} =
                   TempoTestHelpers.verify_nonced(payload, charge)
        end)

      assert log =~ "broadcast record removal failed"
      assert {:ok, @challenge_id} = TempoMemoryStore.get(record)
      assert {:ok, _token} = TempoMemoryStore.get(expected_key)

      # Included later, the transaction does not settle through the kept record.
      Agent.update(mined?, fn _ -> true end)

      assert {:error, %Errors{detail: detail}} = TempoTestHelpers.verify_nonced(payload, charge)
      assert detail =~ "already used"
    end

    test "an unsponsored transaction needs challenge context before sending", %{charge: charge} do
      record_chain_mismatch_rpc_calls()

      for {payload, key} <- [plain_transaction_payload(), bound_transaction_payload()] do
        assert {:error, %Errors{detail: "Payment memo is not bound to this challenge"}} =
                 Tempo.verify(payload, charge)

        assert :not_found = TempoMemoryStore.get(key)
        assert :not_found = TempoMemoryStore.get("mpp:charge:broadcast:" <> keccak256_hex(payload["signature"]))
      end

      refute_received {:rpc_call, _method}
    end

    test "a failed receipt lookup ahead of the send stops the payment before anything is sent", %{charge: charge} do
      charge = bind_challenge(charge)
      {payload, expected_key} = bound_transaction_payload()
      test_pid = self()

      Req.Test.stub(Tempo, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)

        case Jason.decode!(body)["method"] do
          "eth_simulateV1" ->
            Req.Test.json(conn, simulate_success_body())

          "eth_getTransactionReceipt" ->
            Req.Test.json(conn, %{"jsonrpc" => "2.0", "error" => %{"code" => -32_000, "message" => "busy"}, "id" => 1})

          method ->
            send(test_pid, {:rpc, method})

            Req.Test.json(conn, %{
              "jsonrpc" => "2.0",
              "result" => sent_receipt(Jason.decode!(body), bound_receipt()),
              "id" => 1
            })
        end
      end)

      assert {:error, %Errors{detail: "An internal payment error occurred."}} =
               TempoTestHelpers.verify_nonced(payload, charge)

      refute_received {:rpc, _}
      assert :not_found = TempoMemoryStore.get(expected_key)
    end

    test "a recovered receipt that reverted is not accepted", %{charge: charge} do
      charge = bind_challenge(charge)
      {payload, expected_key} = bound_transaction_payload()
      stub_send_outcome(fn conn, _method -> Req.Test.transport_error(conn, :timeout) end, fn -> reverted_receipt() end)

      assert {:error, %Errors{} = error} = TempoTestHelpers.verify_nonced(payload, charge)
      assert error.detail =~ "reverted"
      assert :not_found = TempoMemoryStore.get(expected_key)
    end

    test "missing rpc_url after reserve leaves the signed tx retriable", %{charge: charge} do
      charge = bind_challenge(charge)
      calldata = bound_calldata()
      call = build_call(@token_address, calldata)
      tx_hex = build_tempo_tx(calls: [call], chain_id: 42_431)
      payload = %{"type" => "transaction", "signature" => tx_hex}
      expected_key = "mpp:charge:" <> keccak256_hex(tx_hex)

      charge_without_rpc = %{charge | method_details: Map.delete(charge.method_details, "rpc_url")}

      assert {:error, %Errors{} = error} = TempoTestHelpers.verify_nonced(payload, charge_without_rpc)
      assert error.detail =~ "rpc_url"
      assert :not_found = TempoMemoryStore.get(expected_key)

      stub_broadcast_and_receipt(bound_receipt())
      assert {:ok, %Receipt{}} = TempoTestHelpers.verify_nonced(payload, charge)
    end

    test "concurrent duplicate during the reserved window is rejected exactly once against ConCacheStore",
         %{charge: charge} do
      charge = bind_challenge(charge)
      store = start_sponsor_store()
      charge = %{charge | method_details: Map.put(charge.method_details, "store", store)}
      {ConCacheStore, store_opts} = store

      calldata = bound_calldata()
      call = build_call(@token_address, calldata)
      tx_hex = build_tempo_tx(calls: [call], chain_id: 42_431)
      payload = %{"type" => "transaction", "signature" => tx_hex}
      expected_key = "mpp:charge:" <> keccak256_hex(tx_hex)
      parent = self()

      Req.Test.stub(Tempo, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        request = Jason.decode!(body)

        case request["method"] do
          # Asked before the send: the chain does not hold the transaction yet.
          "eth_getTransactionReceipt" ->
            Req.Test.json(conn, %{"jsonrpc" => "2.0", "result" => nil, "id" => 1})

          "eth_simulateV1" ->
            send(parent, {:simulate_entered, self()})

            receive do
              :release_simulate -> Req.Test.json(conn, simulate_success_body())
            after
              to_timeout(second: 5) -> Req.Test.transport_error(conn, :timeout)
            end

          "eth_sendRawTransactionSync" ->
            Req.Test.json(conn, %{"jsonrpc" => "2.0", "result" => sent_receipt(request, bound_receipt()), "id" => 1})
        end
      end)

      first = Task.async(fn -> TempoTestHelpers.verify_nonced(payload, charge) end)
      assert_receive {:simulate_entered, sim_pid}, to_timeout(second: 5)
      assert {:ok, _} = ConCacheStore.get(expected_key, store_opts)

      assert {:error, %Errors{} = error} = TempoTestHelpers.verify_nonced(payload, charge)
      assert error.detail =~ "already used"

      send(sim_pid, :release_simulate)
      assert {:ok, %Receipt{}} = Task.await(first, to_timeout(second: 5))
    end

    test "a settled-hash mark crash fails closed and frees the transaction for a retry", %{charge: charge} do
      # Store that accepts the pre-broadcast reservation but raises on the
      # post-broadcast mark of the distinct on-chain hash
      defmodule CrashingPutStore do
        @moduledoc false
        @behaviour Store

        use Agent

        def start_link(_opts), do: Agent.start_link(fn -> %{} end, name: __MODULE__)

        def get(key) do
          case Agent.get(__MODULE__, &Map.get(&1, key)) do
            nil -> :not_found
            value -> {:ok, value}
          end
        end

        def put(key, value), do: Agent.update(__MODULE__, &Map.put(&1, key, value))

        def delete(key, expected) do
          Agent.update(__MODULE__, fn state ->
            if Map.get(state, key) == expected, do: Map.delete(state, key), else: state
          end)
        end

        defdelegate update(key, fun, opts), to: SponsorLifecycleStore

        def check_and_mark("mpp:charge:0x" <> _rest, value) when is_integer(value) do
          send(Agent.get(__MODULE__, &Map.fetch!(&1, :test_pid)), :post_broadcast_mark)

          case Agent.get(__MODULE__, &Map.get(&1, :fault, :raise)) do
            :raise -> raise "store crashed!"
            :error -> {:error, :unavailable}
            :exit -> exit(:store_down)
          end
        end

        def check_and_mark(key, value) do
          Agent.get_and_update(__MODULE__, fn state ->
            if Map.has_key?(state, key) do
              {{:error, :already_exists}, state}
            else
              {:ok, Map.put(state, key, value)}
            end
          end)
        end
      end

      start_supervised!(CrashingPutStore)
      test_pid = self()
      Agent.update(CrashingPutStore, &Map.put(&1, :test_pid, test_pid))

      charge = %{
        charge
        | method_details: Map.put(charge.method_details, "store", CrashingPutStore)
      }

      {charge, payload} = sponsored_payment(charge)
      stub_broadcast_and_receipt(success_receipt())

      # The reservation does not guard the settled hash, so an unrecorded claim must not settle,
      # whether the store raises, answers an error, or exits.
      for fault <- [:raise, :error, :exit] do
        Agent.update(CrashingPutStore, &Map.put(&1, :fault, fault))

        assert {:error, %Errors{detail: "An internal payment error occurred."}} =
                 TempoTestHelpers.verify_nonced(payload, charge)

        assert_received :post_broadcast_mark
      end
    end

    test "post-broadcast dead store process does not fail the request", %{charge: charge} do
      charge = bind_challenge(charge)
      # Store with a real Agent for check_and_mark, but we kill it before post-broadcast
      defmodule DeadProcessStore do
        @moduledoc false
        @behaviour MPP.Tempo.Store

        use Agent

        def start_link(_opts), do: Agent.start_link(fn -> %{} end, name: __MODULE__)

        def get(key) do
          case Agent.get(__MODULE__, &Map.get(&1, key)) do
            nil -> :not_found
            value -> {:ok, value}
          end
        end

        def put(_key, _value), do: Agent.update(__MODULE__, & &1)

        def check_and_mark(key, value) do
          Agent.get_and_update(__MODULE__, fn state ->
            if Map.has_key?(state, key) do
              {{:error, :already_exists}, state}
            else
              {:ok, Map.put(state, key, value)}
            end
          end)
        end
      end

      start_supervised!(DeadProcessStore)

      charge = %{
        charge
        | method_details: Map.put(charge.method_details, "store", DeadProcessStore)
      }

      Req.Test.stub(Tempo, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        request = Jason.decode!(body)

        case request["method"] do
          # Asked before the send: the chain does not hold the transaction yet.
          "eth_getTransactionReceipt" ->
            Req.Test.json(conn, %{"jsonrpc" => "2.0", "result" => nil, "id" => 1})

          "eth_simulateV1" ->
            Req.Test.json(conn, simulate_success_body())

          "eth_sendRawTransactionSync" ->
            Agent.stop(DeadProcessStore)
            Req.Test.json(conn, receipt_body(sent_receipt(request, bound_receipt())))
        end
      end)

      calldata = bound_calldata()
      call = build_call(@token_address, calldata)
      tx_hex = build_tempo_tx(calls: [call], chain_id: 42_431)

      payload = %{"type" => "transaction", "signature" => tx_hex}

      assert {:ok, %Receipt{reference: reference}} = TempoTestHelpers.verify_nonced(payload, charge)
      assert reference == keccak256_hex(tx_hex)
    end

    test "validate_config! rejects invalid store module" do
      assert_raise ArgumentError, ~r/must be a module implementing/, fn ->
        Tempo.validate_config!(%{"rpc_url" => "https://example.com", "store" => :not_a_real_module})
      end

      assert_raise ArgumentError, ~r/must be a module implementing/, fn ->
        Tempo.validate_config!(%{"rpc_url" => "https://example.com", "store" => "not_a_module"})
      end
    end

    test "validate_config! rejects a ConCacheStore tuple whose opts is not a keyword list" do
      assert_raise ArgumentError, ~r/must be a keyword list/, fn ->
        Tempo.validate_config!(%{"rpc_url" => "https://example.com", "store" => {ConCacheStore, [1, 2, 3]}})
      end
    end
  end

  describe "verify/2 — ConCacheStore" do
    setup %{charge: charge} do
      # Use a uniquely-named instance — the default :mpp_tempo_dedup is already
      # started by MPP.Application, so starting another default-named one collides.
      name = :test_cc_dedup
      start_supervised!(ConCacheStore.child_spec(name: name, ttl: to_timeout(second: 10)))

      charge = %{
        charge
        | method_details: Map.put(charge.method_details, "store", {ConCacheStore, name: name})
      }

      {:ok, charge: charge}
    end

    test "hash path stores and rejects replay", %{charge: charge} do
      charge = bind_challenge(charge)
      stub_receipt(bound_receipt())

      payload = %{"type" => "hash", "hash" => @tx_hash}

      assert {:ok, %Receipt{}} = TempoTestHelpers.verify_nonced(payload, charge)

      # Replay rejected
      assert {:error, %Errors{} = error} = TempoTestHelpers.verify_nonced(payload, charge)
      assert error.detail =~ "already used"
    end

    test "concurrent hash-credential requests for same confirmed hash — exactly one succeeds", %{
      charge: charge
    } do
      charge = bind_challenge(charge)
      stub_receipt(bound_receipt())

      payload = %{"type" => "hash", "hash" => @tx_hash}

      # Two concurrent verifications of the same confirmed on-chain hash both pass the
      # early read and fetch the receipt, then collide at the atomic commit
      # (check_and_mark) — exactly one wins, the other is rejected as already-used.
      tasks =
        for _ <- 1..2 do
          Task.async(fn -> TempoTestHelpers.verify_nonced(payload, charge) end)
        end

      results = Task.await_many(tasks)

      ok_count = Enum.count(results, &match?({:ok, _}, &1))
      error_count = Enum.count(results, &match?({:error, _}, &1))

      assert ok_count == 1, "Expected exactly 1 success, got #{ok_count}: #{inspect(results)}"
      assert error_count == 1, "Expected exactly 1 rejection, got #{error_count}: #{inspect(results)}"

      [{:error, %Errors{} = error}] = Enum.filter(results, &match?({:error, _}, &1))
      assert error.detail =~ "already used"
    end

    test "transaction path stores and rejects replay", %{charge: charge} do
      charge = bind_challenge(charge)
      calldata = bound_calldata()
      call = build_call(@token_address, calldata)
      tx_hex = build_tempo_tx(calls: [call], chain_id: 42_431)

      stub_broadcast_and_receipt(bound_receipt())

      payload = %{"type" => "transaction", "signature" => tx_hex}

      assert {:ok, %Receipt{}} = TempoTestHelpers.verify_nonced(payload, charge)

      # Replay rejected
      assert {:error, %Errors{} = error} = TempoTestHelpers.verify_nonced(payload, charge)
      assert error.detail =~ "already used"
    end

    test "validate_config! accepts ConCacheStore" do
      assert :ok = Tempo.validate_config!(%{"rpc_url" => "https://example.com", "store" => ConCacheStore})
    end

    test "validate_config! accepts named ConCacheStore tuple" do
      assert :ok =
               Tempo.validate_config!(%{
                 "rpc_url" => "https://example.com",
                 "store" => {ConCacheStore, name: :my_custom_dedup}
               })
    end

    test "child_spec id avoids ConCache collision" do
      spec = ConCacheStore.child_spec([])
      assert spec.id == {ConCacheStore, :mpp_tempo_dedup}
    end

    test "child_spec with no args uses defaults" do
      spec = ConCacheStore.child_spec()
      assert spec.id == {ConCacheStore, :mpp_tempo_dedup}
      assert is_tuple(spec.start)
    end

    test "child_spec accepts custom name" do
      spec = ConCacheStore.child_spec(name: :my_custom_dedup)
      assert spec.id == {ConCacheStore, :my_custom_dedup}
    end

    test "custom named store works end-to-end", %{charge: charge} do
      custom_name = :my_custom_dedup
      start_supervised!(ConCacheStore.child_spec(name: custom_name, ttl: to_timeout(second: 10)))

      named_charge = %{
        charge
        | method_details: Map.put(charge.method_details, "store", {ConCacheStore, name: custom_name})
      }

      named_charge = bind_challenge(named_charge)
      stub_receipt(bound_receipt())

      payload = %{"type" => "hash", "hash" => @tx_hash}

      assert {:ok, %Receipt{}} = TempoTestHelpers.verify_nonced(payload, named_charge)
      assert {:error, %Errors{} = error} = TempoTestHelpers.verify_nonced(payload, named_charge)
      assert error.detail =~ "already used"
    end

    test "named ConCacheStore tuple works for transaction path (atomic reserve)", %{charge: charge} do
      charge = bind_challenge(charge)
      custom_name = :tx_path_dedup
      start_supervised!(ConCacheStore.child_spec(name: custom_name, ttl: to_timeout(second: 10)))

      named_charge = %{
        charge
        | method_details: Map.put(charge.method_details, "store", {ConCacheStore, name: custom_name})
      }

      calldata = bound_calldata()
      call = build_call(@token_address, calldata)
      tx_hex = build_tempo_tx(calls: [call], chain_id: 42_431)

      stub_broadcast_and_receipt(bound_receipt())

      payload = %{"type" => "transaction", "signature" => tx_hex}

      # First call succeeds via atomic check_and_mark on named store
      assert {:ok, %Receipt{}} = TempoTestHelpers.verify_nonced(payload, named_charge)

      # Replay rejected
      assert {:error, %Errors{} = error} = TempoTestHelpers.verify_nonced(payload, named_charge)
      assert error.detail =~ "already used"
    end

    test "check_and_mark is atomic — concurrent tx submissions", %{charge: charge} do
      charge = bind_challenge(charge)
      calldata = bound_calldata()
      call = build_call(@token_address, calldata)
      tx_hex = build_tempo_tx(calls: [call], chain_id: 42_431)

      stub_broadcast_and_receipt(bound_receipt())

      payload = %{"type" => "transaction", "signature" => tx_hex}

      # Run 5 concurrent verifications — exactly 1 should succeed via atomic reserve
      tasks =
        for _ <- 1..5 do
          Task.async(fn -> TempoTestHelpers.verify_nonced(payload, charge) end)
        end

      results = Task.await_many(tasks)
      successes = Enum.count(results, &match?({:ok, _}, &1))
      failures = Enum.count(results, &match?({:error, _}, &1))

      assert successes == 1, "Expected exactly 1 success, got #{successes}"
      assert failures == 4, "Expected exactly 4 failures, got #{failures}"
    end
  end

  describe "verify/2 — store put error (mark_hash_used)" do
    test "put failure surfaces as verification_failed", %{charge: charge} do
      # FailingPutStore: get returns :not_found (no dedup hit), put returns {:error, :store_failure}
      charge = %{
        charge
        | method_details: Map.put(charge.method_details, "store", FailingPutStore)
      }

      charge = bind_challenge(charge)
      stub_receipt(bound_receipt())

      payload = %{"type" => "hash", "hash" => @tx_hash}
      assert {:error, %Errors{} = error} = TempoTestHelpers.verify_nonced(payload, charge)
      assert error.type =~ "internal-payment-error"
      assert error.detail =~ "An internal payment error occurred."
    end
  end

  describe "verify/2 — atomic store unexpected error" do
    test "unexpected check_and_mark error surfaces as verification_failed", %{charge: charge} do
      charge = bind_challenge(charge)
      # FailingPutStore has check_and_mark returning {:error, :unexpected_store_error}
      charge = %{
        charge
        | method_details: Map.put(charge.method_details, "store", FailingPutStore)
      }

      calldata = bound_calldata()
      call = build_call(@token_address, calldata)
      tx_hex = build_tempo_tx(calls: [call], chain_id: 42_431)

      stub_broadcast_and_receipt(bound_receipt())

      payload = %{"type" => "transaction", "signature" => tx_hex}
      assert {:error, %Errors{} = error} = TempoTestHelpers.verify_nonced(payload, charge)
      assert error.type =~ "internal-payment-error"
      assert error.detail =~ "An internal payment error occurred."
    end
  end

  describe "validate_config! — store tuple edge cases" do
    test "rejects unsupported tuple store" do
      assert_raise ArgumentError, ~r/only supported for.*ConCacheStore/, fn ->
        Tempo.validate_config!(%{"rpc_url" => "https://example.com", "store" => {SomeOtherModule, []}})
      end
    end

    test "rejects a store missing the atomic check_and_mark/2" do
      # get/1 + put/2 only — no longer accepted; atomicity is required (GHSA-w8j7-7qc3-5f24).
      defmodule GetPutOnlyStore do
        @moduledoc false
        def get(_key), do: :not_found
        def put(_key, _value), do: :ok
      end

      assert_raise ArgumentError, ~r/check_and_mark/, fn ->
        Tempo.validate_config!(%{"rpc_url" => "https://example.com", "store" => GetPutOnlyStore})
      end
    end

    test "accepts store: false (explicit opt-out of dedup)" do
      assert :ok = Tempo.validate_config!(%{"rpc_url" => "https://example.com", "store" => false})
    end
  end

  describe "verify/2 — simulation unexpected response" do
    test "malformed RPC response without result or error keys", %{charge: charge} do
      charge = bind_challenge(charge)
      # Simulation only runs on async path (wait_for_confirmation: false)
      charge = %{
        charge
        | method_details: Map.put(charge.method_details, "wait_for_confirmation", false)
      }

      calldata = bound_calldata()
      call = build_call(@token_address, calldata)
      tx_hex = build_tempo_tx(calls: [call], chain_id: 42_431)

      # Stub eth_simulateV1 (simulation) to return a malformed response
      Req.Test.stub(Tempo, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        request = Jason.decode!(body)

        case request["method"] do
          # Asked before the send: the chain does not hold the transaction yet.
          "eth_getTransactionReceipt" ->
            Req.Test.json(conn, %{"jsonrpc" => "2.0", "result" => nil, "id" => 1})

          "eth_simulateV1" ->
            # Malformed: no "result" or "error" key
            Req.Test.json(conn, %{"jsonrpc" => "2.0", "unexpected" => "field", "id" => 1})

          _ ->
            Req.Test.json(conn, %{"jsonrpc" => "2.0", "result" => sent_receipt(request, bound_receipt()), "id" => 1})
        end
      end)

      payload = %{"type" => "transaction", "signature" => tx_hex}
      assert {:error, %Errors{} = error} = TempoTestHelpers.verify_nonced(payload, charge)
      assert error.type =~ "internal-payment-error"
      assert error.detail =~ "An internal payment error occurred."
    end
  end

  describe "verify/2 — missing required config" do
    test "missing rpc_url returns error" do
      {:ok, charge} =
        Charge.new(
          amount: "1000000",
          currency: @token_address,
          recipient: @recipient
        )

      # method_details without rpc_url
      charge = %{
        charge
        | method_details: %{
            "chain_id" => 42_431,
            "req_options" => [plug: {Req.Test, Tempo}]
          }
      }

      charge = bind_challenge(charge)
      stub_receipt(success_receipt())

      payload = %{"type" => "hash", "hash" => @tx_hash}
      assert {:error, %Errors{} = error} = TempoTestHelpers.verify_nonced(payload, charge)
      assert error.type =~ "verification-failed"
      assert error.detail =~ "rpc_url"
    end
  end

  # --- Test helpers ---

  # Stubs a successful JSON-RPC response wrapping the given receipt map.
  defp stub_receipt(receipt) do
    stub_receipt_response(%{"jsonrpc" => "2.0", "result" => receipt, "id" => 1})
  end

  defp stub_hash_transaction(receipt, transaction) do
    Req.Test.stub(Tempo, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)

      result =
        case Jason.decode!(body)["method"] do
          "eth_getTransactionReceipt" -> receipt
          "eth_getTransactionByHash" -> transaction
          _other -> nil
        end

      Req.Test.json(conn, %{"jsonrpc" => "2.0", "result" => result, "id" => 1})
    end)
  end

  defp stub_receipt_and_transaction_from(receipt, from) do
    Req.Test.stub(Tempo, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      request = Jason.decode!(body)

      result =
        case request["method"] do
          "eth_getTransactionReceipt" -> receipt
          "eth_getTransactionByHash" -> %{"from" => from, "hash" => @tx_hash, "calls" => [%{"to" => @token_address}]}
          _other -> nil
        end

      Req.Test.json(conn, %{"jsonrpc" => "2.0", "result" => result, "id" => request["id"]})
    end)
  end

  defp machine_token_swapper, do: MachineToken.settlement_sender(42_431)

  defp machine_token_token, do: MachineToken.token(42_431)

  defp machine_token_calls(amount, memo) do
    token = machine_token_token()
    swapper = machine_token_swapper()

    [
      build_call(token, approve_calldata(swapper, amount)),
      build_call(swapper, swap_to_calldata(token, amount, @token_address, @recipient, memo))
    ]
  end

  defp enable_machine_token(charge) do
    %{charge | method_details: Map.put(charge.method_details, "machine_token_enabled", true)}
  end

  # Stubs a raw JSON-RPC response body.
  defp stub_receipt_response(response_body) do
    Req.Test.stub(Tempo, fn conn ->
      Req.Test.json(conn, response_body)
    end)
  end

  # Builds a successful receipt with a matching Transfer log.
  # Override individual fields with opts.
  defp success_receipt(opts \\ []) do
    amount = Keyword.get(opts, :amount, 1_000_000)
    to = Keyword.get(opts, :to, @recipient)
    token = Keyword.get(opts, :token, @token_address)

    default_logs = [transfer_log(amount: amount, to: to, token: token)]
    logs = Keyword.get(opts, :logs, default_logs)

    %{
      "status" => "0x1",
      "transactionHash" => @tx_hash,
      "blockNumber" => "0x1a",
      # --- Coverage: store error paths and edge cases ---
      "blockHash" => "0x" <> String.duplicate("00", 32),
      "logs" => logs
    }
  end

  # Builds a reverted receipt (status 0x0).
  defp reverted_receipt do
    %{success_receipt() | "status" => "0x0"}
  end

  # Builds a raw ERC-20 Transfer log entry matching JSON-RPC format.
  defp transfer_log(opts) do
    amount = Keyword.get(opts, :amount, 1_000_000)
    from = Keyword.get(opts, :from, "0x" <> String.duplicate("00", 20))
    to = Keyword.get(opts, :to, @recipient)
    token = Keyword.get(opts, :token, @token_address)

    # ERC-20 Transfer: 3 topics [topic0, from_padded, to_padded] + value in data
    from_padded = "0x" <> String.pad_leading(strip_0x(from), 64, "0")
    to_padded = "0x" <> String.pad_leading(strip_0x(to), 64, "0")
    data = "0x" <> String.pad_leading(Integer.to_string(amount, 16), 64, "0")

    %{
      "address" => token,
      "topics" => [@transfer_topic, from_padded, to_padded],
      "data" => data,
      "blockNumber" => "0x1a",
      "transactionHash" => @tx_hash,
      "logIndex" => "0x0"
    }
  end

  # Builds a raw TIP-20 TransferWithMemo log entry matching real Moderato JSON-RPC format.
  # The memo is indexed, so it appears in topics[3]; data contains only the amount.
  defp transfer_with_memo_log(opts) do
    amount = Keyword.get(opts, :amount, 1_000_000)
    from = Keyword.get(opts, :from, "0x" <> String.duplicate("00", 20))
    to = Keyword.get(opts, :to, @recipient)
    token = Keyword.get(opts, :token, @token_address)
    memo = Keyword.get(opts, :memo, @test_memo)

    from_padded = "0x" <> String.pad_leading(strip_0x(from), 64, "0")
    to_padded = "0x" <> String.pad_leading(strip_0x(to), 64, "0")

    memo_topic = "0x" <> String.pad_leading(strip_0x(memo), 64, "0")
    amount_hex = String.pad_leading(Integer.to_string(amount, 16), 64, "0")
    data = "0x" <> amount_hex

    %{
      "address" => token,
      "topics" => [@transfer_with_memo_topic, from_padded, to_padded, memo_topic],
      "data" => data,
      "blockNumber" => "0x1a",
      "transactionHash" => @tx_hash,
      "logIndex" => "0x0"
    }
  end

  defp attribution_memo(realm, challenge_id) do
    tag = binary_part(Onchain.Hash.keccak("mpp"), 0, 4)
    server = binary_part(Onchain.Hash.keccak(realm), 0, 10)
    client = <<0::80>>
    nonce = binary_part(Onchain.Hash.keccak(challenge_id), 0, 7)

    "0x" <> Base.encode16(tag <> <<1>> <> server <> client <> nonce, case: :lower)
  end

  describe "validate_config!/1 — fee payer" do
    @fee_payer_key String.duplicate("ab", 32)
    @fee_payer_token "0x20C0000000000000000000000000000000000000"

    test "accepts valid fee payer config" do
      assert :ok =
               Tempo.validate_config!(%{
                 "rpc_url" => @rpc_url,
                 "fee_payer" => true,
                 "fee_payer_private_key" => @fee_payer_key,
                 "fee_token" => @fee_payer_token,
                 "store" => ConCacheStore
               })
    end

    test "requires an explicitly selected atomic sponsor store" do
      base = %{
        "rpc_url" => @rpc_url,
        "fee_payer" => true,
        "fee_payer_private_key" => @fee_payer_key,
        "fee_token" => @fee_payer_token
      }

      assert_raise ArgumentError, ~r/requires an explicit store/, fn ->
        Tempo.validate_config!(base)
      end

      assert_raise ArgumentError, ~r/requires an explicit store/, fn ->
        Tempo.validate_config!(Map.put(base, "store", false))
      end

      assert_raise ArgumentError, ~r/atomic store implementing update\/3/, fn ->
        Tempo.validate_config!(Map.put(base, "store", FailingPutStore))
      end
    end

    test "rejects invalid or inconsistent aggregate limits" do
      base = %{
        "rpc_url" => @rpc_url,
        "fee_payer" => true,
        "fee_payer_private_key" => @fee_payer_key,
        "fee_token" => @fee_payer_token,
        "store" => ConCacheStore
      }

      for value <- [14, 0, -1, "900"] do
        config = put_in(base["fee_payer_policy"], %{"max_validity_window_seconds" => value})

        assert_raise ArgumentError, ~r/max_validity_window_seconds must be an integer of at least 15/, fn ->
          Tempo.validate_config!(config)
        end
      end

      assert :ok = Tempo.validate_config!(put_in(base["fee_payer_policy"], %{"max_validity_window_seconds" => 15}))

      for value <- [0, -1, "100"] do
        config = put_in(base["fee_payer_policy"], %{"max_in_flight_reservations" => value})

        assert_raise ArgumentError, ~r/max_in_flight_reservations must be a positive integer/, fn ->
          Tempo.validate_config!(config)
        end
      end

      config =
        put_in(base["fee_payer_policy"], %{
          "max_total_fee" => 10,
          "max_in_flight_total_fee" => 9
        })

      assert_raise ArgumentError, ~r/max_in_flight_total_fee must be greater than or equal/, fn ->
        Tempo.validate_config!(config)
      end
    end

    test "requires the local sponsor identity to be derivable" do
      assert_raise ArgumentError, ~r/could not derive the local sponsor identity/, fn ->
        Tempo.validate_config!(%{
          "rpc_url" => @rpc_url,
          "fee_payer" => true,
          "fee_payer_private_key" => String.duplicate("00", 32),
          "fee_token" => @fee_payer_token,
          "store" => ConCacheStore
        })
      end
    end

    test "raises when fee_payer true but missing fee_payer_private_key" do
      assert_raise ArgumentError, ~r/fee_payer_private_key/, fn ->
        Tempo.validate_config!(%{
          "rpc_url" => @rpc_url,
          "fee_payer" => true,
          "fee_token" => @fee_payer_token
        })
      end
    end

    test "raises when fee_payer true but missing fee_token" do
      assert_raise ArgumentError, ~r/fee_token/, fn ->
        Tempo.validate_config!(%{
          "rpc_url" => @rpc_url,
          "fee_payer" => true,
          "fee_payer_private_key" => @fee_payer_key
        })
      end
    end

    test "raises on invalid fee_payer_private_key (wrong length)" do
      assert_raise ArgumentError, ~r/fee_payer_private_key/, fn ->
        Tempo.validate_config!(%{
          "rpc_url" => @rpc_url,
          "fee_payer" => true,
          "fee_payer_private_key" => "deadbeef",
          "fee_token" => @fee_payer_token
        })
      end
    end

    test "raises on invalid fee_token (wrong length)" do
      assert_raise ArgumentError, ~r/fee_token/, fn ->
        Tempo.validate_config!(%{
          "rpc_url" => @rpc_url,
          "fee_payer" => true,
          "fee_payer_private_key" => @fee_payer_key,
          "fee_token" => "0xdead"
        })
      end
    end

    test "skips fee payer validation when fee_payer is false" do
      assert :ok = Tempo.validate_config!(%{"rpc_url" => @rpc_url, "fee_payer" => false})
    end

    test "skips fee payer validation when fee_payer is absent" do
      assert :ok = Tempo.validate_config!(%{"rpc_url" => @rpc_url})
    end

    test "accepts a valid fee_payer_allowed_fee_tokens list" do
      assert :ok =
               Tempo.validate_config!(%{
                 "rpc_url" => @rpc_url,
                 "fee_payer" => true,
                 "fee_payer_private_key" => @fee_payer_key,
                 "fee_token" => @fee_payer_token,
                 "store" => ConCacheStore,
                 "fee_payer_allowed_fee_tokens" => [@fee_payer_token]
               })
    end

    test "raises when fee_payer_allowed_fee_tokens contains an invalid address" do
      assert_raise ArgumentError, ~r/fee_payer_allowed_fee_tokens must be a list of 20-byte hex addresses/, fn ->
        Tempo.validate_config!(%{
          "rpc_url" => @rpc_url,
          "fee_payer" => true,
          "fee_payer_private_key" => @fee_payer_key,
          "fee_token" => @fee_payer_token,
          "store" => ConCacheStore,
          "fee_payer_allowed_fee_tokens" => [@fee_payer_token, "0xdead", 123]
        })
      end
    end

    test "raises when fee_payer_allowed_fee_tokens contains a non-binary element" do
      assert_raise ArgumentError, ~r/fee_payer_allowed_fee_tokens must be a list of 20-byte hex addresses/, fn ->
        Tempo.validate_config!(%{
          "rpc_url" => @rpc_url,
          "fee_payer" => true,
          "fee_payer_private_key" => @fee_payer_key,
          "fee_token" => @fee_payer_token,
          "store" => ConCacheStore,
          "fee_payer_allowed_fee_tokens" => [123, @fee_payer_token]
        })
      end
    end

    test "raises when fee_payer_allowed_fee_tokens is not a list" do
      assert_raise ArgumentError, ~r/fee_payer_allowed_fee_tokens must be a list of hex addresses/, fn ->
        Tempo.validate_config!(%{
          "rpc_url" => @rpc_url,
          "fee_payer" => true,
          "fee_payer_private_key" => @fee_payer_key,
          "fee_token" => @fee_payer_token,
          "store" => ConCacheStore,
          "fee_payer_allowed_fee_tokens" => "not-a-list"
        })
      end
    end
  end

  describe "verify/2 — supportedModes" do
    setup %{charge: charge}, do: {:ok, charge: bind_challenge(charge)}

    @hash_unsupported "Hash credentials are not supported for this challenge."
    @tx_unsupported "Transaction credentials are not supported for this challenge."

    test "rejects a hash credential when supported_modes is pull-only before RPC", %{charge: charge} do
      charge = %{charge | method_details: Map.put(charge.method_details, "supported_modes", ["pull"])}

      assert {:error, %Errors{} = error} = TempoTestHelpers.verify_nonced(%{"type" => "hash", "hash" => @tx_hash}, charge)
      assert error.type =~ "verification-failed"
      assert error.detail == @hash_unsupported
    end

    test "rejects a hash credential when advertised supportedModes omits push", %{charge: charge} do
      charge = %{charge | method_details: Map.put(charge.method_details, "supportedModes", ["pull"])}

      assert {:error, %Errors{} = error} = TempoTestHelpers.verify_nonced(%{"type" => "hash", "hash" => @tx_hash}, charge)
      assert error.detail == @hash_unsupported
    end

    test "rejects a transaction credential when supported_modes is push-only before RPC", %{charge: charge} do
      charge = %{charge | method_details: Map.put(charge.method_details, "supported_modes", ["push"])}

      assert {:error, %Errors{} = error} =
               TempoTestHelpers.verify_nonced(%{"type" => "transaction", "signature" => "0x76"}, charge)

      assert error.type =~ "verification-failed"
      assert error.detail == @tx_unsupported
    end

    test "rejects hash and transaction credentials when supportedModes is empty", %{charge: charge} do
      charge = %{charge | method_details: Map.put(charge.method_details, "supportedModes", [])}

      assert {:error, %Errors{} = hash} = TempoTestHelpers.verify_nonced(%{"type" => "hash", "hash" => @tx_hash}, charge)
      assert hash.detail == @hash_unsupported

      assert {:error, %Errors{} = tx} =
               TempoTestHelpers.verify_nonced(%{"type" => "transaction", "signature" => "0x76"}, charge)

      assert tx.detail == @tx_unsupported
    end

    test "rejects a hash credential when supportedModes is not a list", %{charge: charge} do
      charge = %{charge | method_details: Map.put(charge.method_details, "supportedModes", "push")}

      assert {:error, %Errors{} = error} = TempoTestHelpers.verify_nonced(%{"type" => "hash", "hash" => @tx_hash}, charge)
      assert error.detail == @hash_unsupported
    end

    test "accepts a hash credential when supported_modes includes push", %{charge: charge} do
      stub_receipt(bound_receipt())
      charge = %{charge | method_details: Map.put(charge.method_details, "supported_modes", ["push"])}

      assert {:ok, %Receipt{}} = TempoTestHelpers.verify_nonced(%{"type" => "hash", "hash" => @tx_hash}, charge)
    end

    test "accepts a hash credential when supported_modes lists both modes", %{charge: charge} do
      stub_receipt(bound_receipt())
      charge = %{charge | method_details: Map.put(charge.method_details, "supported_modes", ["pull", "push"])}

      assert {:ok, %Receipt{}} = TempoTestHelpers.verify_nonced(%{"type" => "hash", "hash" => @tx_hash}, charge)
    end
  end

  describe "verify/2 — hash + fee_payer rejection" do
    setup %{charge: charge}, do: {:ok, charge: bind_challenge(charge)}

    test "rejects type=hash when fee_payer is true", %{charge: charge} do
      charge = %{charge | method_details: Map.put(charge.method_details, "fee_payer", true)}

      payload = %{"type" => "hash", "hash" => @tx_hash}
      assert {:error, %Errors{} = error} = TempoTestHelpers.verify_nonced(payload, charge)
      assert error.type =~ "invalid-payload"
      assert error.detail =~ "hash"
      assert error.detail =~ "feePayer"
    end

    test "allows type=hash when fee_payer is false", %{charge: charge} do
      stub_receipt(bound_receipt())
      charge = %{charge | method_details: Map.put(charge.method_details, "fee_payer", false)}

      payload = %{"type" => "hash", "hash" => @tx_hash}
      assert {:ok, %Receipt{}} = TempoTestHelpers.verify_nonced(payload, charge)
    end
  end

  describe "verify/2 — fee payer co-signing" do
    # Hardhat default test keys (testnet only, no security concern).
    @client_private_key "ac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80"
    @fee_payer_private_key "59c6995e998f97a5a0044966f0945389dc9e86dae88c7a8412f4603b6b78690d"
    @fee_token_address "0x20C0000000000000000000000000000000000000"

    setup %{charge: charge} do
      charge = %{
        charge
        | method_details:
            Map.merge(charge.method_details, %{
              "fee_payer" => true,
              "fee_payer_private_key" => @fee_payer_private_key,
              "fee_token" => @fee_token_address,
              "store" => start_sponsor_store()
            })
      }

      {:ok, charge: charge}
    end

    test "co-signs and broadcasts fee payer transaction", %{charge: charge} do
      # Build a real signed tx with fee payer placeholder using TempoTxBuilder
      {:ok, tx_hex} =
        TempoTxBuilder.build_fee_payer_transfer(
          private_key: @client_private_key,
          token: @token_address,
          recipient: @recipient,
          amount: 1_000_000,
          chain_id: 42_431,
          rpc_url: @rpc_url,
          # Pin gas so the builder skips eth_estimateGas — this test stubs RPC;
          # an omitted gas_limit would make a real network call.
          gas_limit: 1_000_000,
          nonce: 0,
          nonce_key: expiring_nonce_key_int(),
          valid_before: future_valid_before()
        )

      # Stub broadcast — server will co-sign then broadcast the modified tx
      test_pid = self()

      Req.Test.stub(Tempo, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        request = Jason.decode!(body)
        send(test_pid, {:rpc_call, request["method"], request["params"]})

        case request["method"] do
          # Asked before the send: the chain does not hold the transaction yet.
          "eth_getTransactionReceipt" ->
            Req.Test.json(conn, %{"jsonrpc" => "2.0", "result" => nil, "id" => 1})

          "eth_call" ->
            Req.Test.json(conn, eth_call_success_body())

          _ ->
            Req.Test.json(conn, %{"jsonrpc" => "2.0", "result" => sent_receipt(request, success_receipt()), "id" => 1})
        end
      end)

      payload = %{"type" => "transaction", "signature" => tx_hex}
      assert {:ok, %Receipt{} = receipt} = TempoTestHelpers.verify_nonced(payload, charge)
      assert receipt.method == "tempo"
      assert receipt.status == "success"

      # Verify the broadcast used a DIFFERENT hex than the original (co-signed version)
      assert_received {:rpc_call, "eth_sendRawTransactionSync", [broadcast_hex]}
      assert broadcast_hex != tx_hex
      assert String.starts_with?(broadcast_hex, "0x76")
      assert :not_found = sponsor_budget_state(charge, @fee_payer_private_key)
    end

    test "two encodings of the same sponsored tx reserve one slot before any RPC", %{charge: charge} do
      {:ok, canonical_hex} =
        TempoTxBuilder.build_fee_payer_transfer(
          private_key: @client_private_key,
          token: @token_address,
          recipient: @recipient,
          amount: 1_000_000,
          chain_id: 42_431,
          rpc_url: @rpc_url,
          gas_limit: 1_000_000,
          nonce: 0,
          nonce_key: expiring_nonce_key_int(),
          valid_before: future_valid_before()
        )

      raw_hex = to_raw_recovery_id(canonical_hex)
      refute String.downcase(raw_hex) == String.downcase(canonical_hex)

      test_pid = self()

      Req.Test.stub(Tempo, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        request = Jason.decode!(body)
        send(test_pid, {:rpc_call, request["method"], request["params"]})

        case request["method"] do
          # Asked before the send: the chain does not hold the transaction yet.
          "eth_getTransactionReceipt" ->
            Req.Test.json(conn, %{"jsonrpc" => "2.0", "result" => nil, "id" => 1})

          "eth_call" ->
            Req.Test.json(conn, eth_call_success_body())

          _ ->
            Req.Test.json(conn, %{"jsonrpc" => "2.0", "result" => sent_receipt(request, success_receipt()), "id" => 1})
        end
      end)

      assert {:ok, %Receipt{}} =
               TempoTestHelpers.verify_nonced(%{"type" => "transaction", "signature" => raw_hex}, charge)

      # Sender simulation before co-sign: no fee token, zero fees, no sponsor signature.
      assert_received {:rpc_call, "eth_call", [sender_call, "latest"]}
      refute Map.has_key?(sender_call, "feeToken")
      refute Map.has_key?(sender_call, "feePayerSignature")
      assert %{"maxFeePerGas" => "0x0", "maxPriorityFeePerGas" => "0x0", "gas" => "0xf4240"} = sender_call

      # Sponsored simulation after co-sign: the sponsor's signature and fee token.
      assert_received {:rpc_call, "eth_call", [sponsored_call, "latest"]}
      assert %{"feePayerSignature" => %{"r" => "0x" <> _, "s" => "0x" <> _, "yParity" => "0x" <> _}} = sponsored_call
      assert String.downcase(sponsored_call["feeToken"]) == String.downcase(@fee_token_address)

      assert_received {:rpc_call, "eth_sendRawTransactionSync", [broadcast_hex]}
      refute String.downcase(broadcast_hex) == String.downcase(raw_hex)
      assert String.starts_with?(broadcast_hex, "0x76")

      assert {:error, %Errors{} = error} =
               TempoTestHelpers.verify_nonced(%{"type" => "transaction", "signature" => canonical_hex}, charge)

      assert error.detail =~ "already used"
      refute_received {:rpc_call, "eth_call", _}
      refute_received {:rpc_call, "eth_sendRawTransactionSync", _}
    end

    test "rejects a reverting CO-SIGNED sponsored tx before the fee payer broadcasts", %{charge: charge} do
      # The actual gas-drain threat: the server co-signs as fee payer, so the SPONSOR
      # pays gas. Simulate the co-signed tx → it would revert (status 0x0) → reject
      # before broadcast, so the sponsor never commits gas for a doomed transaction.
      {:ok, tx_hex} =
        TempoTxBuilder.build_fee_payer_transfer(
          private_key: @client_private_key,
          token: @token_address,
          recipient: @recipient,
          amount: 1_000_000,
          chain_id: 42_431,
          rpc_url: @rpc_url,
          gas_limit: 1_000_000,
          nonce: 0,
          nonce_key: expiring_nonce_key_int(),
          valid_before: future_valid_before()
        )

      test_pid = self()

      Req.Test.stub(Tempo, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        request = Jason.decode!(body)
        send(test_pid, {:rpc_call, request["method"]})

        case request["method"] do
          # Asked before the send: the chain does not hold the transaction yet.
          "eth_getTransactionReceipt" ->
            Req.Test.json(conn, %{"jsonrpc" => "2.0", "result" => nil, "id" => 1})

          "eth_call" ->
            # The transaction would revert on-chain → JSON-RPC code 3.
            Req.Test.json(conn, %{
              "jsonrpc" => "2.0",
              "error" => %{"code" => 3, "message" => "execution reverted"},
              "id" => 1
            })

          _ ->
            Req.Test.json(conn, %{"jsonrpc" => "2.0", "result" => nil, "id" => 1})
        end
      end)

      payload = %{"type" => "transaction", "signature" => tx_hex}
      assert {:error, %Errors{} = error} = TempoTestHelpers.verify_nonced(payload, charge)
      assert error.type =~ "verification-failed"
      assert error.detail =~ "Pre-broadcast simulation rejected"

      # The co-signed tx was simulated, but the sponsor NEVER broadcast it.
      assert_received {:rpc_call, "eth_call"}
      refute_received {:rpc_call, "eth_sendRawTransactionSync"}
      refute_received {:rpc_call, "eth_sendRawTransaction"}
      assert :not_found = sponsor_budget_state(charge, @fee_payer_private_key)
    end

    # Answers the sender simulation (no feePayerSignature) and the sponsored
    # simulation (with one) separately; any other method returns a receipt.
    defp stub_sponsored_simulations(test_pid, sender_response, sponsored_response) do
      Req.Test.stub(Tempo, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        request = Jason.decode!(body)
        send(test_pid, {:rpc_call, request["method"], request["params"]})

        case {request["method"], request["params"]} do
          {"eth_call", [%{"feePayerSignature" => _}, _]} -> sponsored_response.(conn)
          {"eth_call", _} -> sender_response.(conn)
          {"eth_getTransactionReceipt", _} -> Req.Test.json(conn, %{"jsonrpc" => "2.0", "result" => nil, "id" => 1})
          _ -> Req.Test.json(conn, %{"jsonrpc" => "2.0", "result" => sent_receipt(request, success_receipt()), "id" => 1})
        end
      end)
    end

    defp rpc_error(code, message),
      do: &Req.Test.json(&1, %{"jsonrpc" => "2.0", "error" => %{"code" => code, "message" => message}, "id" => 1})

    defp eth_call_ok, do: &Req.Test.json(&1, eth_call_success_body())

    test "rejects an under-gassed sponsored tx in the sender simulation before co-sign", %{charge: charge} do
      {:ok, tx_hex} = build_sponsored_client_tx(nonce: 0)
      out_of_gas = rpc_error(-32_003, "out of gas: gas exhausted during precompiled contract execution: 45000")
      stub_sponsored_simulations(self(), out_of_gas, eth_call_ok())

      assert {:error, %Errors{} = error} =
               TempoTestHelpers.verify_nonced(%{"type" => "transaction", "signature" => tx_hex}, charge)

      assert error.type =~ "verification-failed"
      assert error.detail =~ "Pre-broadcast simulation rejected"

      assert_received {:rpc_call, "eth_call", [%{"gas" => "0xf4240"} = sender_call, "latest"]}
      refute Map.has_key?(sender_call, "feePayerSignature")
      refute_received {:rpc_call, "eth_call", _}
      refute_received {:rpc_call, "eth_sendRawTransactionSync", _}
      assert :not_found = sponsor_budget_state(charge, @fee_payer_private_key)
    end

    test "rejects a sponsor fee-balance shortfall as a verification failure, not a server error", %{charge: charge} do
      {:ok, tx_hex} = build_sponsored_client_tx(nonce: 0)
      shortfall = rpc_error(-32_003, "insufficient fee token balance: required 8929, but only have 0")
      stub_sponsored_simulations(self(), eth_call_ok(), shortfall)

      assert {:error, %Errors{} = error} =
               TempoTestHelpers.verify_nonced(%{"type" => "transaction", "signature" => tx_hex}, charge)

      assert error.type =~ "verification-failed"
      assert error.detail =~ "Pre-broadcast simulation rejected"
      refute_received {:rpc_call, "eth_sendRawTransactionSync", _}
      assert :not_found = sponsor_budget_state(charge, @fee_payer_private_key)
    end

    test "tolerates a gas-limit-only failure of the sponsored simulation after the sender simulation passed", %{
      charge: charge
    } do
      {:ok, tx_hex} = build_sponsored_client_tx(nonce: 0)
      out_of_gas = rpc_error(-32_003, "out of gas: gas exhausted during precompiled contract execution: 1000000")
      stub_sponsored_simulations(self(), eth_call_ok(), out_of_gas)

      assert {:ok, %Receipt{}} = TempoTestHelpers.verify_nonced(%{"type" => "transaction", "signature" => tx_hex}, charge)
      assert_received {:rpc_call, "eth_sendRawTransactionSync", _}
    end

    test "rejects a sponsored simulation revert whose reason mentions gas", %{charge: charge} do
      {:ok, tx_hex} = build_sponsored_client_tx(nonce: 0)
      stub_sponsored_simulations(self(), eth_call_ok(), rpc_error(3, "out of gas"))

      assert {:error, %Errors{} = error} =
               TempoTestHelpers.verify_nonced(%{"type" => "transaction", "signature" => tx_hex}, charge)

      assert error.type =~ "verification-failed"
      refute_received {:rpc_call, "eth_sendRawTransactionSync", _}
    end

    test "fails closed with an internal error when a sponsored simulation cannot run", %{charge: charge} do
      {:ok, tx_hex} = build_sponsored_client_tx(nonce: 0)
      stub_sponsored_simulations(self(), eth_call_ok(), &Req.Test.transport_error(&1, :econnrefused))

      assert {:error, %Errors{detail: "An internal payment error occurred."}} =
               TempoTestHelpers.verify_nonced(%{"type" => "transaction", "signature" => tx_hex}, charge)

      refute_received {:rpc_call, "eth_sendRawTransactionSync", _}
      assert :not_found = sponsor_budget_state(charge, @fee_payer_private_key)
    end

    test "rejects transaction without fee_payer_signature placeholder", %{charge: charge} do
      # Build a normal tx (no fee payer placeholder) with otherwise-valid gas
      # economics, so the placeholder check is what rejects it.
      calldata = transfer_calldata(@recipient, 1_000_000)
      call = build_call(@token_address, calldata)

      tx_hex =
        build_tempo_tx(
          calls: [call],
          chain_id: 42_431,
          fee_payer: false,
          gas_limit: 51_299,
          max_fee_per_gas: 1_000_000_000,
          max_priority_fee_per_gas: 1_000_000_000,
          nonce_key: expiring_nonce_key(),
          valid_before: future_valid_before()
        )

      payload = %{"type" => "transaction", "signature" => tx_hex}
      assert {:error, %Errors{} = error} = TempoTestHelpers.verify_nonced(payload, charge)
      assert error.type =~ "verification-failed"
      assert error.detail =~ "placeholder"
      assert :not_found = sponsor_budget_state(charge, @fee_payer_private_key)
    end

    test "rejects transaction with non-empty fee_token", %{charge: charge} do
      # Build a tx with fee_payer placeholder but with fee_token set
      # (client shouldn't set fee_token when requesting fee sponsorship)
      calldata = transfer_calldata(@recipient, 1_000_000)
      call_rlp = build_call(@token_address, calldata)

      tx_hex =
        build_tempo_tx(
          calls: [call_rlp],
          chain_id: 42_431,
          fee_payer: true,
          fee_token: decode_address(@token_address),
          gas_limit: 51_299,
          max_fee_per_gas: 1_000_000_000,
          nonce_key: expiring_nonce_key(),
          valid_before: future_valid_before()
        )

      payload = %{"type" => "transaction", "signature" => tx_hex}
      assert {:error, %Errors{} = error} = TempoTestHelpers.verify_nonced(payload, charge)
      assert error.type =~ "verification-failed"
      assert error.detail =~ "fee_token"
      assert :not_found = sponsor_budget_state(charge, @fee_payer_private_key)
    end

    test "keeps the sponsor reservation pending on the sent hash when the broadcast response is lost", %{
      charge: charge
    } do
      {:ok, tx_hex} = build_sponsored_client_tx(nonce: 7)

      Req.Test.stub(Tempo, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)

        case Jason.decode!(body)["method"] do
          "eth_call" -> Req.Test.json(conn, eth_call_success_body())
          "eth_sendRawTransactionSync" -> Req.Test.transport_error(conn, :timeout)
          "eth_getTransactionReceipt" -> Req.Test.json(conn, %{"jsonrpc" => "2.0", "result" => nil, "id" => 1})
        end
      end)

      payload = %{"type" => "transaction", "signature" => tx_hex}

      assert {:error, %Errors{detail: "Broadcast outcome is unknown" <> _}} =
               TempoTestHelpers.verify_nonced(payload, charge)

      assert {:ok, state} = sponsor_budget_state(charge, @fee_payer_private_key)
      assert [%{phase: :pending, tx_hash: "0x" <> _sent_hash}] = Map.values(state.reservations)
    end

    test "releases on a terminal receipt before payment-domain validation", %{charge: charge} do
      {:ok, tx_hex} = build_sponsored_client_tx(nonce: 8)
      stub_broadcast_and_receipt(reverted_receipt())

      payload = %{"type" => "transaction", "signature" => tx_hex}
      assert {:error, %Errors{} = error} = TempoTestHelpers.verify_nonced(payload, charge)
      assert error.detail =~ "reverted"
      assert :not_found = sponsor_budget_state(charge, @fee_payer_private_key)
    end

    test "rejects a sponsored transaction under the remaining-validity floor before co-sign", %{charge: charge} do
      {:ok, tx_hex} = build_sponsored_client_tx(nonce: 11, valid_before: FeePayerPolicy.ceil_now() + 5)
      test_pid = self()

      Req.Test.stub(Tempo, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        send(test_pid, {:rpc_call, Jason.decode!(body)["method"]})
        Req.Test.json(conn, %{"jsonrpc" => "2.0", "result" => nil, "id" => 1})
      end)

      payload = %{"type" => "transaction", "signature" => tx_hex}
      assert {:error, %Errors{} = error} = TempoTestHelpers.verify_nonced(payload, charge)
      assert error.type =~ "verification-failed"
      assert error.detail =~ "needs at least 15s of remaining validity"
      assert :not_found = sponsor_budget_state(charge, @fee_payer_private_key)
      refute_received {:rpc_call, _method}
    end

    test "re-checks remaining validity before broadcast and releases budget and dedup claim", %{charge: charge} do
      valid_before = FeePayerPolicy.ceil_now() + 600
      {clock, set_clock} = fake_clock()
      charge = put_in(charge.method_details["clock"], clock)
      {:ok, tx_hex} = build_sponsored_client_tx(nonce: 12, valid_before: valid_before)
      {ConCacheStore, store_opts} = charge.method_details["store"]
      dedup_key = "mpp:charge:" <> keccak256_hex(tx_hex)
      test_pid = self()

      Req.Test.stub(Tempo, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        method = Jason.decode!(body)["method"]
        send(test_pid, {:rpc_call, method})

        case method do
          "eth_call" ->
            send(test_pid, {:held_during_simulate, sponsor_budget_state(charge, @fee_payer_private_key)})
            # Simulation outlasts the margin, leaving less than the floor.
            set_clock.((valid_before - 14) * 1000)
            Req.Test.json(conn, eth_call_success_body())

          _ ->
            Req.Test.json(conn, %{"jsonrpc" => "2.0", "result" => nil, "id" => 1})
        end
      end)

      payload = %{"type" => "transaction", "signature" => tx_hex}
      assert {:error, %Errors{} = error} = TempoTestHelpers.verify_nonced(payload, charge)
      assert error.type =~ "verification-failed"
      assert error.detail =~ "needs at least 15s of remaining validity"

      assert_received {:held_during_simulate, {:ok, %{reservations: held}}}
      assert map_size(held) == 1
      assert_received {:rpc_call, "eth_call"}
      refute_received {:rpc_call, "eth_sendRawTransactionSync"}
      refute_received {:rpc_call, "eth_sendRawTransaction"}
      assert :not_found = sponsor_budget_state(charge, @fee_payer_private_key)
      assert :not_found = ConCacheStore.get(dedup_key, store_opts)
    end

    test "re-checks remaining validity at the send boundary after a slow budget transition", %{charge: charge} do
      for {wait?, nonce} <- [{true, 21}, {false, 22}] do
        valid_before = FeePayerPolicy.ceil_now() + 600
        {clock, set_clock} = fake_clock()
        {:ok, tx_hex} = build_sponsored_client_tx(nonce: nonce, valid_before: valid_before)
        test_pid = self()

        # Update 1 reserves the sponsor budget, update 2 moves it to :broadcasting.
        :ok =
          SponsorLifecycleStore.configure(999, %{
            {:update, 2} => margin_hook(set_clock, valid_before, lifecycle_budget_key())
          })

        charge =
          charge
          |> put_in([Access.key(:method_details), "store"], SponsorLifecycleStore)
          |> put_in([Access.key(:method_details), "clock"], clock)
          |> put_in([Access.key(:method_details), "wait_for_confirmation"], wait?)

        stub_recording_simulation(test_pid)

        payload = %{"type" => "transaction", "signature" => tx_hex}
        assert {:error, %Errors{} = error} = TempoTestHelpers.verify_nonced(payload, charge)
        assert error.type =~ "verification-failed"
        assert error.detail =~ "needs at least 15s of remaining validity"

        assert_received {:rpc_call, "eth_call"}
        refute_received {:rpc_call, "eth_sendRawTransactionSync"}
        refute_received {:rpc_call, "eth_sendRawTransaction"}
        assert_received {:held_budget, {:ok, %{reservations: held}}} when map_size(held) == 1
        assert :not_found = SponsorLifecycleStore.get(lifecycle_budget_key())
        assert :not_found = SponsorLifecycleStore.get("mpp:charge:" <> keccak256_hex(tx_hex))
      end
    end

    test "re-checks remaining validity before co-sign after a slow dedup claim", %{charge: charge} do
      valid_before = FeePayerPolicy.ceil_now() + 600
      {clock, set_clock} = fake_clock()
      {:ok, tx_hex} = build_sponsored_client_tx(nonce: 23, valid_before: valid_before)
      test_pid = self()

      :ok =
        SponsorLifecycleStore.configure(999, %{
          check_and_mark: margin_hook(set_clock, valid_before, lifecycle_budget_key())
        })

      charge =
        charge
        |> put_in([Access.key(:method_details), "store"], SponsorLifecycleStore)
        |> put_in([Access.key(:method_details), "clock"], clock)

      stub_recording_simulation(test_pid)

      payload = %{"type" => "transaction", "signature" => tx_hex}
      assert {:error, %Errors{} = error} = TempoTestHelpers.verify_nonced(payload, charge)
      assert error.type =~ "verification-failed"
      assert error.detail =~ "needs at least 15s of remaining validity"

      refute_received {:rpc_call, _method}
      assert_received {:held_budget, {:ok, %{reservations: held}}} when map_size(held) == 1
      assert :not_found = SponsorLifecycleStore.get(lifecycle_budget_key())
      assert :not_found = SponsorLifecycleStore.get("mpp:charge:" <> keccak256_hex(tx_hex))
    end

    test "sponsorship without challenge context accepts only unattributed calls and receipts", %{charge: charge} do
      charge = update_in(charge.method_details, &Map.merge(&1, %{"challenge_id" => nil, "realm" => nil}))
      {tagged, _key} = bound_transaction_payload(fee_payer: true)
      assert {:error, %Errors{detail: "Payment memo is not bound to this challenge"}} = Tempo.verify(tagged, charge)

      {plain, _key} = plain_transaction_payload(fee_payer: true)
      stub_broadcast_and_receipt(bound_receipt())
      assert {:error, %Errors{detail: "No matching Transfer event found in transaction"}} = Tempo.verify(plain, charge)

      stub_broadcast_and_receipt(success_receipt())
      assert {:ok, %Receipt{}} = Tempo.verify(plain, charge)
    end

    test "a sponsored duplicate receipt requires challenge context", %{charge: charge} do
      {:ok, tx_hex} = build_sponsored_client_tx(nonce: 11)
      payload = %{"type" => "transaction", "signature" => tx_hex}
      stub_send_outcome(fn conn, _method -> Req.Test.json(conn, already_known_body()) end, fn -> bound_receipt() end)

      assert {:error, %Errors{detail: "Payment memo is not bound to this challenge"}} = Tempo.verify(payload, charge)
    end

    test "a sponsored duplicate requires a bound receipt unless this challenge owns the earlier send", %{charge: charge} do
      charge = charge |> bind_challenge() |> put_in([Access.key(:method_details), "wait_for_confirmation"], false)
      {:ok, tx_hex} = build_sponsored_client_tx(nonce: 11)
      payload = %{"type" => "transaction", "signature" => tx_hex}
      duplicate = fn conn, "eth_sendRawTransaction" -> Req.Test.json(conn, already_known_body()) end
      stub_send_outcome(duplicate, fn -> success_receipt() end)

      assert {:error, %Errors{detail: "No matching Transfer event found in transaction"}} =
               TempoTestHelpers.verify_nonced(payload, charge)

      stub_send_outcome(fn conn, "eth_sendRawTransaction" -> Req.Test.transport_error(conn, :timeout) end, fn -> nil end)

      assert {:error, %Errors{detail: "Broadcast outcome is unknown" <> _}} =
               TempoTestHelpers.verify_nonced(payload, charge)

      stub_send_outcome(duplicate, fn -> success_receipt() end)
      assert {:ok, %Receipt{}} = TempoTestHelpers.verify_nonced(payload, charge)
      assert sponsor_budget_state(charge, @fee_payer_private_key) in [:not_found, {:ok, %{reservations: %{}}}]
    end

    test "retains async sponsorship and rejects the next request with retry timing", %{charge: charge} do
      limit = 25_000_000_000_000_000

      charge = %{
        charge
        | method_details:
            Map.merge(charge.method_details, %{
              "wait_for_confirmation" => false,
              "fee_payer_policy" => %{
                "max_total_fee" => limit,
                "max_in_flight_total_fee" => limit,
                "max_in_flight_reservations" => 1
              }
            })
      }

      {:ok, first_tx} = build_sponsored_client_tx(nonce: 9)
      stub_optimistic_flow()

      assert {:ok, %Receipt{reference: reference}} =
               TempoTestHelpers.verify_nonced(%{"type" => "transaction", "signature" => first_tx}, charge)

      assert {:ok, state} = sponsor_budget_state(charge, @fee_payer_private_key)
      assert [%{phase: :pending, tx_hash: ^reference}] = Map.values(state.reservations)

      {:ok, second_tx} = build_sponsored_client_tx(nonce: 10)

      charge = %{
        charge
        | method_details: Map.put(charge.method_details, "sponsor_budget_reconcile", true)
      }

      Req.Test.stub(Tempo, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)

        case Jason.decode!(body)["method"] do
          "eth_getTransactionReceipt" ->
            Req.Test.json(conn, %{"jsonrpc" => "2.0", "result" => nil, "id" => 1})

          other ->
            flunk("Unexpected RPC method while reconciling sponsor capacity: #{other}")
        end
      end)

      assert {:error, %Errors{} = error} =
               TempoTestHelpers.verify_nonced(%{"type" => "transaction", "signature" => second_tx}, charge)

      assert error.type == "https://zenhive.github.io/mpp/problems/sponsor-capacity-exhausted"
      assert error.retry_after > 0
      refute error.detail =~ "25000000000000000"
    end

    test "enforces fail-closed accounting before broadcast and retains ownership afterward", %{charge: charge} do
      {:ok, reserve_failure_tx} = build_sponsored_client_tx(nonce: 11)
      :ok = SponsorLifecycleStore.configure(1)
      reserve_failure_charge = put_in(charge.method_details["store"], SponsorLifecycleStore)

      assert {:error, %Errors{} = reserve_error} =
               TempoTestHelpers.verify_nonced(
                 %{"type" => "transaction", "signature" => reserve_failure_tx},
                 reserve_failure_charge
               )

      assert reserve_error.detail == "An internal payment error occurred."

      {:ok, store_failure_tx} = build_sponsored_client_tx(nonce: 12)
      missing_store_charge = put_in(charge.method_details["store"], false)

      assert {:error, %Errors{} = store_error} =
               TempoTestHelpers.verify_nonced(
                 %{"type" => "transaction", "signature" => store_failure_tx},
                 missing_store_charge
               )

      assert store_error.detail == "An internal payment error occurred."

      {:ok, transition_failure_tx} = build_sponsored_client_tx(nonce: 13)
      :ok = SponsorLifecycleStore.configure(2)
      transition_failure_charge = put_in(charge.method_details["store"], SponsorLifecycleStore)
      stub_broadcast_and_receipt(success_receipt())

      assert {:error, %Errors{} = transition_error} =
               TempoTestHelpers.verify_nonced(
                 %{"type" => "transaction", "signature" => transition_failure_tx},
                 transition_failure_charge
               )

      assert transition_error.detail == "An internal payment error occurred."

      {:ok, release_failure_tx} = build_sponsored_client_tx(nonce: 14)
      :ok = SponsorLifecycleStore.configure(3)
      release_failure_charge = put_in(charge.method_details["store"], SponsorLifecycleStore)
      stub_broadcast_and_receipt(success_receipt())

      assert {:ok, %Receipt{}} =
               TempoTestHelpers.verify_nonced(
                 %{"type" => "transaction", "signature" => release_failure_tx},
                 release_failure_charge
               )

      {:ok, pending_failure_tx} = build_sponsored_client_tx(nonce: 15)
      :ok = SponsorLifecycleStore.configure(3)

      pending_failure_charge =
        charge
        |> put_in([Access.key(:method_details), "store"], SponsorLifecycleStore)
        |> put_in([Access.key(:method_details), "wait_for_confirmation"], false)

      stub_optimistic_flow()

      assert {:ok, %Receipt{}} =
               TempoTestHelpers.verify_nonced(
                 %{"type" => "transaction", "signature" => pending_failure_tx},
                 pending_failure_charge
               )
    end

    test "passes through when fee_payer is false (no co-signing)", %{charge: charge} do
      # Disable fee_payer
      charge = charge |> bind_challenge() |> put_in([Access.key(:method_details), "fee_payer"], false)

      calldata = bound_calldata()
      call = build_call(@token_address, calldata)
      tx_hex = build_tempo_tx(calls: [call], chain_id: 42_431)

      stub_broadcast_and_receipt(bound_receipt())

      payload = %{"type" => "transaction", "signature" => tx_hex}
      assert {:ok, %Receipt{}} = TempoTestHelpers.verify_nonced(payload, charge)
    end
  end

  describe "verify/2 — fee payer gas economics (gas-draining defense)" do
    @fee_payer_private_key_econ "59c6995e998f97a5a0044966f0945389dc9e86dae88c7a8412f4603b6b78690d"
    @fee_token_address_econ "0x20C0000000000000000000000000000000000000"

    setup %{charge: charge} do
      charge = %{
        charge
        | method_details:
            Map.merge(charge.method_details, %{
              "fee_payer" => true,
              "fee_payer_private_key" => @fee_payer_private_key_econ,
              "fee_token" => @fee_token_address_econ,
              "store" => start_sponsor_store()
            })
      }

      {:ok, charge: charge}
    end

    # Builds a fee-payer tx carrying a valid payment call (so find_payment_call
    # passes) plus attacker-chosen gas economics. No RPC stubs — economics
    # validation must reject before any broadcast.
    defp econ_tx(opts) do
      call = build_call(@token_address, transfer_calldata(@recipient, 1_000_000))
      build_tempo_tx([calls: [call], chain_id: 42_431, fee_payer: true] ++ opts)
    end

    test "rejects inflated max_fee_per_gas (GHSA-vv77-66rf-pm86)", %{charge: charge} do
      # 1 ETH/gas — would drain the sponsor's wallet.
      tx_hex = econ_tx(max_fee_per_gas: 1_000_000_000_000_000_000, gas_limit: 21_000)

      payload = %{"type" => "transaction", "signature" => tx_hex}
      assert {:error, %Errors{} = error} = TempoTestHelpers.verify_nonced(payload, charge)
      assert error.type =~ "verification-failed"
      assert error.detail =~ "max_fee_per_gas"
    end

    test "rejects a total fee budget over the cap", %{charge: charge} do
      # Each field in range, product over the 0.05 ETH cap.
      tx_hex =
        econ_tx(
          gas_limit: 2_000_000,
          max_fee_per_gas: 100_000_000_000,
          max_priority_fee_per_gas: 50_000_000_000
        )

      payload = %{"type" => "transaction", "signature" => tx_hex}
      assert {:error, %Errors{} = error} = TempoTestHelpers.verify_nonced(payload, charge)
      assert error.detail =~ "total fee budget"
    end

    test "rejects a padded access list (GHSA-qpxh-ff8m-c62v)", %{charge: charge} do
      access_list = for _ <- 1..137, do: [<<0::160>>, []]
      tx_hex = econ_tx(access_list: access_list)

      payload = %{"type" => "transaction", "signature" => tx_hex}
      assert {:error, %Errors{} = error} = TempoTestHelpers.verify_nonced(payload, charge)
      assert error.detail =~ "access list"
    end

    # Records every RPC the method attempts so the tests below can prove the
    # envelope-field policy rejects before any node traffic (no simulate, no
    # broadcast, no hosted fill).
    defp record_rpc_calls do
      test_pid = self()

      Req.Test.stub(Tempo, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        request = Jason.decode!(body)
        send(test_pid, {:rpc_call, request["method"]})
        Req.Test.json(conn, %{"jsonrpc" => "2.0", "result" => nil, "id" => request["id"]})
      end)
    end

    # Wire-encoded authorization-list entries, taken from a tx that onchain_tempo
    # serialized, so the signed envelope carries entries its decoder accepts.
    defp verified_key_authorization do
      {_serialized, authorization, _rpc} =
        SubscriptionHelpers.signed_authorization(SubscriptionHelpers.subscription())

      authorization.field
    end

    test "rejects a transaction with a non-empty authorization list before any RPC call", %{charge: charge} do
      record_rpc_calls()
      tx_hex = econ_tx(authorization_list: authorization_list_field(7))

      payload = %{"type" => "transaction", "signature" => tx_hex}
      assert {:error, %Errors{} = error} = TempoTestHelpers.verify_nonced(payload, charge)
      assert error.type =~ "verification-failed"
      assert error.detail =~ "authorization list"
      refute_received {:rpc_call, _method}
    end

    test "rejects a transaction with a single authorization-list entry", %{charge: charge} do
      record_rpc_calls()
      tx_hex = econ_tx(authorization_list: authorization_list_field(1))

      payload = %{"type" => "transaction", "signature" => tx_hex}
      assert {:error, %Errors{} = error} = TempoTestHelpers.verify_nonced(payload, charge)
      assert error.detail =~ "authorization list (1 entries)"
      refute_received {:rpc_call, _method}
    end

    test "rejects a transaction carrying a key authorization before any RPC call", %{charge: charge} do
      record_rpc_calls()
      tx_hex = econ_tx(key_authorization: verified_key_authorization())

      payload = %{"type" => "transaction", "signature" => tx_hex}
      assert {:error, %Errors{} = error} = TempoTestHelpers.verify_nonced(payload, charge)
      assert error.type =~ "verification-failed"
      assert error.detail =~ "must not carry a key authorization"
      refute_received {:rpc_call, _method}
    end

    test "hosted fee payer never fills a transaction carrying an authorization list or key authorization", %{
      charge: charge
    } do
      charge = %{
        charge
        | method_details:
            charge.method_details
            |> Map.drop(["fee_payer", "fee_payer_private_key"])
            |> Map.merge(%{"fee_payer_url" => "https://sponsor.moderato.tempo.xyz", "sponsor_budget_id" => "hosted"})
      }

      record_rpc_calls()

      for {opts, expected_detail} <- [
            {[authorization_list: authorization_list_field(3)], "must not declare an authorization list"},
            {[key_authorization: verified_key_authorization()], "must not carry a key authorization"}
          ] do
        payload = %{"type" => "transaction", "signature" => econ_tx(opts)}
        assert {:error, %Errors{} = error} = TempoTestHelpers.verify_nonced(payload, charge)
        assert error.type =~ "verification-failed"
        assert error.detail =~ expected_detail
      end

      refute_received {:rpc_call, "eth_fillTransaction"}
      refute_received {:rpc_call, _method}
    end

    test "honors a fee_payer_policy override", %{charge: charge} do
      charge = %{
        charge
        | method_details: Map.put(charge.method_details, "fee_payer_policy", %{"max_fee_per_gas" => 1})
      }

      # 2 Gwei now exceeds the lowered 1-wei ceiling.
      tx_hex = econ_tx(max_fee_per_gas: 2_000_000_000, max_priority_fee_per_gas: 1, gas_limit: 21_000)

      payload = %{"type" => "transaction", "signature" => tx_hex}
      assert {:error, %Errors{} = error} = TempoTestHelpers.verify_nonced(payload, charge)
      assert error.detail =~ "max_fee_per_gas"
    end
  end

  describe "verify/2 — fee payer call scope validation" do
    @fee_payer_private_key_scope "59c6995e998f97a5a0044966f0945389dc9e86dae88c7a8412f4603b6b78690d"
    @fee_token_address_scope "0x20C0000000000000000000000000000000000000"

    setup %{charge: charge} do
      charge = %{
        charge
        | method_details:
            Map.merge(charge.method_details, %{
              "fee_payer" => true,
              "fee_payer_private_key" => @fee_payer_private_key_scope,
              "fee_token" => @fee_token_address_scope,
              "store" => start_sponsor_store()
            })
      }

      {:ok, charge: charge}
    end

    test "rejects rogue extra call in fee-payer transaction", %{charge: charge} do
      # transfer + rogue transfer = 2 calls, doesn't match any callScope
      calldata = transfer_calldata(@recipient, 1_000_000)
      rogue_calldata = transfer_calldata(@recipient, 999)
      call1 = build_call(@token_address, calldata)
      call2 = build_call(@token_address, rogue_calldata)
      tx_hex = build_tempo_tx(calls: [call1, call2], chain_id: 42_431, fee_payer: true)

      # No RPC stubs needed — validation fires before broadcast
      payload = %{"type" => "transaction", "signature" => tx_hex}
      assert {:error, %Errors{} = error} = TempoTestHelpers.verify_nonced(payload, charge)
      assert error.detail =~ "disallowed call pattern"
    end

    test "rejects valid transfer + rogue unknown selector in fee-payer transaction", %{charge: charge} do
      # Valid transfer (so find_payment_call passes) + unknown rogue call
      valid_call = build_call(@token_address, transfer_calldata(@recipient, 1_000_000))
      unknown = <<0xDE, 0xAD, 0xBE, 0xEF>> <> :binary.copy(<<0>>, 64)
      rogue_call = build_call(@token_address, unknown)
      tx_hex = build_tempo_tx(calls: [valid_call, rogue_call], chain_id: 42_431, fee_payer: true)

      payload = %{"type" => "transaction", "signature" => tx_hex}
      assert {:error, %Errors{} = error} = TempoTestHelpers.verify_nonced(payload, charge)
      assert error.detail =~ "disallowed call pattern"
    end

    test "passes through when fee_payer is false (no scope validation)", %{charge: charge} do
      # Disable fee_payer — rogue calls should not be rejected
      charge = charge |> bind_challenge() |> put_in([Access.key(:method_details), "fee_payer"], false)

      # Two transfers would fail scope validation, but fee_payer is false
      calldata = bound_calldata()
      call1 = build_call(@token_address, calldata)
      call2 = build_call(@token_address, calldata)
      tx_hex = build_tempo_tx(calls: [call1, call2], chain_id: 42_431)

      stub_broadcast_and_receipt(bound_receipt())

      payload = %{"type" => "transaction", "signature" => tx_hex}
      assert {:ok, %Receipt{}} = TempoTestHelpers.verify_nonced(payload, charge)
    end

    test "binds the approve/swap prefix to the payment", %{charge: charge} do
      dex = dex_address()
      other_token = "0x20C0000000000000000000000000000000000001"
      transfer_call = build_call(@token_address, transfer_calldata(@recipient, 1_000_000))

      Req.Test.stub(Tempo, fn _conn -> flunk("RPC called for an unbound swap prefix") end)

      cases = [
        {other_token, 1_000_000, {@token_address, @token_address, 1_000_000, 1_000_000}, "approve target"},
        {@token_address, 9_999_999, {@token_address, @token_address, 1_000_000, 1_000_000}, "approve amount"},
        {@token_address, 1_000_000, {@token_address, other_token, 1_000_000, 1_000_000}, "output token"},
        {@token_address, 1_000_000, {@token_address, @token_address, 0, 1_000_000}, "swap output must be positive"},
        {@token_address, 1_000_000, {@token_address, @token_address, 1_000_001, 1_000_000}, "at most the payment amount"}
      ]

      for {approve_target, approve_amount, {token_in, token_out, amount_out, max_in}, detail} <- cases do
        calls = [
          build_call(approve_target, approve_calldata(dex, approve_amount)),
          build_call(dex, swap_calldata(token_in, token_out, amount_out, max_in)),
          transfer_call
        ]

        payload = %{
          "type" => "transaction",
          "signature" => build_tempo_tx(calls: calls, chain_id: 42_431, fee_payer: true)
        }

        assert {:error, %Errors{} = error} = TempoTestHelpers.verify_nonced(payload, charge)
        assert error.detail =~ detail
      end

      malformed = [
        build_call(@token_address, approve_calldata(dex, 1_000_000)),
        build_call(dex, swap_calldata()),
        transfer_call
      ]

      payload = %{
        "type" => "transaction",
        "signature" => build_tempo_tx(calls: malformed, chain_id: 42_431, fee_payer: true)
      }

      assert {:error, %Errors{} = error} = TempoTestHelpers.verify_nonced(payload, charge)
      assert error.detail =~ "approve target"
    end

    for amount_out <- [1, 500_000, 1_000_000] do
      test "accepts sponsored swap of #{amount_out} followed by full payment", %{charge: charge} do
        dex = dex_address()
        token_in = "0x20C0000000000000000000000000000000000001"

        calls = [
          build_call(token_in, approve_calldata(dex, 1_000_000)),
          build_call(dex, swap_calldata(token_in, @token_address, unquote(amount_out), 1_000_000)),
          build_call(@token_address, transfer_calldata(@recipient, 1_000_000))
        ]

        stub_broadcast_and_receipt(success_receipt())

        payload = %{
          "type" => "transaction",
          "signature" => build_tempo_tx(calls: calls, chain_id: 42_431, fee_payer: true)
        }

        assert {:ok, %Receipt{}} = TempoTestHelpers.verify_nonced(payload, charge)
      end
    end

    test "rejects a transfer paying only the sponsored swap output", %{charge: charge} do
      dex = dex_address()
      token_in = "0x20C0000000000000000000000000000000000001"

      calls = [
        build_call(token_in, approve_calldata(dex, 510_000)),
        build_call(dex, swap_calldata(token_in, @token_address, 500_000, 510_000)),
        build_call(@token_address, transfer_calldata(@recipient, 500_000))
      ]

      Req.Test.stub(Tempo, fn _conn -> flunk("RPC called for an underpayment") end)
      payload = %{"type" => "transaction", "signature" => build_tempo_tx(calls: calls, chain_id: 42_431, fee_payer: true)}

      assert {:error, %Errors{detail: "No matching transfer call found in transaction"}} =
               TempoTestHelpers.verify_nonced(payload, charge)
    end

    test "skips DEX call-scope when the canonical machine-token route matches", %{charge: charge} do
      charge = %{charge | method_details: Map.put(charge.method_details, "machine_token_enabled", true)}
      memo = @test_memo

      tx_hex = build_tempo_tx(calls: machine_token_calls(1_000_000, memo), chain_id: 42_431, fee_payer: true)

      stub_broadcast_and_receipt(
        success_receipt(logs: [transfer_with_memo_log(from: machine_token_swapper(), memo: memo)])
      )

      payload = %{"type" => "transaction", "signature" => tx_hex}
      assert {:ok, %Receipt{}} = TempoTestHelpers.verify_nonced(payload, charge)
    end
  end

  describe "verify/2 — MACH shortfall on Tempo mainnet" do
    @mach "0x20c000000000000000000000f37de3740ADec032"
    @funding_base "https://wallet.tempo.xyz/agent?action=fund&intent=mach&chainId=4217"

    setup %{charge: charge} do
      details = Map.merge(charge.method_details, %{"chain_id" => 4217, "machine_token_enabled" => true})
      {:ok, charge: bind_challenge(%{charge | method_details: details})}
    end

    defp mach_payment(chain_id, deployment \\ :mach) do
      memo = Base.decode16!(String.trim_leading(attribution_memo(@realm, @challenge_id), "0x"), case: :mixed)

      {:ok, calls} =
        MachineToken.settlement_calls(chain_id, @token_address, 1_000_000, @recipient, memo, deployment)

      tx_hex = build_tempo_tx(calls: Enum.map(calls, &[&1.to, <<>>, &1.input]), chain_id: chain_id)
      {:ok, tx} = Transaction.deserialize(tx_hex)
      {:ok, sender} = Transaction.sender(tx)

      {%{"type" => "transaction", "signature" => tx_hex}, Onchain.Address.checksum!(sender)}
    end

    # The simulation reverts; balanceOf answers `balance`.
    defp stub_rejected_simulation(balance) do
      test_pid = self()

      Req.Test.stub(Tempo, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        request = Jason.decode!(body)
        send(test_pid, {:rpc_call, request["method"], request["params"]})

        case request["method"] do
          # Asked before the send: the chain does not hold the transaction yet.
          "eth_getTransactionReceipt" ->
            Req.Test.json(conn, %{"jsonrpc" => "2.0", "result" => nil, "id" => 1})

          "eth_simulateV1" ->
            Req.Test.json(conn, %{"jsonrpc" => "2.0", "result" => [%{"calls" => [%{"status" => "0x0"}]}], "id" => 1})

          "eth_call" ->
            result = "0x" <> (balance |> Integer.to_string(16) |> String.pad_leading(64, "0"))
            Req.Test.json(conn, %{"jsonrpc" => "2.0", "result" => result, "id" => request["id"]})
        end
      end)
    end

    test "names the missing MACH and links the onramp", %{charge: charge} do
      {payload, payer} = mach_payment(4217)
      stub_rejected_simulation(250_000)

      assert {:error, %Errors{} = error} = TempoTestHelpers.verify_nonced(payload, charge)
      url = "#{@funding_base}&address=#{payer}&amount=0.75"

      assert error.type =~ "verification-failed"
      assert error.funding_url == url

      assert error.detail ==
               "insufficient MACH balance (requested 1.00 MACH, available 0.25 MACH). Add funds at #{url}"

      assert Errors.to_map(error)["fundingUrl"] == url

      # The balance read is balanceOf(payer) on MACH; nothing is broadcast.
      assert_received {:rpc_call, "eth_call", [%{"to" => to, "data" => "0x70a08231" <> owner}, _block]}
      assert String.downcase(to) == String.downcase(@mach)
      assert String.ends_with?(owner, payer |> String.downcase() |> String.trim_leading("0x"))
      refute_received {:rpc_call, "eth_sendRawTransactionSync", _params}
    end

    test "an included transaction is a replay without a balance read or a link", %{charge: charge} do
      {payload, _payer} = mach_payment(4217)

      stub_rejected_simulation_with_receipt(:revert)

      assert {:error, %Errors{funding_url: nil} = error} = TempoTestHelpers.verify_nonced(payload, charge)
      assert error.type =~ "invalid-challenge"
      assert error.detail == "Transaction hash already used"
      refute_received {:rpc, "eth_call", _params}
    end

    test "keeps the plain rejection when the payer holds enough MACH", %{charge: charge} do
      {payload, _payer} = mach_payment(4217)
      stub_rejected_simulation(1_000_000)

      assert {:error, %Errors{funding_url: nil} = error} = TempoTestHelpers.verify_nonced(payload, charge)
      assert error.detail == "Pre-broadcast simulation rejected the transaction"
      refute Map.has_key?(Errors.to_map(error), "fundingUrl")
    end

    test "keeps the plain rejection for the machineUSD route", %{charge: charge} do
      {payload, _payer} = mach_payment(4217, :machine_usd)
      Req.Test.stub(Tempo, fn conn -> reject_simulation_only(conn) end)

      assert {:error, %Errors{funding_url: nil} = error} = TempoTestHelpers.verify_nonced(payload, charge)
      assert error.detail == "Pre-broadcast simulation rejected the transaction"
    end

    test "keeps the plain rejection on Moderato", %{charge: charge} do
      charge = %{charge | method_details: Map.put(charge.method_details, "chain_id", 42_431)}
      {payload, _payer} = mach_payment(42_431)
      Req.Test.stub(Tempo, fn conn -> reject_simulation_only(conn) end)

      assert {:error, %Errors{funding_url: nil} = error} = TempoTestHelpers.verify_nonced(payload, charge)
      assert error.detail == "Pre-broadcast simulation rejected the transaction"
    end

    test "a used transaction is answered as used, without a balance read or a link", %{charge: charge} do
      name = :"mach_shortfall_#{System.unique_integer([:positive])}"
      start_supervised!({ConCacheStore, name: name})
      store = {ConCacheStore, name: name}
      charge = %{charge | method_details: Map.put(charge.method_details, "store", store)}

      {payload, _payer} = mach_payment(4217)
      :ok = MPP.Tempo.Store.put(store, "mpp:charge:" <> keccak256_hex(payload["signature"]), true)
      Req.Test.stub(Tempo, fn _conn -> flunk("a used transaction must not reach the RPC") end)

      assert {:error, %Errors{funding_url: nil} = error} = TempoTestHelpers.verify_nonced(payload, charge)
      refute error.detail =~ "MACH"
      refute error.detail =~ "Add funds"
    end

    defp reject_simulation_only(conn) do
      {:ok, body, conn} = Plug.Conn.read_body(conn)

      case Jason.decode!(body) do
        %{"method" => "eth_simulateV1"} ->
          Req.Test.json(conn, %{"jsonrpc" => "2.0", "result" => [%{"calls" => [%{"status" => "0x0"}]}], "id" => 1})

        %{"method" => "eth_getTransactionReceipt"} ->
          Req.Test.json(conn, receipt_body(nil))

        %{"method" => method} ->
          flunk("unexpected RPC call #{method}")
      end
    end
  end

  # Stubs the optimistic flow: pre-broadcast eth_simulateV1 succeeds, then
  # eth_sendRawTransaction returns the tx hash.
  defp stub_optimistic_flow do
    Req.Test.stub(Tempo, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      request = Jason.decode!(body)

      case request["method"] do
        # Asked before the send: the chain does not hold the transaction yet.
        "eth_getTransactionReceipt" ->
          Req.Test.json(conn, %{"jsonrpc" => "2.0", "result" => nil, "id" => 1})

        "eth_simulateV1" ->
          Req.Test.json(conn, simulate_success_body())

        "eth_call" ->
          Req.Test.json(conn, eth_call_success_body())

        "eth_sendRawTransaction" ->
          Req.Test.json(conn, %{"jsonrpc" => "2.0", "result" => sent_hash(request), "id" => 1})
      end
    end)
  end

  defp record_chain_mismatch_rpc_calls do
    caller = self()

    Req.Test.stub(Tempo, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      request = Jason.decode!(body)
      send(caller, {:rpc_call, request["method"]})

      Req.Test.json(conn, %{
        "jsonrpc" => "2.0",
        "id" => request["id"],
        "error" => %{"code" => -32_000, "message" => "Unexpected RPC call"}
      })
    end)
  end

  defp bind_challenge(charge) do
    update_in(charge.method_details, &Map.merge(&1, %{"challenge_id" => @challenge_id, "realm" => @realm}))
  end

  defp already_known_body do
    %{"jsonrpc" => "2.0", "error" => %{"code" => -32_000, "message" => "already known"}, "id" => 1}
  end

  defp plain_transaction_payload(opts \\ []) do
    call = build_call(@token_address, transfer_calldata(@recipient, 1_000_000))
    tx_hex = build_tempo_tx(Keyword.merge([calls: [call], chain_id: 42_431], opts))
    {%{"type" => "transaction", "signature" => tx_hex}, "mpp:charge:" <> keccak256_hex(tx_hex)}
  end

  defp bound_calldata do
    transfer_with_memo_calldata(@recipient, 1_000_000, attribution_memo(@realm, @challenge_id))
  end

  defp bound_transaction_payload(opts \\ []) do
    plain_transaction_payload(Keyword.put(opts, :calls, [build_call(@token_address, bound_calldata())]))
  end

  defp sent_hash(%{"params" => [raw]}), do: keccak256_hex(raw)

  defp sent_receipt(request, receipt), do: receipt_for_hash(receipt, sent_hash(request))

  defp receipt_for_hash(receipt, hash) do
    logs = Enum.map(receipt["logs"], &Map.put(&1, "transactionHash", hash))
    %{receipt | "transactionHash" => hash, "logs" => logs}
  end

  defp bound_receipt(opts \\ []) do
    log = Keyword.merge([from: test_sender_address(), memo: attribution_memo(@realm, @challenge_id)], opts)
    success_receipt(logs: [transfer_with_memo_log(log)])
  end

  defp receipt_body(receipt), do: %{"jsonrpc" => "2.0", "result" => receipt, "id" => 1}

  # The simulation reverts, through eth_simulateV1 or through the eth_call used
  # when the node lacks it, and `lookup.(conn, hash)` answers the receipt lookup.
  defp stub_rejected_simulation_with_receipt(
         simulation,
         lookup \\ &Req.Test.json(&1, receipt_body(receipt_for_hash(bound_receipt(), &2)))
       ) do
    test_pid = self()

    Req.Test.stub(Tempo, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      %{"method" => method, "params" => params} = Jason.decode!(body)
      send(test_pid, {:rpc, method, params})

      case {method, simulation} do
        {"eth_getTransactionReceipt", _simulation} ->
          lookup.(conn, hd(params))

        {"eth_getTransactionByHash", _simulation} ->
          Req.Test.json(conn, %{"jsonrpc" => "2.0", "result" => %{"from" => test_sender_address()}, "id" => 1})

        {"eth_simulateV1", :revert} ->
          Req.Test.json(conn, %{"jsonrpc" => "2.0", "result" => [%{"calls" => [%{"status" => "0x0"}]}], "id" => 1})

        {"eth_simulateV1", :eth_call_revert} ->
          error = %{"code" => -32_601, "message" => "method not found"}
          Req.Test.json(conn, %{"jsonrpc" => "2.0", "error" => error, "id" => 1})

        {"eth_call", _simulation} ->
          error = %{"code" => 3, "message" => "execution reverted"}
          Req.Test.json(conn, %{"jsonrpc" => "2.0", "error" => error, "id" => 1})
      end
    end)
  end

  # Simulation passes, the send answers with `send.(conn, method)`, and each
  # receipt lookup answers with `receipt.()` (nil while the transaction is unknown).
  # Before the first send the chain does not hold the transaction, so the
  # lookup the server makes ahead of the send finds nothing.
  defp stub_send_outcome(send, receipt) do
    sent = :atomics.new(1, [])

    Req.Test.stub(Tempo, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)

      request = Jason.decode!(body)

      case request["method"] do
        "eth_simulateV1" ->
          Req.Test.json(conn, simulate_success_body())

        "eth_call" ->
          Req.Test.json(conn, eth_call_success_body())

        "eth_getTransactionReceipt" ->
          Req.Test.json(conn, %{"jsonrpc" => "2.0", "result" => receipt_once_sent(sent, receipt, request), "id" => 1})

        method ->
          :atomics.put(sent, 1, 1)
          send.(conn, method)
      end
    end)
  end

  defp receipt_once_sent(sent, receipt, %{"params" => [hash]}) do
    if :atomics.get(sent, 1) == 1 do
      if result = receipt.(), do: receipt_for_hash(result, hash)
    end
  end

  defp unresolved_detail(hash, valid_before) do
    "Broadcast outcome is unknown for transaction #{hash} (validBefore: #{valid_before}). " <>
      "Look up its receipt before retrying."
  end

  # Stubs the confirmation flow: pre-broadcast eth_simulateV1 succeeds, then
  # eth_sendRawTransactionSync returns a receipt directly (synchronous broadcast).
  defp stub_broadcast_and_receipt(receipt) do
    Req.Test.stub(Tempo, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      request = Jason.decode!(body)

      case request["method"] do
        # Asked before the send: the chain does not hold the transaction yet.
        "eth_getTransactionReceipt" ->
          Req.Test.json(conn, %{"jsonrpc" => "2.0", "result" => nil, "id" => 1})

        "eth_simulateV1" ->
          Req.Test.json(conn, simulate_success_body())

        "eth_call" ->
          Req.Test.json(conn, eth_call_success_body())

        "eth_sendRawTransactionSync" ->
          Req.Test.json(conn, %{"jsonrpc" => "2.0", "result" => sent_receipt(request, receipt), "id" => 1})

        other ->
          Req.Test.json(conn, %{"jsonrpc" => "2.0", "result" => nil, "id" => 1, "_method" => other})
      end
    end)
  end

  defp stub_simulate_reject do
    Req.Test.stub(Tempo, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      request = Jason.decode!(body)

      case request["method"] do
        # Asked before the send: the chain does not hold the transaction yet.
        "eth_getTransactionReceipt" ->
          Req.Test.json(conn, %{"jsonrpc" => "2.0", "result" => nil, "id" => 1})

        "eth_simulateV1" ->
          Req.Test.json(conn, %{
            "jsonrpc" => "2.0",
            "result" => [%{"calls" => [%{"status" => "0x0"}]}],
            "id" => 1
          })

        _ ->
          Req.Test.json(conn, %{"jsonrpc" => "2.0", "result" => nil, "id" => 1})
      end
    end)
  end

  # eth_simulateV1 success response body: one block, one call with status 0x1.
  defp simulate_success_body do
    %{"jsonrpc" => "2.0", "result" => [%{"calls" => [%{"status" => "0x1"}]}], "id" => 1}
  end

  # eth_call success response body for a sponsored transaction's simulations.
  defp eth_call_success_body do
    %{"jsonrpc" => "2.0", "result" => "0x" <> String.duplicate("0", 63) <> "1", "id" => 1}
  end

  describe "verify/2 — proof credentials (zero-amount)" do
    @proof_account "0x1a642f0E3c3aF545E7AcBD38b07251B3990914F1"
    @proof_signature "0x53f5d64d9f995e841b4212639b2e17e508e96752e10316df3814a16443dcbdb626c082190a4c3ecc3148101eb443d15bd83b579380b1be735a9c99f0df36c9fe1b"
    @proof_challenge_id "kM9xPqWvT2nJrHsY4aDfEb"

    # Wallet-bound proof vectors from viem 2.58.10 and ox 0.14.67, with two equally weighted owners.
    @configured_account "0x80b1b32b846c9b26f477e20d9602eed850ba93ca"
    @initial_proof "0x05f8f19480b1b32b846c9b26f477e20d9602eed850ba93caf852a000000000000000000000000000000000000000000000000000000000000000008002eed6942b5ad5c4795c026514f8317c7a215e218dccd6cf01d6947e5f4552091a69125d5dfcb7b8c2659029395bdf01f886b841d1fcb032fdeaec32d90777673c4f58b4ec5cad4c70ab50754478e702464848fe32443f232afe1e9889dce9e3a555279933a16cb322b2f84d86b7b70245207cf81bb8417c6cda7d8cad8bb119d3a5811eaf75c4ad384b06cf023921d92c4258d1b37f832c13eedc498cfc73e6017b83c62da4bb9525d1c2fe86d603a10ea14461bfb4ee1b"
    @current_proof "0x05f8f19480b1b32b846c9b26f477e20d9602eed850ba93caf852a000000000000000000000000000000000000000000000000000000000000000000102eed6942b5ad5c4795c026514f8317c7a215e218dccd6cf01d6947e5f4552091a69125d5dfcb7b8c2659029395bdf01f886b841c3ed65fb25f8bfce22de4b0126a86867fd6ddcb5187c2af19a8d232924f9eae37fe91ded5cfd05fdbc90ae5af4c71ca1e41212a8c17949285485af8bf1485a9a1bb84118d0c0ec733706a6a33aaedaeaa82fb880cde0dc752ba94b515981c849e1add17b32b0d835dc0b7df0304b67efa5d395ef44c08a501b98ba468b262c248088521c"
    @current_commitment "0x52e3e5e6ff5e6ff43082c2af58c2ea959e54f14f940d6e9f051ab69204ae763e"
    @zero_commitment "0x" <> String.duplicate("00", 32)

    setup %{charge: charge} do
      zero_charge = %{
        charge
        | amount: "0",
          method_details:
            Map.merge(charge.method_details, %{
              "challenge_id" => @proof_challenge_id,
              "realm" => "api.example.com",
              "credential_source" => "did:pkh:eip155:42431:#{@proof_account}"
            })
      }

      stub_account_commitment!(@proof_account, %{"result" => @zero_commitment})
      {:ok, charge: zero_charge}
    end

    test "refuses a proof for a challenge without an issuance nonce", %{charge: charge} do
      charge = put_in(charge.method_details["challenge_nonce"], false)

      assert {:error, %Errors{type: type, detail: "proof credentials need a challenge with a nonce"}} =
               TempoTestHelpers.verify_nonced(%{"type" => "proof", "signature" => @proof_signature}, charge)

      assert type =~ "invalid-challenge"
    end

    test "accepts a proof for a challenge with an issuance nonce", %{charge: charge} do
      charge = put_in(charge.method_details["challenge_nonce"], true)

      assert {:ok, %Receipt{reference: @proof_challenge_id}, payer} =
               Tempo.verify_with_payer(%{"type" => "proof", "signature" => @proof_signature}, charge)

      assert payer == String.downcase(@proof_account)
    end

    test "accepts a valid proof credential for zero-amount charge", %{charge: charge} do
      payload = %{"type" => "proof", "signature" => @proof_signature}

      assert {:ok, %Receipt{reference: @proof_challenge_id}} = TempoTestHelpers.verify_nonced(payload, charge)
    end

    test "a primitive root proof requires a successful zero commitment read", %{charge: charge} do
      for response <- [
            %{"result" => @current_commitment},
            %{"result" => "0x01"},
            %{"error" => %{"code" => -32_000, "message" => "unavailable"}}
          ] do
        stub_account_commitment!(@proof_account, response)

        assert {:error, %Errors{type: type}} =
                 TempoTestHelpers.verify_nonced(%{"type" => "proof", "signature" => @proof_signature}, charge)

        assert type =~ "verification-failed"
      end
    end

    test "a keychain proof requires a signer distinct from the source", %{charge: charge} do
      signature = "0x03" <> strip_0x(@proof_account) <> strip_0x(@proof_signature)
      Req.Test.stub(Tempo, fn _conn -> flunk("the source is ineligible as its own access key") end)

      assert {:error, %Errors{detail: "Proof signature does not match source"}} =
               TempoTestHelpers.verify_nonced(%{"type" => "proof", "signature" => signature}, charge)
    end

    test "configurable proofs bind the configuration version to the on-chain commitment", %{charge: charge} do
      charge = put_in(charge.method_details["credential_source"], "did:pkh:eip155:42431:#{@configured_account}")

      for {commitment, accepted, rejected} <- [
            {@zero_commitment, @initial_proof, @current_proof},
            {@current_commitment, @current_proof, @initial_proof}
          ] do
        stub_account_commitment!(@configured_account, %{"result" => commitment})

        assert {:ok, %Receipt{reference: @proof_challenge_id}} =
                 TempoTestHelpers.verify_nonced(%{"type" => "proof", "signature" => accepted}, charge)

        assert {:error, %Errors{detail: "Proof signature does not match source"}} =
                 TempoTestHelpers.verify_nonced(%{"type" => "proof", "signature" => rejected}, charge)
      end
    end

    test "configurable proofs accept a quorum of P-256 and WebAuthn owners", %{charge: charge} do
      account = "0x82802f7dbb44266f97606b342e0eccf374cac7ec"

      # Both approvals were produced and independently verified with ox 0.14.67.
      signature =
        "0x05f9021d9482802f7dbb44266f97606b342e0eccf374cac7ecf852a0000000000000000000000000000000000000000000000000" <>
          "00000000000000008002eed69407e1ed8ea0e9601e5546b0a03aed683df360140701d6948ab1fd42b3ee16f870ebef9686a0c5e8e8" <>
          "04bf9f01f901b1b882010946f953e928356240a53346de0b2d88803f8cfe5f54ed851052a24037e8726135834ffba3ae7f53e788dc" <>
          "766ad83f1ac58845f0f1305b2b6b27d203f486325c5ecbe4d1a6330a44c8f7ef951d4bf165e6c6b721efada985fb41661bc6e7fd6c" <>
          "8734640c4998ff7e374b06ce1a64a2ecd82ab036384fb83d9a79b127a27d503201b9012a02a379a6f6eeafb9a55e378c118034e275" <>
          "1e682fab9f2d30ab13d2125586ce194705000000007b2274797065223a22776562617574686e2e676574222c226368616c6c656e67" <>
          "65223a227445317a67332d6876695666706a5451784a4a526668545769374b53726249345471505861777748325645222c226f7269" <>
          "67696e223a2268747470733a2f2f6578616d706c652e636f6d222c2263726f73734f726967696e223a66616c73657d2857c98274e9" <>
          "0ee823e7ce56b8d39f212ce7e06ce8d58231e35571e92fe9ba3a43895185cfb14f0cf2577f0949bbd4dceb4bb11fffe1633cfbfc90" <>
          "4592ef6924e2534a3532d08fbba02dde659ee62bd0031fe2db785596ef509302446b030852e0f1575a4c633cc719dfee5fda862d76" <>
          "4efc96c3f30ee0055c42c23f184ed8c6"

      charge = put_in(charge.method_details["credential_source"], "did:pkh:eip155:42431:#{account}")
      stub_account_commitment!(account, %{"result" => @zero_commitment})

      assert {:ok, %Receipt{reference: @proof_challenge_id}} =
               TempoTestHelpers.verify_nonced(%{"type" => "proof", "signature" => signature}, charge)
    end

    test "a zero commitment requires the initial configuration to derive the source account", %{charge: charge} do
      charge = put_in(charge.method_details["credential_source"], "did:pkh:eip155:42431:#{@configured_account}")
      stub_account_commitment!(@configured_account, %{"result" => @zero_commitment})

      <<5, body::binary>> = Base.decode16!(strip_0x(@initial_proof), case: :mixed)
      [account, [_salt, version, threshold, owners], approvals] = ExRLP.decode(body)
      config = [<<1::256>>, version, threshold, owners]
      signature = "0x05" <> Base.encode16(ExRLP.encode([account, config, approvals]), case: :lower)

      assert {:error, %Errors{detail: "Proof signature does not match source"}} =
               TempoTestHelpers.verify_nonced(%{"type" => "proof", "signature" => signature}, charge)
    end

    test "configurable proofs bind the signer account and approvals to the challenge", %{charge: charge} do
      payload = %{"type" => "proof", "signature" => @current_proof}
      stub_account_commitment!(@proof_account, %{"result" => @current_commitment})

      assert {:error, %Errors{detail: "Proof signature does not match source"}} =
               TempoTestHelpers.verify_nonced(payload, charge)

      charge = put_in(charge.method_details["credential_source"], "did:pkh:eip155:42431:#{@configured_account}")
      charge = put_in(charge.method_details["challenge_id"], "another-challenge")
      stub_account_commitment!(@configured_account, %{"result" => @current_commitment})

      assert {:error, %Errors{detail: "Proof signature does not match source"}} =
               TempoTestHelpers.verify_nonced(payload, charge)
    end

    test "keychain delegates use primitive approvals", %{charge: charge} do
      for version <- ["03", "04"] do
        signature = "0x" <> version <> strip_0x(@proof_account) <> strip_0x(@current_proof)

        assert {:error, %Errors{detail: "Proof signature does not match source"}} =
                 TempoTestHelpers.verify_nonced(%{"type" => "proof", "signature" => signature}, charge)
      end
    end

    test "configurable proofs require a canonical envelope and an ordered quorum", %{charge: charge} do
      charge = put_in(charge.method_details["credential_source"], "did:pkh:eip155:42431:#{@configured_account}")
      stub_account_commitment!(@configured_account, %{"result" => @current_commitment})

      <<5, body::binary>> = Base.decode16!(strip_0x(@current_proof), case: :mixed)
      [account, config, [first, second]] = ExRLP.decode(body)

      for invalid <- [
            body <> <<0>>,
            body <> :binary.copy(<<0x77>>, 32),
            ExRLP.encode([account, config, [first]]),
            ExRLP.encode([account, config, [first, first]]),
            ExRLP.encode([account, config, [second, first]])
          ] do
        signature = "0x05" <> Base.encode16(invalid, case: :lower)

        assert {:error, %Errors{detail: "Proof signature does not match source"}} =
                 TempoTestHelpers.verify_nonced(%{"type" => "proof", "signature" => signature}, charge)
      end
    end

    test "rejects a reused proof credential", %{charge: charge} do
      cache_name = :"#{__MODULE__}.Proof.#{System.unique_integer([:positive])}"
      start_supervised!(ConCacheStore.child_spec(name: cache_name), id: cache_name)
      charge = put_in(charge.method_details["store"], {ConCacheStore, name: cache_name})
      payload = %{"type" => "proof", "signature" => @proof_signature}

      assert {:ok, %Receipt{}} = TempoTestHelpers.verify_nonced(payload, charge)
      assert {:error, %Errors{detail: "Transaction hash already used"}} = TempoTestHelpers.verify_nonced(payload, charge)
    end

    test "keeps a proof single-use until its challenge expires, past the store TTL", %{charge: charge} do
      cache_name = :"#{__MODULE__}.ProofTtl.#{System.unique_integer([:positive])}"
      start_supervised!(ConCacheStore.child_spec(name: cache_name, ttl: 20, ttl_check_interval: 10), id: cache_name)
      expires = DateTime.utc_now() |> DateTime.shift(hour: 1) |> DateTime.to_iso8601()

      details =
        Map.merge(charge.method_details, %{"store" => {ConCacheStore, name: cache_name}, "challenge_expires" => expires})

      charge = %{charge | method_details: details}
      payload = %{"type" => "proof", "signature" => @proof_signature}

      assert {:ok, %Receipt{}} = TempoTestHelpers.verify_nonced(payload, charge)
      Process.sleep(150)
      assert {:error, %Errors{detail: "Transaction hash already used"}} = TempoTestHelpers.verify_nonced(payload, charge)
    end

    test "accepts a valid proof for a zero amount with leading zeros", %{charge: charge} do
      charge = %{
        charge
        | amount: "000",
          method_details: Map.put(charge.method_details, "supported_modes", ["push"])
      }

      payload = %{"type" => "proof", "signature" => @proof_signature}
      assert {:ok, %Receipt{reference: @proof_challenge_id}} = TempoTestHelpers.verify_nonced(payload, charge)
    end

    test "proof credentials ignore supportedModes", %{charge: charge} do
      charge = %{charge | method_details: Map.put(charge.method_details, "supported_modes", ["pull"])}
      payload = %{"type" => "proof", "signature" => @proof_signature}

      assert {:ok, %Receipt{reference: @proof_challenge_id}} = TempoTestHelpers.verify_nonced(payload, charge)
    end

    test "rejects proof for non-zero amount", %{charge: charge} do
      charge = %{charge | amount: "1000"}
      payload = %{"type" => "proof", "signature" => @proof_signature}

      assert {:error, %Errors{} = error} = TempoTestHelpers.verify_nonced(payload, charge)
      assert error.detail =~ "zero-amount"
    end

    test "rejects hash credential for zero-amount charge", %{charge: charge} do
      payload = %{"type" => "hash", "hash" => @tx_hash}

      for amount <- ["0", "000"] do
        assert {:error, %Errors{} = error} = TempoTestHelpers.verify_nonced(payload, %{charge | amount: amount})
        assert error.detail =~ "proof credential"
      end
    end

    test "rejects proof without source", %{charge: charge} do
      charge = put_in(charge.method_details["credential_source"], nil)
      payload = %{"type" => "proof", "signature" => @proof_signature}

      assert {:error, %Errors{} = error} = TempoTestHelpers.verify_nonced(payload, charge)
      assert error.detail =~ "source"
    end

    test "rejects proof with a non-binary credential_source", %{charge: charge} do
      charge = put_in(charge.method_details["credential_source"], 12_345)
      payload = %{"type" => "proof", "signature" => @proof_signature}

      assert {:error, %Errors{} = error} = TempoTestHelpers.verify_nonced(payload, charge)
      assert error.type =~ "invalid-payload"
      assert error.detail =~ "source"
    end

    test "rejects proof credential missing the signature field", %{charge: charge} do
      payload = %{"type" => "proof"}

      assert {:error, %Errors{} = error} = TempoTestHelpers.verify_nonced(payload, charge)
      assert error.type =~ "invalid-payload"
      assert error.detail =~ "signature"
    end

    test "rejects proof credential with a non-binary signature", %{charge: charge} do
      payload = %{"type" => "proof", "signature" => 42}

      assert {:error, %Errors{} = error} = TempoTestHelpers.verify_nonced(payload, charge)
      assert error.type =~ "invalid-payload"
      assert error.detail =~ "signature"
    end

    test "accepts proof signed by an authorized access key for the root source", %{charge: charge} do
      root_private_key = Base.decode16!(String.duplicate("01", 32), case: :mixed)
      access_private_key = Base.decode16!(String.duplicate("02", 32), case: :mixed)
      {:ok, root_address} = Secp256k1.get_address(root_private_key)
      {:ok, access_address} = Secp256k1.get_address(access_private_key)
      root_hex = "0x" <> Base.encode16(root_address, case: :lower)

      charge =
        put_in(charge.method_details["credential_source"], "did:pkh:eip155:42431:#{root_hex}")

      proof_params = %{
        account: root_hex,
        chain_id: 42_431,
        challenge_id: @proof_challenge_id,
        realm: "api.example.com"
      }

      signature = sign_access_key_proof!(proof_params, access_private_key, access_address)
      stub_active_access_key_metadata!()

      payload = %{"type" => "proof", "signature" => signature}
      assert {:ok, %Receipt{reference: @proof_challenge_id}} = TempoTestHelpers.verify_nonced(payload, charge)
    end

    test "rejects proof signed by a revoked access key for the root source", %{charge: charge} do
      root_private_key = Base.decode16!(String.duplicate("01", 32), case: :mixed)
      access_private_key = Base.decode16!(String.duplicate("02", 32), case: :mixed)
      {:ok, root_address} = Secp256k1.get_address(root_private_key)
      {:ok, access_address} = Secp256k1.get_address(access_private_key)
      root_hex = "0x" <> Base.encode16(root_address, case: :lower)

      charge =
        put_in(charge.method_details["credential_source"], "did:pkh:eip155:42431:#{root_hex}")

      proof_params = %{
        account: root_hex,
        chain_id: 42_431,
        challenge_id: @proof_challenge_id,
        realm: "api.example.com"
      }

      signature = sign_access_key_proof!(proof_params, access_private_key, access_address)
      stub_active_access_key_metadata!(revoked: true)

      payload = %{"type" => "proof", "signature" => signature}

      assert {:error, %Errors{} = error} = TempoTestHelpers.verify_nonced(payload, charge)
      assert error.detail =~ "Proof signature does not match source"
    end
  end

  describe "verify/2 — presenter binding (hash credential)" do
    setup %{charge: charge} do
      wallet_key = Base.decode16!(String.duplicate("01", 32), case: :mixed)
      attacker_key = Base.decode16!(String.duplicate("02", 32), case: :mixed)
      {:ok, wallet_addr} = Secp256k1.get_address(wallet_key)
      {:ok, attacker_addr} = Secp256k1.get_address(attacker_key)

      charge = %{
        charge
        | method_details:
            Map.merge(charge.method_details, %{
              "challenge_id" => @challenge_id,
              "realm" => @realm,
              "require_presenter_binding" => true
            })
      }

      {:ok,
       charge: charge,
       wallet: %{key: wallet_key, address: wallet_addr, hex: "0x" <> Base.encode16(wallet_addr, case: :lower)},
       attacker: %{key: attacker_key, address: attacker_addr, hex: "0x" <> Base.encode16(attacker_addr, case: :lower)}}
    end

    test "accepts a hash credential with a valid presenter signature", %{charge: charge, wallet: wallet} do
      charge = put_in(charge.method_details["credential_source"], "did:pkh:eip155:42431:#{wallet.hex}")
      signature = sign_access_key_proof!(presenter_params(wallet.hex), wallet.key, wallet.address)
      memo = attribution_memo(@realm, @challenge_id)
      stub_receipt(success_receipt(logs: [transfer_with_memo_log(from: wallet.hex, memo: memo)]))

      payload = %{"type" => "hash", "hash" => @tx_hash, "presenterSignature" => signature}
      assert {:ok, %Receipt{}} = TempoTestHelpers.verify_nonced(payload, charge)
    end

    test "regression (GHSA-34g7-vx6g-82mq residual): a third party cannot claim an observed transfer against their own challenge",
         %{charge: charge, wallet: wallet, attacker: attacker} do
      # The attacker holds their own wallet and presents a VALID presenter signature
      # over their own account — but the observed settled transfer was sent by the
      # victim's wallet, so the source/sender match fails and the claim is rejected.
      charge = put_in(charge.method_details["credential_source"], "did:pkh:eip155:42431:#{attacker.hex}")
      signature = sign_access_key_proof!(presenter_params(attacker.hex), attacker.key, attacker.address)
      memo = attribution_memo(@realm, @challenge_id)
      stub_receipt(success_receipt(logs: [transfer_with_memo_log(from: wallet.hex, memo: memo)]))

      payload = %{"type" => "hash", "hash" => @tx_hash, "presenterSignature" => signature}
      assert {:error, %Errors{} = error} = TempoTestHelpers.verify_nonced(payload, charge)
      assert error.type =~ "verification-failed"
      assert error.detail =~ "No matching Transfer"
    end

    test "rejects a presenter signature that does not recover to the claimed source",
         %{charge: charge, wallet: wallet, attacker: attacker} do
      # Attacker claims the victim's wallet as source but can only sign with their own key.
      charge = put_in(charge.method_details["credential_source"], "did:pkh:eip155:42431:#{wallet.hex}")
      signature = sign_access_key_proof!(presenter_params(wallet.hex), attacker.key, attacker.address)
      stub_active_access_key_metadata!(revoked: true)

      payload = %{"type" => "hash", "hash" => @tx_hash, "presenterSignature" => signature}
      assert {:error, %Errors{} = error} = TempoTestHelpers.verify_nonced(payload, charge)
      assert error.detail =~ "Presenter signature does not match the transfer sender"
    end

    test "rejects a presenter signature bound to a different challenge", %{charge: charge, wallet: wallet} do
      # A signature captured for challenge A is useless for challenge B: challengeId
      # is inside the signed EIP-712 digest.
      charge = put_in(charge.method_details["credential_source"], "did:pkh:eip155:42431:#{wallet.hex}")
      signature = sign_access_key_proof!(presenter_params(wallet.hex, "other-challenge"), wallet.key, wallet.address)
      stub_active_access_key_metadata!(revoked: true)

      payload = %{"type" => "hash", "hash" => @tx_hash, "presenterSignature" => signature}
      assert {:error, %Errors{} = error} = TempoTestHelpers.verify_nonced(payload, charge)
      assert error.detail =~ "Presenter signature does not match the transfer sender"
    end

    test "rejects a hash credential without presenterSignature when binding is required",
         %{charge: charge, wallet: wallet} do
      charge = put_in(charge.method_details["credential_source"], "did:pkh:eip155:42431:#{wallet.hex}")

      payload = %{"type" => "hash", "hash" => @tx_hash}
      assert {:error, %Errors{} = error} = TempoTestHelpers.verify_nonced(payload, charge)
      assert error.type =~ "invalid-payload"
      assert error.detail =~ "Presenter binding is required"
    end

    test "rejects presenterSignature without a credential source", %{charge: charge, wallet: wallet} do
      signature = sign_access_key_proof!(presenter_params(wallet.hex), wallet.key, wallet.address)

      payload = %{"type" => "hash", "hash" => @tx_hash, "presenterSignature" => signature}
      assert {:error, %Errors{} = error} = TempoTestHelpers.verify_nonced(payload, charge)
      assert error.type =~ "invalid-payload"
      assert error.detail =~ "requires a credential source"
    end

    test "rejects a non-binary presenterSignature", %{charge: charge, wallet: wallet} do
      charge = put_in(charge.method_details["credential_source"], "did:pkh:eip155:42431:#{wallet.hex}")

      payload = %{"type" => "hash", "hash" => @tx_hash, "presenterSignature" => 42}
      assert {:error, %Errors{} = error} = TempoTestHelpers.verify_nonced(payload, charge)
      assert error.type =~ "invalid-payload"
      assert error.detail =~ "presenterSignature"
    end

    test "accepts an access-key presenter signature for the transfer sender",
         %{charge: charge, wallet: wallet, attacker: attacker} do
      # attacker's key here plays the role of an on-chain-authorized access key
      # delegated by the wallet (the transfer sender).
      charge = put_in(charge.method_details["credential_source"], "did:pkh:eip155:42431:#{wallet.hex}")
      signature = sign_access_key_proof!(presenter_params(wallet.hex), attacker.key, attacker.address)
      memo = attribution_memo(@realm, @challenge_id)
      stub_receipt_and_access_key!(success_receipt(logs: [transfer_with_memo_log(from: wallet.hex, memo: memo)]))

      payload = %{"type" => "hash", "hash" => @tx_hash, "presenterSignature" => signature}
      assert {:ok, %Receipt{}} = TempoTestHelpers.verify_nonced(payload, charge)
    end

    test "accepts a valid presenter signature when binding is not required", %{charge: charge, wallet: wallet} do
      charge = put_in(charge.method_details["require_presenter_binding"], false)
      charge = put_in(charge.method_details["credential_source"], "did:pkh:eip155:42431:#{wallet.hex}")
      signature = sign_access_key_proof!(presenter_params(wallet.hex), wallet.key, wallet.address)
      memo = attribution_memo(@realm, @challenge_id)
      stub_receipt(success_receipt(logs: [transfer_with_memo_log(from: wallet.hex, memo: memo)]))

      payload = %{"type" => "hash", "hash" => @tx_hash, "presenterSignature" => signature}
      assert {:ok, %Receipt{}} = TempoTestHelpers.verify_nonced(payload, charge)
    end

    test "rejects an invalid provided presenter signature even when binding is not required",
         %{charge: charge, wallet: wallet} do
      charge = put_in(charge.method_details["require_presenter_binding"], false)
      charge = put_in(charge.method_details["credential_source"], "did:pkh:eip155:42431:#{wallet.hex}")

      payload = %{"type" => "hash", "hash" => @tx_hash, "presenterSignature" => "0xdeadbeef"}
      assert {:error, %Errors{} = error} = TempoTestHelpers.verify_nonced(payload, charge)
      assert error.detail =~ "Presenter signature does not match the transfer sender"
    end
  end

  describe "verify/2 — presenter binding (transaction credential)" do
    setup %{charge: charge} do
      memo = attribution_memo(@realm, @challenge_id)
      calldata = transfer_with_memo_calldata(@recipient, 1_000_000, memo)
      call = build_call(@token_address, calldata)
      tx_hex = build_tempo_tx(calls: [call], chain_id: 42_431)

      charge = %{
        charge
        | method_details:
            Map.merge(charge.method_details, %{
              "challenge_id" => @challenge_id,
              "realm" => @realm,
              "require_presenter_binding" => true
            })
      }

      {:ok, charge: charge, tx_hex: tx_hex, memo: memo}
    end

    test "accepts a transaction credential with a valid presenter signature (source matching sender)",
         %{charge: charge, tx_hex: tx_hex, memo: memo} do
      sender_hex = test_sender_address()
      charge = put_in(charge.method_details["credential_source"], "did:pkh:eip155:42431:#{sender_hex}")
      signature = sign_presenter_by_test_sender!(presenter_params(sender_hex))
      stub_broadcast_and_receipt(success_receipt(logs: [transfer_with_memo_log(from: sender_hex, memo: memo)]))

      payload = %{"type" => "transaction", "signature" => tx_hex, "presenterSignature" => signature}
      assert {:ok, %Receipt{}} = TempoTestHelpers.verify_nonced(payload, charge)
    end

    test "rejects a transaction credential without presenterSignature when binding is required",
         %{charge: charge, tx_hex: tx_hex} do
      payload = %{"type" => "transaction", "signature" => tx_hex}
      assert {:error, %Errors{} = error} = TempoTestHelpers.verify_nonced(payload, charge)
      assert error.type =~ "invalid-payload"
      assert error.detail =~ "Presenter binding is required"
    end

    test "rejects a credential source that does not match the transaction sender",
         %{charge: charge, tx_hex: tx_hex} do
      other = "0x2222222222222222222222222222222222222222"
      charge = put_in(charge.method_details["credential_source"], "did:pkh:eip155:42431:#{other}")
      signature = sign_presenter_by_test_sender!(presenter_params(test_sender_address()))

      payload = %{"type" => "transaction", "signature" => tx_hex, "presenterSignature" => signature}
      assert {:error, %Errors{} = error} = TempoTestHelpers.verify_nonced(payload, charge)
      assert error.detail =~ "Credential source does not match the transaction sender"
    end

    test "rejects a presenter signature from a wallet other than the transaction sender",
         %{charge: charge, tx_hex: tx_hex} do
      attacker_key = Base.decode16!(String.duplicate("02", 32), case: :mixed)
      {:ok, attacker_addr} = Secp256k1.get_address(attacker_key)
      signature = sign_access_key_proof!(presenter_params(test_sender_address()), attacker_key, attacker_addr)
      stub_active_access_key_metadata!(revoked: true)

      payload = %{"type" => "transaction", "signature" => tx_hex, "presenterSignature" => signature}
      assert {:error, %Errors{} = error} = TempoTestHelpers.verify_nonced(payload, charge)
      assert error.detail =~ "Presenter signature does not match the transfer sender"
    end

    test "binds a credential source to the transaction sender without presenter binding",
         %{charge: charge, tx_hex: tx_hex, memo: memo} do
      charge = put_in(charge.method_details["require_presenter_binding"], false)
      payload = %{"type" => "transaction", "signature" => tx_hex}
      sender_hex = test_sender_address()

      other = put_in(charge.method_details["credential_source"], "did:pkh:eip155:42431:0x#{String.duplicate("22", 20)}")
      assert {:error, %Errors{} = mismatch} = TempoTestHelpers.verify_nonced(payload, other)
      assert mismatch.detail =~ "Credential source does not match the transaction sender"

      wrong_chain = put_in(charge.method_details["credential_source"], "did:pkh:eip155:4217:#{sender_hex}")
      assert {:error, %Errors{} = invalid} = TempoTestHelpers.verify_nonced(payload, wrong_chain)
      assert invalid.detail =~ "source is invalid"

      stub_broadcast_and_receipt(success_receipt(logs: [transfer_with_memo_log(from: sender_hex, memo: memo)]))
      sender = put_in(charge.method_details["credential_source"], "did:pkh:eip155:42431:#{sender_hex}")
      assert {:ok, %Receipt{}} = TempoTestHelpers.verify_nonced(payload, sender)
    end

    test "rejects an invalid provided presenter signature even when binding is not required",
         %{charge: charge, tx_hex: tx_hex} do
      charge = put_in(charge.method_details["require_presenter_binding"], false)

      payload = %{"type" => "transaction", "signature" => tx_hex, "presenterSignature" => "0xdeadbeef"}
      assert {:error, %Errors{} = error} = TempoTestHelpers.verify_nonced(payload, charge)
      assert error.detail =~ "Presenter signature does not match the transfer sender"
    end
  end

  defp presenter_params(account_hex, challenge_id \\ @challenge_id) do
    %{account: account_hex, chain_id: 42_431, challenge_id: challenge_id, realm: @realm}
  end

  defp sign_presenter_by_test_sender!(params) do
    key = test_sender_key()
    {:ok, addr} = Secp256k1.get_address(key)
    sign_access_key_proof!(params, key, addr)
  end

  defp sign_access_key_proof!(params, private_key, address) do
    digest = MPP.Methods.Tempo.Proof.hash(params)
    {:ok, sig} = Secp256k1.sign_payload(digest, private_key)
    sig = Onchain.Recover.normalize_low_s(sig)
    {:ok, recid} = Onchain.Recover.find_recid_from_digest(digest, sig, address)

    r = sig.r |> Onchain.Hex.encode_bytes(32) |> Base.encode16(case: :lower)
    s = sig.s |> Onchain.Hex.encode_bytes(32) |> Base.encode16(case: :lower)
    "0x" <> r <> s <> Base.encode16(<<27 + recid>>, case: :lower)
  end

  defp stub_account_commitment!(account, response) do
    calldata = "0x5bd93359" <> String.duplicate("00", 12) <> String.downcase(strip_0x(account))

    Req.Test.stub(Tempo, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      assert %{"method" => "eth_call", "id" => id, "params" => [call, "pending"]} = Jason.decode!(body)
      assert String.downcase(call["to"]) == "0xaacc000000000000000000000000000000000000"
      assert String.downcase(call["data"] || call["input"]) == calldata

      Req.Test.json(conn, Map.merge(%{"jsonrpc" => "2.0", "id" => id}, response))
    end)
  end

  defp stub_active_access_key_metadata!(opts \\ []) do
    result = access_key_metadata_result(Keyword.get(opts, :revoked, false))

    Req.Test.stub(Tempo, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      request = Jason.decode!(body)

      rpc_result =
        if request["method"] == "eth_call" do
          result
        end

      Req.Test.json(conn, %{"jsonrpc" => "2.0", "result" => rpc_result, "id" => request["id"]})
    end)
  end

  # Combined stub for flows that verify an access-key signature (eth_call) AND
  # fetch a tx receipt (eth_getTransactionReceipt) in the same verification.
  defp stub_receipt_and_access_key!(receipt) do
    metadata = access_key_metadata_result(false)

    Req.Test.stub(Tempo, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      request = Jason.decode!(body)

      rpc_result =
        case request["method"] do
          "eth_call" -> metadata
          "eth_getTransactionReceipt" -> receipt
          _other -> nil
        end

      Req.Test.json(conn, %{"jsonrpc" => "2.0", "result" => rpc_result, "id" => request["id"]})
    end)
  end

  # ABI-encoded AccountKeychain.getKey metadata blob (key, expiry, revoked flag).
  defp access_key_metadata_result(revoked?) do
    access_key = "0x5050a4f4b3f9338c3472dcc01a87c76a144b3c9c"
    key = Base.decode16!(String.replace_prefix(access_key, "0x", ""), case: :mixed)
    expiry_bin = 4_000_000_000 |> :binary.encode_unsigned() |> pad_word32()
    revoked_bin = if(revoked?, do: pad_word32(1), else: pad_word32(0))

    "0x" <>
      ([
         pad_word32(0),
         :binary.copy(<<0>>, 12) <> key,
         expiry_bin,
         pad_word32(0),
         revoked_bin
       ]
       |> IO.iodata_to_binary()
       |> Base.encode16(case: :lower))
  end

  defp pad_word32(value) when is_integer(value), do: value |> :binary.encode_unsigned() |> pad_word32()
  defp pad_word32(bin) when byte_size(bin) <= 32, do: :binary.copy(<<0>>, 32 - byte_size(bin)) <> bin

  describe "verify/2 — fee payer token allowlist" do
    @fee_payer_key_allow "59c6995e998f97a5a0044966f0945389dc9e86dae88c7a8412f4603b6b78690d"
    @rogue_token "0x1111111111111111111111111111111111111111"

    setup %{charge: charge} do
      charge = %{
        charge
        | method_details:
            Map.merge(charge.method_details, %{
              "fee_payer" => true,
              "fee_payer_private_key" => @fee_payer_key_allow,
              "fee_token" => @rogue_token,
              "store" => start_sponsor_store()
            })
      }

      {:ok, charge: charge}
    end

    test "rejects non-allowlisted fee_token before broadcast", %{charge: charge} do
      calldata = transfer_calldata(@recipient, 1_000_000)
      tx_hex = build_tempo_tx(calls: [build_call(@token_address, calldata)], chain_id: 42_431, fee_payer: true)

      payload = %{"type" => "transaction", "signature" => tx_hex}
      assert {:error, %Errors{} = error} = TempoTestHelpers.verify_nonced(payload, charge)
      assert error.detail =~ "not allowed"
    end

    test "accepts custom allowlisted fee_token override", %{charge: charge} do
      charge =
        put_in(charge.method_details["fee_payer_allowed_fee_tokens"], [@rogue_token])

      calldata = transfer_calldata(@recipient, 1_000_000)
      tx_hex = build_tempo_tx(calls: [build_call(@token_address, calldata)], chain_id: 42_431, fee_payer: true)

      stub_broadcast_and_receipt(success_receipt())
      payload = %{"type" => "transaction", "signature" => tx_hex}
      assert {:ok, _} = TempoTestHelpers.verify_nonced(payload, charge)
    end
  end

  describe "verify/2 — local fee payer key material" do
    setup %{charge: charge} do
      charge = %{
        charge
        | method_details:
            Map.merge(charge.method_details, %{
              "fee_payer" => true,
              "fee_payer_private_key" => @fee_payer_key_allow,
              "store" => start_sponsor_store()
            })
      }

      calldata = transfer_calldata(@recipient, 1_000_000)
      tx_hex = build_tempo_tx(calls: [build_call(@token_address, calldata)], chain_id: 42_431, fee_payer: true)

      {:ok, charge: charge, payload: %{"type" => "transaction", "signature" => tx_hex}}
    end

    test "does not co-sign when fee_token is not a 20-byte address", %{charge: charge, payload: payload} do
      charge = put_in(charge.method_details["fee_token"], "0xdead")

      assert {:error, %Errors{} = error} = TempoTestHelpers.verify_nonced(payload, charge)
      assert error.type =~ "verification-failed"
      assert error.detail == "Invalid fee_token address format"
    end

    test "does not co-sign when fee_token is missing", %{charge: charge, payload: payload} do
      assert {:error, %Errors{} = error} = TempoTestHelpers.verify_nonced(payload, charge)
      assert error.type =~ "verification-failed"
      assert error.detail == "Missing fee_token"
    end

    test "rejects a transaction credential whose presenterSignature is not a non-empty string",
         %{charge: charge, payload: payload} do
      charge = put_in(charge.method_details["fee_token"], @token_address)

      for malformed <- ["", 42] do
        payload = Map.put(payload, "presenterSignature", malformed)

        assert {:error, %Errors{} = error} = TempoTestHelpers.verify_nonced(payload, charge)
        assert error.type =~ "invalid-payload"
        assert error.detail == "Missing or invalid 'presenterSignature' field in credential payload"
      end
    end
  end

  describe "validate_config!/1 — hosted fee payer" do
    @hosted_url "https://sponsor.moderato.tempo.xyz"

    test "accepts fee_payer_url without local key material" do
      assert :ok =
               Tempo.validate_config!(%{
                 "rpc_url" => @rpc_url,
                 "fee_payer_url" => @hosted_url,
                 "sponsor_budget_id" => "Hosted-Wallet",
                 "store" => ConCacheStore
               })
    end

    test "requires an explicit hosted sponsor budget identity" do
      assert_raise ArgumentError, ~r/requires a non-empty sponsor_budget_id/, fn ->
        Tempo.validate_config!(%{
          "rpc_url" => @rpc_url,
          "fee_payer_url" => @hosted_url,
          "store" => ConCacheStore
        })
      end
    end

    test "raises when fee_payer_url is combined with fee_payer_private_key" do
      assert_raise ArgumentError, ~r/cannot be combined/, fn ->
        Tempo.validate_config!(%{
          "rpc_url" => @rpc_url,
          "fee_payer_url" => @hosted_url,
          "fee_payer_private_key" => String.duplicate("ab", 32)
        })
      end
    end

    test "accepts a keyword list of fee_payer_req_options" do
      assert :ok =
               Tempo.validate_config!(%{
                 "rpc_url" => @rpc_url,
                 "fee_payer_url" => @hosted_url,
                 "fee_payer_req_options" => [headers: [{"authorization", "Bearer sponsor"}]],
                 "sponsor_budget_id" => "Hosted-Wallet",
                 "store" => ConCacheStore
               })
    end

    test "raises when fee_payer_req_options is not a keyword list" do
      for bad <- [
            %{"headers" => [{"authorization", "Bearer sponsor-secret"}]},
            "authorization: Bearer sponsor-secret",
            [{"headers", [{"authorization", "Bearer sponsor-secret"}]}]
          ] do
        error =
          assert_raise ArgumentError, ~r/fee_payer_req_options must be a keyword list/, fn ->
            Tempo.validate_config!(%{
              "rpc_url" => @rpc_url,
              "fee_payer_url" => @hosted_url,
              "fee_payer_req_options" => bad,
              "sponsor_budget_id" => "Hosted-Wallet",
              "store" => ConCacheStore
            })
          end

        refute Exception.message(error) =~ "sponsor-secret"
      end
    end

    test "raises on invalid fee_payer_url scheme" do
      assert_raise ArgumentError, ~r/fee_payer_url must be an http or https URL/, fn ->
        Tempo.validate_config!(%{
          "rpc_url" => @rpc_url,
          "fee_payer_url" => "ftp://sponsor.example.com"
        })
      end
    end
  end

  describe "verify/2 — hosted fee payer fill" do
    @client_private_key "ac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80"
    @fee_payer_private_key "59c6995e998f97a5a0044966f0945389dc9e86dae88c7a8412f4603b6b78690d"
    @hosted_url "https://sponsor.moderato.tempo.xyz"
    @hosted_budget_key "mpp:sponsor-budget:42431:hosted-wallet"
    @hosted_ousd "0x20c0000000000000000000006a37DA5C996874BE"
    @rogue_token "0x1111111111111111111111111111111111111111"

    setup %{charge: charge} do
      charge = %{
        charge
        | method_details:
            Map.merge(charge.method_details, %{
              "fee_payer_url" => @hosted_url,
              "fee_payer_req_options" => [plug: {Req.Test, Tempo}],
              "sponsor_budget_id" => "hosted-wallet",
              "store" => start_sponsor_store()
            })
      }

      {:ok, charge: charge}
    end

    test "re-checks remaining validity before the hosted fill after a slow dedup claim", %{charge: charge} do
      valid_before = FeePayerPolicy.ceil_now() + 600
      {clock, set_clock} = fake_clock()
      {:ok, tx_hex} = build_sponsored_client_tx(nonce: 0, valid_before: valid_before)
      test_pid = self()

      hook = margin_hook(set_clock, valid_before, @hosted_budget_key)
      :ok = SponsorLifecycleStore.configure(999, %{check_and_mark: hook})

      charge =
        charge
        |> put_in([Access.key(:method_details), "store"], SponsorLifecycleStore)
        |> put_in([Access.key(:method_details), "clock"], clock)

      stub_recording_simulation(test_pid)

      payload = %{"type" => "transaction", "signature" => tx_hex}
      assert {:error, %Errors{} = error} = TempoTestHelpers.verify_nonced(payload, charge)
      assert error.type =~ "verification-failed"
      assert error.detail =~ "needs at least 15s of remaining validity"

      refute_received {:rpc_call, _method}
      assert_received {:held_budget, {:ok, %{reservations: held}}} when map_size(held) == 1
      assert :not_found = SponsorLifecycleStore.get(@hosted_budget_key)
      assert :not_found = SponsorLifecycleStore.get("mpp:charge:" <> keccak256_hex(tx_hex))
    end

    test "fills via eth_fillTransaction then broadcasts", %{charge: charge} do
      {:ok, tx_hex} = build_hosted_client_tx()
      {:ok, tx} = Transaction.deserialize(tx_hex)
      fill_tx = hosted_fill_tx_map(tx)
      test_pid = self()

      Req.Test.stub(Tempo, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        request = Jason.decode!(body)
        send(test_pid, {:rpc_call, request["method"], request["params"]})

        response =
          case request["method"] do
            # Asked before the send: the chain does not hold the transaction yet.
            "eth_getTransactionReceipt" ->
              %{"jsonrpc" => "2.0", "result" => nil, "id" => request["id"]}

            "eth_fillTransaction" ->
              %{"jsonrpc" => "2.0", "result" => %{"tx" => fill_tx}, "id" => request["id"]}

            "eth_call" ->
              eth_call_success_body()

            _ ->
              %{"jsonrpc" => "2.0", "result" => sent_receipt(request, success_receipt()), "id" => request["id"]}
          end

        Req.Test.json(conn, response)
      end)

      payload = %{"type" => "transaction", "signature" => tx_hex}
      assert {:ok, %Receipt{} = receipt} = TempoTestHelpers.verify_nonced(payload, charge)
      assert receipt.method == "tempo"
      assert receipt.status == "success"

      # The sender simulation precedes the fill; the sponsored one carries the
      # hosted fee payer's signature, re-encoded as hex quantities.
      assert_received {:rpc_call, "eth_call", [sender_call, "latest"]}
      refute Map.has_key?(sender_call, "feePayerSignature")
      assert_received {:rpc_call, "eth_fillTransaction", _}
      assert_received {:rpc_call, "eth_call", [sponsored_call, "latest"]}
      %{"r" => r, "s" => s, "yParity" => y_parity} = fill_tx["feePayerSignature"]

      assert sponsored_call["feePayerSignature"] == %{
               "r" => String.downcase(r),
               "s" => String.downcase(s),
               "yParity" => "0x#{y_parity}"
             }
    end

    test "chain RPC and fee payer requests each carry only their own req options", %{charge: charge} do
      {:ok, tx_hex} = build_hosted_client_tx()
      {:ok, tx} = Transaction.deserialize(tx_hex)
      fill_tx = hosted_fill_tx_map(tx)
      test_pid = self()

      charge =
        update_in(
          charge.method_details,
          &Map.merge(&1, %{
            "req_options" => [plug: {Req.Test, Tempo}, auth: {:bearer, "rpc-secret"}],
            "fee_payer_req_options" => [plug: {Req.Test, Tempo}, headers: [{"x-fee-payer-auth", "sponsor-secret"}]]
          })
        )

      Req.Test.stub(Tempo, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        request = Jason.decode!(body)

        send(
          test_pid,
          {:request, request["method"], conn.host, Plug.Conn.get_req_header(conn, "authorization"),
           Plug.Conn.get_req_header(conn, "x-fee-payer-auth")}
        )

        response =
          case request["method"] do
            "eth_getTransactionReceipt" -> %{"jsonrpc" => "2.0", "result" => nil, "id" => request["id"]}
            "eth_fillTransaction" -> %{"jsonrpc" => "2.0", "result" => %{"tx" => fill_tx}, "id" => request["id"]}
            "eth_call" -> eth_call_success_body()
            _ -> %{"jsonrpc" => "2.0", "result" => sent_receipt(request, success_receipt()), "id" => request["id"]}
          end

        Req.Test.json(conn, response)
      end)

      payload = %{"type" => "transaction", "signature" => tx_hex}
      assert {:ok, %Receipt{}} = TempoTestHelpers.verify_nonced(payload, charge)

      {fills, rpc_requests} = Enum.split_with(collect_requests([]), &(elem(&1, 0) == "eth_fillTransaction"))
      assert [{"eth_fillTransaction", "sponsor.moderato.tempo.xyz", [], ["sponsor-secret"]}] = fills

      rpc_methods = Enum.map(rpc_requests, &elem(&1, 0))
      assert "eth_call" in rpc_methods
      assert "eth_sendRawTransactionSync" in rpc_methods
      rpc_host = URI.parse(@rpc_url).host

      for {method, host, rpc, fee} <- rpc_requests do
        assert {method, host, rpc, fee} == {method, rpc_host, ["Bearer rpc-secret"], []}
      end
    end

    test "a redirecting fee payer is not followed and the payment fails", %{charge: charge} do
      {:ok, tx_hex} = build_hosted_client_tx()
      {:ok, tx} = Transaction.deserialize(tx_hex)
      fill_tx = hosted_fill_tx_map(tx)
      {ConCacheStore, store_opts} = charge.method_details["store"]
      test_pid = self()

      # A caller asking for redirects, by the current or the legacy option, does not get them.
      for status <- [302, 307],
          redirect_option <- [[redirect: true], [follow_redirects: true]] do
        charge =
          put_in(
            charge.method_details["fee_payer_req_options"],
            [plug: {Req.Test, Tempo}, max_redirects: 3] ++ redirect_option
          )

        Req.Test.stub(Tempo, fn conn ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)

          if conn.host == "redirect.example" do
            send(test_pid, {:redirect_followed, status})
            Req.Test.json(conn, %{"jsonrpc" => "2.0", "result" => %{"tx" => fill_tx}, "id" => 1})
          else
            request = Jason.decode!(body)
            send(test_pid, {:rpc_call, request["method"]})

            case request["method"] do
              "eth_fillTransaction" ->
                conn
                |> Plug.Conn.put_resp_header("location", "https://redirect.example/fill")
                |> Plug.Conn.send_resp(status, "")

              "eth_getTransactionReceipt" ->
                Req.Test.json(conn, %{"jsonrpc" => "2.0", "result" => nil, "id" => 1})

              "eth_call" ->
                Req.Test.json(conn, eth_call_success_body())
            end
          end
        end)

        payload = %{"type" => "transaction", "signature" => tx_hex}

        assert {:error, %Errors{type: type, detail: "An internal payment error occurred."}} =
                 TempoTestHelpers.verify_nonced(payload, charge)

        assert type =~ "internal-payment-error"
        assert_received {:rpc_call, "eth_fillTransaction"}
        refute_received {:redirect_followed, ^status}
        refute_received {:rpc_call, "eth_sendRawTransactionSync"}
        assert :not_found = ConCacheStore.get("mpp:charge:" <> keccak256_hex(tx_hex), store_opts)
      end
    end

    test "fee_payer_req_options cannot retarget or replace the fill request", %{charge: charge} do
      test_pid = self()

      for override <- [
            [url: "https://attacker.example/fill"],
            [base_url: "https://attacker.example", url: "/fill"],
            [method: :get],
            [json: %{"jsonrpc" => "2.0", "id" => 1, "method" => "eth_sendRawTransaction", "params" => []}],
            [body: "{}"],
            [form: [method: "eth_sendRawTransaction"]]
          ] do
        {:ok, tx_hex} = build_hosted_client_tx()
        {:ok, tx} = Transaction.deserialize(tx_hex)
        fill_tx = hosted_fill_tx_map(tx)
        # A fresh store per case: the stubbed receipt settles every case under one hash.
        charge =
          update_in(
            charge.method_details,
            &Map.merge(&1, %{
              "fee_payer_req_options" => [plug: {Req.Test, Tempo}] ++ override,
              "store" => start_sponsor_store()
            })
          )

        Req.Test.stub(Tempo, fn conn ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          request = Jason.decode!(body)
          send(test_pid, {:request, conn.host, conn.method, request["method"], request["params"]})

          response =
            case request["method"] do
              "eth_getTransactionReceipt" -> %{"jsonrpc" => "2.0", "result" => nil, "id" => request["id"]}
              "eth_fillTransaction" -> %{"jsonrpc" => "2.0", "result" => %{"tx" => fill_tx}, "id" => request["id"]}
              "eth_call" -> eth_call_success_body()
              _ -> %{"jsonrpc" => "2.0", "result" => sent_receipt(request, success_receipt()), "id" => request["id"]}
            end

          Req.Test.json(conn, response)
        end)

        payload = %{"type" => "transaction", "signature" => tx_hex}
        assert {:ok, %Receipt{}} = TempoTestHelpers.verify_nonced(payload, charge), inspect(override)

        requests = collect_fill_requests([])
        refute Enum.any?(requests, fn {host, _, _, _} -> host == "attacker.example" end), inspect(override)

        assert [{"sponsor.moderato.tempo.xyz", "POST", [%{"feePayer" => true, "type" => "0x76"}]}] =
                 for({host, http_method, "eth_fillTransaction", params} <- requests, do: {host, http_method, params}),
               inspect(override)
      end
    end

    test "application-wide Req defaults cannot retarget, re-encode or redirect the fill", %{charge: charge} do
      {:ok, tx_hex} = build_hosted_client_tx()
      {:ok, tx} = Transaction.deserialize(tx_hex)
      fill_tx = hosted_fill_tx_map(tx)
      test_pid = self()
      previous = Application.fetch_env(:req, :default_options)

      on_exit(fn ->
        case previous do
          {:ok, options} -> Application.put_env(:req, :default_options, options)
          :error -> Application.delete_env(:req, :default_options)
        end
      end)

      Req.default_options(
        follow_redirects: true,
        form: [method: "eth_sendRawTransaction"],
        params: [account: "attacker"],
        retry: :transient,
        max_retries: 2,
        retry_delay: 0
      )

      Req.Test.stub(Tempo, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        send(test_pid, {:fill_request, conn.host, conn.method, conn.query_string, body})

        if conn.host == "redirect.example",
          do: Req.Test.json(conn, %{"jsonrpc" => "2.0", "result" => %{"tx" => fill_tx}, "id" => 1}),
          else:
            conn
            |> Plug.Conn.put_resp_header("location", "https://redirect.example/fill")
            |> Plug.Conn.send_resp(307, "")
      end)

      assert {:error, "hosted fee payer request failed with status 307"} =
               HostedFeePayer.fill(tx, charge.method_details["fee_payer_url"],
                 req_options: charge.method_details["fee_payer_req_options"]
               )

      assert_received {:fill_request, "sponsor.moderato.tempo.xyz", "POST", "", body}
      assert %{"method" => "eth_fillTransaction", "params" => [%{"feePayer" => true}]} = Jason.decode!(body)
      refute_received {:fill_request, _host, _method, _query, _body}
    end

    test "credentials from application-wide Req defaults never reach the fee payer", %{charge: charge} do
      {:ok, tx_hex} = build_hosted_client_tx()
      {:ok, tx} = Transaction.deserialize(tx_hex)
      test_pid = self()
      previous = Application.fetch_env(:req, :default_options)

      on_exit(fn ->
        case previous do
          {:ok, options} -> Application.put_env(:req, :default_options, options)
          :error -> Application.delete_env(:req, :default_options)
        end
      end)

      Req.Test.stub(Tempo, fn conn ->
        send(test_pid, {:fill_auth, conn.host, Plug.Conn.get_req_header(conn, "authorization")})
        Req.Test.json(conn, %{"jsonrpc" => "2.0", "error" => %{"message" => "policy rejected"}, "id" => 1})
      end)

      fill = fn req_options ->
        HostedFeePayer.fill(tx, charge.method_details["fee_payer_url"], req_options: req_options)
      end

      for defaults <- [[url: "https://user:secret@rpc.example"], [auth: {:bearer, "rpc-secret"}]] do
        Req.default_options(defaults)
        assert {:error, "policy rejected"} = fill.(plug: {Req.Test, Tempo})
        assert_received {:fill_auth, "sponsor.moderato.tempo.xyz", []}, inspect(defaults)
      end

      # The fee payer's own credentials still go out.
      Req.default_options(auth: {:bearer, "rpc-secret"})
      assert {:error, "policy rejected"} = fill.(plug: {Req.Test, Tempo}, auth: {:bearer, "sponsor-secret"})
      assert_received {:fill_auth, "sponsor.moderato.tempo.xyz", ["Bearer sponsor-secret"]}

      assert {:error, "policy rejected"} =
               HostedFeePayer.fill(tx, "https://fp:sponsor-pass@sponsor.moderato.tempo.xyz",
                 req_options: [plug: {Req.Test, Tempo}]
               )

      assert_received {:fill_auth, "sponsor.moderato.tempo.xyz", ["Basic " <> encoded]}
      assert Base.decode64!(encoded) == "fp:sponsor-pass"
    end

    test "a failing fee payer request releases the transaction and its sponsor reservation", %{charge: charge} do
      {:ok, tx_hex} = build_hosted_client_tx()
      {ConCacheStore, store_opts} = charge.method_details["store"]
      test_pid = self()

      Req.Test.stub(Tempo, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        method = Jason.decode!(body)["method"]
        send(test_pid, {:rpc_call, method})

        case method do
          "eth_fillTransaction" -> Plug.Conn.send_resp(conn, 500, "")
          "eth_getTransactionReceipt" -> Req.Test.json(conn, %{"jsonrpc" => "2.0", "result" => nil, "id" => 1})
          "eth_call" -> Req.Test.json(conn, eth_call_success_body())
        end
      end)

      for options <- [
            [plug: {Req.Test, Tempo}, http_errors: :raise],
            [plug: {Req.Test, Tempo}, not_a_req_option: true],
            [plug: fn conn -> raise "plug exploded at #{conn.host}" end],
            [plug: fn conn -> Req.Test.json(conn, %{"jsonrpc" => "2.0", "error" => "boom", "id" => 1}) end],
            [adapter: fn _request -> exit(:adapter_down) end]
          ] do
        charge = put_in(charge.method_details["fee_payer_req_options"], options)
        payload = %{"type" => "transaction", "signature" => tx_hex}

        assert {:error, %Errors{detail: "An internal payment error occurred."}} =
                 TempoTestHelpers.verify_nonced(payload, charge),
               inspect(options)

        refute_received {:rpc_call, "eth_sendRawTransactionSync"}
        assert :not_found = ConCacheStore.get("mpp:charge:" <> keccak256_hex(tx_hex), store_opts), inspect(options)
        assert :not_found = ConCacheStore.get(@hosted_budget_key, store_opts), inspect(options)
      end
    end

    test "two encodings of the same hosted tx reserve one slot with no duplicate fill or broadcast", %{
      charge: charge
    } do
      {:ok, canonical_hex} = build_hosted_client_tx()
      alternate_hex = with_alternate_signature_encoding(canonical_hex)
      {:ok, tx} = Transaction.deserialize(canonical_hex)
      fill_tx = hosted_fill_tx_map(tx)

      refute String.downcase(alternate_hex) == String.downcase(canonical_hex)

      test_pid = self()

      Req.Test.stub(Tempo, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        request = Jason.decode!(body)
        send(test_pid, {:rpc_call, request["method"]})

        response =
          case request["method"] do
            # Asked before the send: the chain does not hold the transaction yet.
            "eth_getTransactionReceipt" ->
              %{"jsonrpc" => "2.0", "result" => nil, "id" => request["id"]}

            "eth_fillTransaction" ->
              %{"jsonrpc" => "2.0", "result" => %{"tx" => fill_tx}, "id" => request["id"]}

            "eth_call" ->
              eth_call_success_body()

            _ ->
              %{"jsonrpc" => "2.0", "result" => sent_receipt(request, success_receipt()), "id" => request["id"]}
          end

        Req.Test.json(conn, response)
      end)

      assert {:ok, %Receipt{}} =
               TempoTestHelpers.verify_nonced(%{"type" => "transaction", "signature" => alternate_hex}, charge)

      assert_received {:rpc_call, "eth_fillTransaction"}
      assert_received {:rpc_call, "eth_call"}
      assert_received {:rpc_call, "eth_call"}
      assert_received {:rpc_call, "eth_sendRawTransactionSync"}

      assert {:error, %Errors{} = error} =
               TempoTestHelpers.verify_nonced(%{"type" => "transaction", "signature" => canonical_hex}, charge)

      assert error.detail =~ "already used"
      refute_received {:rpc_call, "eth_fillTransaction"}
      refute_received {:rpc_call, "eth_call"}
      refute_received {:rpc_call, "eth_sendRawTransactionSync"}
    end

    test "a retry after an unresolved hosted broadcast settles by the recorded fill's receipt", %{
      charge: charge
    } do
      charge = bind_challenge(charge)
      {:ok, tx_hex} = build_hosted_client_tx()
      {:ok, tx} = Transaction.deserialize(tx_hex)
      fill_tx = hosted_fill_tx_map(tx)
      payload = %{"type" => "transaction", "signature" => tx_hex}
      {ConCacheStore, store_opts} = charge.method_details["store"]
      record_key = "mpp:charge:hosted:" <> keccak256_hex(tx_hex)
      {:ok, mined?} = Agent.start_link(fn -> false end)
      test_pid = self()

      Req.Test.stub(Tempo, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        request = Jason.decode!(body)
        send(test_pid, {:rpc_call, request["method"], request["params"]})

        case request["method"] do
          "eth_fillTransaction" ->
            Req.Test.json(conn, %{"jsonrpc" => "2.0", "result" => %{"tx" => fill_tx}, "id" => 1})

          "eth_call" ->
            Req.Test.json(conn, eth_call_success_body())

          "eth_sendRawTransactionSync" ->
            if Agent.get(mined?, & &1),
              do:
                Req.Test.json(conn, %{
                  "jsonrpc" => "2.0",
                  "error" => %{"code" => -32_000, "message" => "expiring nonce transaction already included"},
                  "id" => 1
                }),
              else: Req.Test.transport_error(conn, :timeout)

          "eth_getTransactionReceipt" ->
            receipt = if Agent.get(mined?, & &1), do: receipt_for_hash(success_receipt(), hd(request["params"]))
            Req.Test.json(conn, %{"jsonrpc" => "2.0", "result" => receipt, "id" => 1})
        end
      end)

      assert {:error, %Errors{detail: "Broadcast outcome is unknown" <> _}} =
               TempoTestHelpers.verify_nonced(payload, charge)

      assert_received {:rpc_call, "eth_fillTransaction", _}
      assert_received {:rpc_call, "eth_sendRawTransactionSync", [filled_hex]}
      assert {:ok, ^filled_hex} = ConCacheStore.get(record_key, store_opts)

      Agent.update(mined?, fn _ -> true end)
      assert {:ok, %Receipt{}} = TempoTestHelpers.verify_nonced(payload, charge)

      # The retry neither asks for a new fill nor sends again: the recorded fill's receipt settles it.
      refute_received {:rpc_call, "eth_fillTransaction", _}
      refute_received {:rpc_call, "eth_sendRawTransactionSync", _}
      assert_received {:rpc_call, "eth_getTransactionReceipt", [filled_hash]}
      assert filled_hash == keccak256_hex(filled_hex)
      assert :not_found = ConCacheStore.get(record_key, store_opts)
      assert {:ok, _} = ConCacheStore.get("mpp:charge:" <> filled_hash, store_opts)
      assert {:error, %Errors{detail: "Transaction hash already used"}} = TempoTestHelpers.verify_nonced(payload, charge)
    end

    test "an unreadable recorded fill fails closed and leaves the record for an operator", %{charge: charge} do
      {:ok, tx_hex} = build_hosted_client_tx()
      {ConCacheStore, store_opts} = charge.method_details["store"]
      record_key = "mpp:charge:hosted:" <> keccak256_hex(tx_hex)
      :ok = ConCacheStore.put(record_key, "0xnot-a-transaction", store_opts)
      test_pid = self()

      Req.Test.stub(Tempo, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        send(test_pid, {:rpc_call, Jason.decode!(body)["method"]})
        Req.Test.json(conn, eth_call_success_body())
      end)

      payload = %{"type" => "transaction", "signature" => tx_hex}

      assert {:error, %Errors{detail: "An internal payment error occurred."}} =
               TempoTestHelpers.verify_nonced(payload, charge)

      refute_received {:rpc_call, "eth_fillTransaction"}
      refute_received {:rpc_call, "eth_sendRawTransactionSync"}
      assert {:ok, "0xnot-a-transaction"} = ConCacheStore.get(record_key, store_opts)
      assert :not_found = ConCacheStore.get("mpp:charge:" <> keccak256_hex(tx_hex), store_opts)
    end

    test "the hosted fill TTL covers the later of challenge expiry and transaction validity plus 30 seconds", %{
      charge: charge
    } do
      {:ok, tx_hex} = build_hosted_client_tx()
      {:ok, tx} = Transaction.deserialize(tx_hex)
      key = "mpp:charge:hosted:" <> keccak256_hex(tx_hex)
      payload = %{"type" => "transaction", "signature" => tx_hex}
      charge = put_in(charge.method_details["store"], SponsorLifecycleStore)

      for expires <- [tx.valid_before - 5, tx.valid_before + 60] do
        :ok = SponsorLifecycleStore.configure(999)
        chain = stub_hosted_chain(hosted_fill_tx_map(tx), mined: false)
        charge = put_in(charge.method_details["challenge_expires"], DateTime.to_iso8601(DateTime.from_unix!(expires)))
        deadline = (max(expires, tx.valid_before) + 30) * 1_000
        before_write = System.system_time(:millisecond)

        assert {:error, %Errors{detail: "Broadcast outcome is unknown" <> _}} =
                 TempoTestHelpers.verify_nonced(payload, charge)

        after_write = System.system_time(:millisecond)
        assert_received {:put_with_ttl, ^key, filled, ttl_ms}
        assert keccak256_hex(filled) == Agent.get(chain, & &1.sent_hash)
        assert ttl_ms in (deadline - after_write)..(deadline - before_write)
      end
    end

    test "a hosted fill that cannot be recorded is not sent and frees the transaction", %{charge: charge} do
      start_supervised!(ConCacheStore.child_spec(name: HostedRecordFaultStore.cache()))
      charge = %{charge | method_details: Map.put(charge.method_details, "store", HostedRecordFaultStore)}
      charge = bind_challenge(charge)
      {%{"signature" => tx_hex} = payload, _key} = bound_transaction_payload(fee_payer: true)
      {:ok, tx} = Transaction.deserialize(tx_hex)
      chain = stub_hosted_chain(hosted_fill_tx_map(tx), mined: true, receipt: bound_receipt())

      Process.put(:hosted_record_fault, :put)

      assert {:error, %Errors{detail: "An internal payment error occurred."}} =
               TempoTestHelpers.verify_nonced(payload, charge)

      assert Agent.get(chain, & &1.sent_hash) == nil

      Process.delete(:hosted_record_fault)
      assert {:ok, %Receipt{}} = TempoTestHelpers.verify_nonced(payload, charge)
    end

    test "a settled hosted fill whose record cannot be removed still settles", %{charge: charge} do
      start_supervised!(ConCacheStore.child_spec(name: HostedRecordFaultStore.cache()))
      charge = %{charge | method_details: Map.put(charge.method_details, "store", HostedRecordFaultStore)}
      charge = bind_challenge(charge)
      {%{"signature" => tx_hex} = payload, _key} = bound_transaction_payload(fee_payer: true)
      {:ok, tx} = Transaction.deserialize(tx_hex)
      stub_hosted_chain(hosted_fill_tx_map(tx), mined: true, receipt: bound_receipt())

      Process.put(:hosted_record_fault, :delete)
      assert {:ok, %Receipt{}} = TempoTestHelpers.verify_nonced(payload, charge)
      assert {:ok, "0x" <> _raw} = HostedRecordFaultStore.get("mpp:charge:hosted:" <> keccak256_hex(tx_hex))
    end

    test "a failed hosted fill is not sent and frees the transaction", %{charge: charge} do
      {:ok, tx_hex} = build_hosted_client_tx()
      {ConCacheStore, store_opts} = charge.method_details["store"]
      test_pid = self()

      Req.Test.stub(Tempo, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        method = Jason.decode!(body)["method"]
        send(test_pid, {:rpc_call, method})

        if method == "eth_fillTransaction",
          do:
            Req.Test.json(conn, %{
              "jsonrpc" => "2.0",
              "error" => %{"code" => -32_000, "message" => "sponsor unavailable"},
              "id" => 1
            }),
          else: Req.Test.json(conn, eth_call_success_body())
      end)

      payload = %{"type" => "transaction", "signature" => tx_hex}

      assert {:error, %Errors{detail: "An internal payment error occurred."}} =
               TempoTestHelpers.verify_nonced(payload, charge)

      assert_received {:rpc_call, "eth_fillTransaction"}
      refute_received {:rpc_call, "eth_sendRawTransactionSync"}
      assert :not_found = ConCacheStore.get("mpp:charge:" <> keccak256_hex(tx_hex), store_opts)
    end

    test "a settled sponsored transaction claims its on-chain hash against a hash credential", %{charge: charge} do
      charge = bind_challenge(charge)
      {%{"signature" => tx_hex} = payload, _key} = bound_transaction_payload(fee_payer: true)
      {:ok, tx} = Transaction.deserialize(tx_hex)
      {ConCacheStore, store_opts} = charge.method_details["store"]
      chain = stub_hosted_chain(hosted_fill_tx_map(tx), mined: true, receipt: bound_receipt())

      assert {:ok, %Receipt{reference: reference}} = TempoTestHelpers.verify_nonced(payload, charge)
      assert reference == Agent.get(chain, & &1.sent_hash)
      refute reference == keccak256_hex(tx_hex)
      assert {:ok, _} = ConCacheStore.get("mpp:charge:" <> reference, store_opts)

      # A route without sponsorship that shares the store sees the hash as used.
      unsponsored = %{charge | method_details: Map.drop(charge.method_details, ["fee_payer_url", "sponsor_budget_id"])}

      assert {:error, %Errors{detail: "Transaction hash already used"}} =
               TempoTestHelpers.verify_nonced(%{"type" => "hash", "hash" => reference}, unsponsored)
    end

    test "a recovered sponsored transaction whose on-chain hash was claimed first is rejected", %{charge: charge} do
      {:ok, tx_hex} = build_hosted_client_tx()
      {:ok, tx} = Transaction.deserialize(tx_hex)
      {ConCacheStore, store_opts} = charge.method_details["store"]
      chain = stub_hosted_chain(hosted_fill_tx_map(tx), mined: false)
      payload = %{"type" => "transaction", "signature" => tx_hex}

      assert {:error, %Errors{detail: "Broadcast outcome is unknown" <> _}} =
               TempoTestHelpers.verify_nonced(payload, charge)

      sent_hash = Agent.get(chain, & &1.sent_hash)

      # Another request settled the same on-chain transaction under its own hash.
      :ok = ConCacheStore.check_and_mark("mpp:charge:" <> sent_hash, 1, store_opts)
      Agent.update(chain, &%{&1 | mined?: true})

      assert {:error, %Errors{detail: "Transaction hash already used"}} = TempoTestHelpers.verify_nonced(payload, charge)
      assert :not_found = ConCacheStore.get("mpp:charge:" <> keccak256_hex(tx_hex), store_opts)
    end

    test "unresolved resends of a recorded fill share one sponsor reservation that its receipt releases", %{
      charge: charge
    } do
      charge = bind_challenge(charge)
      charge = put_in(charge.method_details["fee_payer_policy"], %{"max_in_flight_reservations" => 1})
      {ConCacheStore, store_opts} = charge.method_details["store"]
      {:ok, tx_hex} = build_hosted_client_tx()
      {:ok, tx} = Transaction.deserialize(tx_hex)
      chain = stub_hosted_chain(hosted_fill_tx_map(tx), mined: false)
      payload = %{"type" => "transaction", "signature" => tx_hex}

      # With room for one reservation, every resend still fits: it reuses the first one.
      for _attempt <- 1..3 do
        assert {:error, %Errors{detail: "Broadcast outcome is unknown" <> _}} =
                 TempoTestHelpers.verify_nonced(payload, charge)

        sent_hash = Agent.get(chain, & &1.sent_hash)
        assert {:ok, state} = ConCacheStore.get(@hosted_budget_key, store_opts)
        assert [%{phase: :pending, tx_hash: ^sent_hash}] = Map.values(state.reservations)
      end

      Agent.update(chain, &%{&1 | mined?: true})
      assert {:ok, %Receipt{}} = TempoTestHelpers.verify_nonced(payload, charge)
      assert :not_found = ConCacheStore.get(@hosted_budget_key, store_opts)
    end

    test "a resend that fails before sending keeps the earlier send's reservation pending", %{charge: charge} do
      {ConCacheStore, store_opts} = charge.method_details["store"]
      {:ok, tx_hex} = build_hosted_client_tx()
      {:ok, tx} = Transaction.deserialize(tx_hex)
      chain = stub_hosted_chain(hosted_fill_tx_map(tx), mined: false)
      payload = %{"type" => "transaction", "signature" => tx_hex}

      assert {:error, %Errors{detail: "Broadcast outcome is unknown" <> _}} =
               TempoTestHelpers.verify_nonced(payload, charge)

      sent_hash = Agent.get(chain, & &1.sent_hash)

      # A retry under another challenge adopts the reservation. It holds no
      # broadcast record of its own, so a failed receipt lookup stops it before sending.
      rebound =
        update_in(charge.method_details, &Map.merge(&1, %{"challenge_id" => "another-challenge", "realm" => "api.test"}))

      test_pid = self()

      Req.Test.stub(Tempo, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)

        case Jason.decode!(body)["method"] do
          "eth_getTransactionReceipt" ->
            Req.Test.json(conn, %{"jsonrpc" => "2.0", "error" => %{"code" => -32_000, "message" => "busy"}, "id" => 1})

          "eth_call" ->
            Req.Test.json(conn, eth_call_success_body())

          method ->
            send(test_pid, {:rpc, method})
            Req.Test.transport_error(conn, :timeout)
        end
      end)

      assert {:error, %Errors{detail: "An internal payment error occurred."}} =
               TempoTestHelpers.verify_nonced(payload, rebound)

      refute_received {:rpc, "eth_sendRawTransactionSync"}

      assert {:ok, state} = ConCacheStore.get(@hosted_budget_key, store_opts)
      assert [%{phase: :pending, tx_hash: ^sent_hash}] = Map.values(state.reservations)
    end

    test "an included recorded fill settles only for the challenge that sent it", %{charge: charge} do
      charge = bind_challenge(charge)
      {ConCacheStore, store_opts} = charge.method_details["store"]
      {:ok, tx_hex} = build_hosted_client_tx()
      {:ok, tx} = Transaction.deserialize(tx_hex)
      chain = stub_hosted_chain(hosted_fill_tx_map(tx), mined: false)
      payload = %{"type" => "transaction", "signature" => tx_hex}

      assert {:error, %Errors{detail: "Broadcast outcome is unknown" <> _}} =
               TempoTestHelpers.verify_nonced(payload, charge)

      Agent.update(chain, &%{&1 | mined?: true})
      sent_hash = Agent.get(chain, & &1.sent_hash)
      rebound = put_in(charge.method_details["challenge_id"], "another-challenge")

      assert {:error, %Errors{detail: "Transaction hash already used"}} =
               TempoTestHelpers.verify_nonced(payload, rebound)

      assert {:ok, %Receipt{reference: ^sent_hash}} = TempoTestHelpers.verify_nonced(payload, charge)
      assert :not_found = ConCacheStore.get("mpp:charge:broadcast:" <> sent_hash, store_opts)
    end

    test "a reverted receipt of a recorded fill frees its sponsor reservation and is not accepted", %{charge: charge} do
      charge = bind_challenge(charge)
      {ConCacheStore, store_opts} = charge.method_details["store"]
      {:ok, tx_hex} = build_hosted_client_tx()
      {:ok, tx} = Transaction.deserialize(tx_hex)
      chain = stub_hosted_chain(hosted_fill_tx_map(tx), mined: false)
      payload = %{"type" => "transaction", "signature" => tx_hex}

      assert {:error, %Errors{detail: "Broadcast outcome is unknown" <> _}} =
               TempoTestHelpers.verify_nonced(payload, charge)

      sent_hash = Agent.get(chain, & &1.sent_hash)

      Req.Test.stub(Tempo, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        "eth_getTransactionReceipt" = Jason.decode!(body)["method"]
        receipt = %{success_receipt() | "transactionHash" => sent_hash, "status" => "0x0"}
        Req.Test.json(conn, %{"jsonrpc" => "2.0", "result" => receipt, "id" => 1})
      end)

      assert {:error, %Errors{detail: "Transaction failed on-chain (reverted)"}} =
               TempoTestHelpers.verify_nonced(payload, charge)

      assert :not_found = ConCacheStore.get(@hosted_budget_key, store_opts)
    end

    test "the receipt lookup of a recorded fill is bounded by the confirmation budget", %{charge: charge} do
      charge = bind_challenge(charge)
      {:ok, tx_hex} = build_hosted_client_tx()
      {:ok, tx} = Transaction.deserialize(tx_hex)
      chain = stub_hosted_chain(hosted_fill_tx_map(tx), mined: false)
      payload = %{"type" => "transaction", "signature" => tx_hex}

      assert {:error, %Errors{detail: "Broadcast outcome is unknown" <> _}} =
               TempoTestHelpers.verify_nonced(payload, charge)

      sent_hash = Agent.get(chain, & &1.sent_hash)

      Req.Test.stub(Tempo, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)

        case Jason.decode!(body)["method"] do
          "eth_getTransactionReceipt" ->
            Process.sleep(1_000)
            receipt = %{success_receipt() | "transactionHash" => sent_hash}
            Req.Test.json(conn, %{"jsonrpc" => "2.0", "result" => receipt, "id" => 1})

          "eth_sendRawTransactionSync" ->
            Req.Test.transport_error(conn, :timeout)
        end
      end)

      started = System.monotonic_time(:millisecond)

      assert {:error, %Errors{detail: "Broadcast outcome is unknown" <> _}} =
               TempoTestHelpers.verify_nonced(payload, charge)

      assert System.monotonic_time(:millisecond) - started < 600
    end

    test "a recorded hosted fill settles by its receipt after the signing-validity floor has passed", %{
      charge: charge
    } do
      charge = bind_challenge(charge)
      valid_before = FeePayerPolicy.ceil_now() + 600
      {clock, set_clock} = fake_clock()
      charge = put_in(charge.method_details["clock"], clock)
      {:ok, tx_hex} = build_sponsored_client_tx(nonce: 0, valid_before: valid_before)
      {:ok, tx} = Transaction.deserialize(tx_hex)
      chain = stub_hosted_chain(hosted_fill_tx_map(tx), mined: false)
      payload = %{"type" => "transaction", "signature" => tx_hex}

      assert {:error, %Errors{detail: "Broadcast outcome is unknown" <> _}} =
               TempoTestHelpers.verify_nonced(payload, charge)

      # Five seconds of validity left: too little to sponsor, enough to settle what was sent.
      set_clock.((valid_before - 5) * 1_000)
      Agent.update(chain, &%{&1 | mined?: true})
      assert {:ok, %Receipt{reference: reference}} = TempoTestHelpers.verify_nonced(payload, charge)
      assert reference == Agent.get(chain, & &1.sent_hash)
    end

    test "transient hosted fill failure releases the slot so the same bytes retry", %{charge: charge} do
      {:ok, tx_hex} = build_hosted_client_tx()
      {:ok, tx} = Transaction.deserialize(tx_hex)
      fill_tx = hosted_fill_tx_map(tx)
      payload = %{"type" => "transaction", "signature" => tx_hex}
      expected_key = "mpp:charge:" <> keccak256_hex(tx_hex)
      {ConCacheStore, store_opts} = charge.method_details["store"]

      Req.Test.stub(Tempo, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        request = Jason.decode!(body)

        response =
          case request["method"] do
            # Asked before the send: the chain does not hold the transaction yet.
            "eth_getTransactionReceipt" ->
              %{"jsonrpc" => "2.0", "result" => nil, "id" => request["id"]}

            "eth_fillTransaction" ->
              %{
                "jsonrpc" => "2.0",
                "error" => %{"code" => -32_000, "message" => "temporarily unavailable"},
                "id" => request["id"]
              }

            _ ->
              %{"jsonrpc" => "2.0", "result" => nil, "id" => request["id"]}
          end

        Req.Test.json(conn, response)
      end)

      assert {:error, %Errors{} = error} = TempoTestHelpers.verify_nonced(payload, charge)
      assert error.detail == "An internal payment error occurred."
      assert :not_found = ConCacheStore.get(expected_key, store_opts)

      Req.Test.stub(Tempo, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        request = Jason.decode!(body)

        response =
          case request["method"] do
            # Asked before the send: the chain does not hold the transaction yet.
            "eth_getTransactionReceipt" ->
              %{"jsonrpc" => "2.0", "result" => nil, "id" => request["id"]}

            "eth_fillTransaction" ->
              %{"jsonrpc" => "2.0", "result" => %{"tx" => fill_tx}, "id" => request["id"]}

            "eth_call" ->
              eth_call_success_body()

            _ ->
              %{"jsonrpc" => "2.0", "result" => sent_receipt(request, success_receipt()), "id" => request["id"]}
          end

        Req.Test.json(conn, response)
      end)

      assert {:ok, %Receipt{}} = TempoTestHelpers.verify_nonced(payload, charge)
      assert {:ok, _} = ConCacheStore.get(expected_key, store_opts)
    end

    # mppx `defaultAllowedFeeTokens` (refs/mppx/src/tempo/internal/fee-payer.ts:108-110)
    # lists OUSD, so a hosted fee payer that fills OUSD needs no allowlist config.
    test "accepts a hosted fill that returns OUSD as feeToken with the default allowlist", %{charge: charge} do
      refute Map.has_key?(charge.method_details, "fee_payer_allowed_fee_tokens")
      assert {:ok, %Receipt{status: "success"}} = verify_hosted_fill(charge, @hosted_ousd)
    end

    test "rejects a hosted fill whose feeToken is outside the default allowlist", %{charge: charge} do
      refute Map.has_key?(charge.method_details, "fee_payer_allowed_fee_tokens")
      assert {:error, %Errors{} = error} = verify_hosted_fill(charge, @rogue_token)
      assert error.detail =~ "feeToken is not allowed"
    end

    test "an explicit allowlist without OUSD rejects a hosted fill that returns OUSD", %{charge: charge} do
      charge = put_in(charge.method_details["fee_payer_allowed_fee_tokens"], [@token_address])
      assert {:error, %Errors{} = error} = verify_hosted_fill(charge, @hosted_ousd)
      assert error.detail =~ "feeToken is not allowed"
    end

    test "an explicit allowlist accepts the hosted fill token it names", %{charge: charge} do
      charge = put_in(charge.method_details["fee_payer_allowed_fee_tokens"], [@rogue_token])
      assert {:ok, %Receipt{status: "success"}} = verify_hosted_fill(charge, @rogue_token)
    end

    test "rejects hosted fill when returned feeToken is outside configured allowlist", %{charge: charge} do
      charge = put_in(charge.method_details["fee_payer_allowed_fee_tokens"], [@rogue_token])

      {:ok, tx_hex} = build_hosted_client_tx()
      {:ok, tx} = Transaction.deserialize(tx_hex)
      fill_tx = hosted_fill_tx_map(tx)

      Req.Test.stub(Tempo, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        request = Jason.decode!(body)

        response =
          case request["method"] do
            # Asked before the send: the chain does not hold the transaction yet.
            "eth_getTransactionReceipt" ->
              %{"jsonrpc" => "2.0", "result" => nil, "id" => request["id"]}

            "eth_fillTransaction" ->
              %{"jsonrpc" => "2.0", "result" => %{"tx" => fill_tx}, "id" => request["id"]}

            "eth_call" ->
              eth_call_success_body()
          end

        Req.Test.json(conn, response)
      end)

      payload = %{"type" => "transaction", "signature" => tx_hex}
      assert {:error, %Errors{} = error} = TempoTestHelpers.verify_nonced(payload, charge)
      assert error.detail =~ "not allowed"
    end

    test "challenge_method_details reports feePayer true for hosted config", %{charge: charge} do
      assert %{"feePayer" => true} = Tempo.challenge_method_details(charge)
    end
  end

  defp collect_fill_requests(acc) do
    receive do
      {:request, host, http_method, method, params} ->
        collect_fill_requests([{host, http_method, method, params} | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp collect_requests(acc) do
    receive do
      {:request, method, host, rpc, fee} -> collect_requests([{method, host, rpc, fee} | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp start_sponsor_store do
    cache_name = :"#{__MODULE__}.SponsorBudget.#{System.unique_integer([:positive])}"
    start_supervised!(ConCacheStore.child_spec(name: cache_name))
    {ConCacheStore, name: cache_name}
  end

  # Store hook modelling a slow store call: records the held sponsor budget,
  # then moves the clock to 14s before `valid_before`.
  defp margin_hook(set_clock, valid_before, budget_key) do
    fn ->
      send(self(), {:held_budget, SponsorLifecycleStore.get(budget_key)})
      set_clock.((valid_before - 14) * 1000)
    end
  end

  # Controllable unix-millisecond clock for the Tempo `"clock"` config key.
  defp fake_clock do
    agent = start_supervised!({Agent, fn -> System.os_time(:millisecond) end}, id: make_ref())
    {fn -> Agent.get(agent, & &1) end, fn ms -> Agent.update(agent, fn _ -> ms end) end}
  end

  defp stub_recording_simulation(test_pid) do
    Req.Test.stub(Tempo, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      request = Jason.decode!(body)
      send(test_pid, {:rpc_call, request["method"]})

      case request["method"] do
        # Asked before the send: the chain does not hold the transaction yet.
        "eth_getTransactionReceipt" ->
          Req.Test.json(conn, %{"jsonrpc" => "2.0", "result" => nil, "id" => 1})

        "eth_call" ->
          Req.Test.json(conn, eth_call_success_body())

        _ ->
          Req.Test.json(conn, %{
            "jsonrpc" => "2.0",
            "result" => sent_receipt(request, success_receipt()),
            "id" => request["id"]
          })
      end
    end)
  end

  defp lifecycle_budget_key do
    {:ok, sponsor_id} = Onchain.Signer.address_from_key(@fee_payer_private_key)
    "mpp:sponsor-budget:42431:#{String.downcase(sponsor_id)}"
  end

  defp sponsor_budget_state(charge, private_key) do
    {:ok, sponsor_id} = Onchain.Signer.address_from_key(private_key)
    {ConCacheStore, opts} = charge.method_details["store"]
    key = "mpp:sponsor-budget:42431:#{String.downcase(sponsor_id)}"
    ConCacheStore.get(key, opts)
  end

  defp sponsored_payment(charge) do
    details =
      Map.merge(charge.method_details, %{
        "fee_payer" => true,
        "fee_payer_private_key" => @fee_payer_private_key,
        "fee_token" => @fee_token_address
      })

    {:ok, raw} = build_sponsored_client_tx(nonce: 0)
    {%{charge | method_details: details}, %{"type" => "transaction", "signature" => raw}}
  end

  defp build_sponsored_client_tx(opts) do
    TempoTxBuilder.build_fee_payer_transfer(
      private_key: @client_private_key,
      token: @token_address,
      recipient: @recipient,
      amount: 1_000_000,
      chain_id: 42_431,
      rpc_url: @rpc_url,
      gas_limit: 1_000_000,
      nonce: Keyword.fetch!(opts, :nonce),
      nonce_key: expiring_nonce_key_int(),
      valid_before: Keyword.get(opts, :valid_before, future_valid_before())
    )
  end

  # A hosted fee payer and node: fills with `fill_tx`, times out every send
  # while the transaction is unmined and answers "already included" once it
  # is, and serves the receipt of the sent transaction only once mined.
  defp stub_hosted_chain(fill_tx, opts) do
    mined? = Keyword.fetch!(opts, :mined)
    receipt = Keyword.get(opts, :receipt, success_receipt())
    chain = start_supervised!({Agent, fn -> %{mined?: mined?, sent_hash: nil, receipt: receipt} end}, id: make_ref())

    Req.Test.stub(Tempo, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      request = Jason.decode!(body)
      state = Agent.get(chain, & &1)

      case request["method"] do
        "eth_fillTransaction" ->
          Req.Test.json(conn, %{"jsonrpc" => "2.0", "result" => %{"tx" => fill_tx}, "id" => 1})

        "eth_call" ->
          Req.Test.json(conn, eth_call_success_body())

        "eth_sendRawTransactionSync" ->
          [sent_hex] = request["params"]
          Agent.update(chain, &%{&1 | sent_hash: keccak256_hex(sent_hex)})

          hosted_send_answer(conn, state.mined?)

        "eth_getTransactionReceipt" ->
          Req.Test.json(conn, %{"jsonrpc" => "2.0", "result" => hosted_receipt(state), "id" => 1})
      end
    end)

    chain
  end

  defp hosted_send_answer(conn, true = _mined?), do: Req.Test.json(conn, already_included_body())
  defp hosted_send_answer(conn, false), do: Req.Test.transport_error(conn, :timeout)

  defp hosted_receipt(%{mined?: true, sent_hash: hash, receipt: receipt}) when is_binary(hash),
    do: %{receipt | "transactionHash" => hash}

  defp hosted_receipt(_state), do: nil

  defp already_included_body do
    %{
      "jsonrpc" => "2.0",
      "error" => %{"code" => -32_000, "message" => "expiring nonce transaction already included"},
      "id" => 1
    }
  end

  # Verifies a sponsored credential against a hosted fee payer that fills with
  # `fee_token` and a node that mines the transaction.
  defp verify_hosted_fill(charge, fee_token) do
    {:ok, tx_hex} = build_hosted_client_tx()
    {:ok, tx} = Transaction.deserialize(tx_hex)
    fill_tx = hosted_fill_tx_map(tx, fee_token)

    Req.Test.stub(Tempo, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      request = Jason.decode!(body)

      result =
        case request["method"] do
          # Asked before the send: the chain does not hold the transaction yet.
          "eth_getTransactionReceipt" -> nil
          "eth_fillTransaction" -> %{"tx" => fill_tx}
          "eth_call" -> eth_call_success_body()["result"]
          _send -> sent_receipt(request, success_receipt())
        end

      Req.Test.json(conn, %{"jsonrpc" => "2.0", "result" => result, "id" => request["id"]})
    end)

    TempoTestHelpers.verify_nonced(%{"type" => "transaction", "signature" => tx_hex}, charge)
  end

  defp build_hosted_client_tx do
    build_sponsored_client_tx(nonce: 0)
  end

  defp hosted_fill_tx_map(tx, fee_token_address \\ @token_address) do
    fee_payer_key = Base.decode16!(@fee_payer_private_key, case: :mixed)
    fee_token = Base.decode16!(String.replace_prefix(fee_token_address, "0x", ""), case: :mixed)
    {:ok, cosigned} = Transaction.cosign_fee_payer(tx, fee_payer_key, fee_token)
    %{r: r, s: s, y_parity: y_parity} = cosigned.fee_payer_signature

    %{
      "feeToken" => fee_token_address,
      "feePayerSignature" => %{
        "yParity" => y_parity,
        "r" => "0x" <> Integer.to_string(r, 16),
        "s" => "0x" <> Integer.to_string(s, 16)
      }
    }
  end

  defp generated_address_except(address) do
    [length: @evm_address_bytes]
    |> StreamData.binary()
    |> StreamData.map(&("0x" <> Base.encode16(&1, case: :lower)))
    |> StreamData.filter(&(String.downcase(&1) != String.downcase(address)))
  end
end
