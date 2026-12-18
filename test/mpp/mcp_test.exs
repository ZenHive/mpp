defmodule MPP.McpTest do
  use ExUnit.Case, async: true

  alias MPP.Challenge
  alias MPP.Credential
  alias MPP.Errors
  alias MPP.Intents.Charge
  alias MPP.JCS
  alias MPP.Mcp
  alias MPP.Plug.Config
  alias MPP.Plug.MethodEntry
  alias MPP.Receipt
  alias MPP.Tempo.ConCacheStore

  defmodule MockMethod do
    @moduledoc false
    use MPP.Method

    @impl MPP.Method
    def method_name, do: "mock"

    @impl MPP.Method
    def verify(%{"problem_type" => type}, _charge) do
      {:error, Errors.new(String.to_existing_atom(type), "detail")}
    end

    @impl MPP.Method
    def verify(%{"proof" => "valid"}, _charge) do
      {:ok, Receipt.new(method: method_name(), reference: "ref_mcp", timestamp: "2026-04-04T12:00:00Z")}
    end

    @impl MPP.Method
    def verify(%{"proof" => "invalid"}, _charge) do
      {:error, Errors.new(:verification_failed, "Invalid proof")}
    end

    @impl MPP.Method
    def verify(%{"proof" => "required"}, _charge) do
      {:error, Errors.new(:payment_required, "Payment still required")}
    end

    @impl MPP.Method
    def verify(%{"proof" => "malformed"}, _charge) do
      {:error, Errors.new(:malformed_credential, "Malformed proof")}
    end

    @impl MPP.Method
    def verify(%{"proof" => "capacity"}, _charge) do
      error =
        :sponsor_capacity_exhausted
        |> Errors.new("Sponsor capacity is temporarily unavailable")
        |> Errors.put_retry_after(23)

      {:error, error}
    end

    @impl MPP.Method
    def verify(%{"proof" => "internal"}, _charge) do
      {:error, Errors.new(:internal_payment_error, "private-db-marker-mcp")}
    end

    @impl MPP.Method
    def verify(_payload, _charge) do
      {:error, Errors.new(:invalid_payload, "Missing proof field")}
    end
  end

  # Shared test fixtures
  @secret_key "test-secret-key-for-mcp-xxxxxxxx"
  @realm "api.example.com"

  defp sample_challenge do
    %Challenge{
      id: "ch_test_123",
      realm: "api.example.com",
      method: "tempo",
      intent: "charge",
      request: Base.url_encode64(Jason.encode!(%{"amount" => "1000", "currency" => "usd"}), padding: false),
      expires: "2026-12-31T23:59:59Z",
      description: "API call fee"
    }
  end

  defp sample_credential do
    %Credential{
      challenge: sample_challenge(),
      payload: %{"txHash" => "0xabc123"},
      source: "0x1234567890abcdef"
    }
  end

  defp sample_json_rpc_request do
    %{
      "jsonrpc" => "2.0",
      "id" => "req-1",
      "method" => "tools/call",
      "params" => %{
        "name" => "premium_lookup",
        "arguments" => %{"query" => "alpha"}
      }
    }
  end

  defp sample_receipt do
    Receipt.new(
      method: "tempo",
      reference: "0xtx789",
      timestamp: "2026-04-04T12:00:00Z"
    )
  end

  defp server_config(overrides \\ []) do
    [
      secret_key: @secret_key,
      realm: @realm,
      method: MockMethod,
      amount: "1000",
      currency: "usd",
      store: false
    ]
    |> Keyword.merge(overrides)
    |> Mcp.init()
  end

  # Fresh, uniquely-named ConCache replay store per test (async isolation).
  defp start_replay_store! do
    cache_name = :"mcp_replay_#{System.unique_integer([:positive])}"
    start_supervised!({ConCacheStore, name: cache_name})
    {ConCacheStore, name: cache_name}
  end

  defp json_rpc_request_with_credential(payload \\ %{"proof" => "valid"}) do
    request = sample_json_rpc_request()
    challenge = mock_challenge()
    credential = %Credential{challenge: challenge, payload: payload}

    Map.update!(request, "params", &Mcp.attach_credential(&1, credential))
  end

  defp mock_challenge do
    mock_challenge(method: "mock")
  end

  defp mock_challenge(opts) do
    charge = mock_charge()

    Challenge.create(
      [
        realm: @realm,
        method: Keyword.fetch!(opts, :method),
        intent: "charge",
        request: encode_request(charge),
        expires: future_expires()
      ],
      @secret_key
    )
  end

  defp mock_charge do
    {:ok, charge} = Charge.new(amount: "1000", currency: "usd")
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

  defp mppx_payment_error_classes(errors_source) do
    ~r/export class (\w+) extends PaymentError[\s\S]*?readonly type = '(https:[^']+)'/
    |> Regex.scan(errors_source)
    |> Enum.map(fn [_, class, uri] -> {class, uri} end)
  end

  defp eval_mppx_error_code(mcp_source, class_name) do
    body = extract_mppx_error_code_body!(mcp_source)
    const_name = match_mppx_error_code_clause(body, class_name)
    extract_ts_int_const!(mcp_source, const_name)
  end

  defp extract_mppx_error_code_body!(mcp_source) do
    case Regex.run(~r/export function errorCode\([^)]*\):\s*number\s*\{(.*?)\}/s, mcp_source) do
      [_, body] -> body
      nil -> flunk("could not extract errorCode from mppx Mcp.ts")
    end
  end

  defp match_mppx_error_code_clause(body, class_name) do
    clauses =
      ~r/if\s*\((.*?)\)\s*return\s+(\w+)/s
      |> Regex.scan(body)
      |> Enum.map(fn [_, condition, const_name] -> {condition, const_name} end)

    Enum.find_value(clauses, fn {condition, const_name} ->
      if mppx_error_code_clause_match?(condition, class_name), do: const_name
    end) || mppx_error_code_default!(body)
  end

  defp mppx_error_code_clause_match?(condition, nil), do: String.contains?(condition, "!error")
  defp mppx_error_code_clause_match?(condition, class_name), do: String.contains?(condition, "Errors.#{class_name}")

  defp mppx_error_code_default!(body) do
    case Regex.run(~r/return\s+(\w+)\s*;?\s*\z/s, String.trim(body)) do
      [_, name] -> name
      _ -> flunk("could not extract default return from mppx errorCode")
    end
  end

  defp extract_ts_int_const!(source, name) do
    case Regex.run(~r/export const #{name} = (-?\d+)/, source) do
      [_, value] -> String.to_integer(value)
      nil -> flunk("could not extract #{name} from mppx Mcp.ts")
    end
  end

  defp read_mppx_source!(relative) do
    ["refs/mppx/#{relative}", "node_modules/mppx/#{relative}"]
    |> Enum.find(&File.exists?/1)
    |> case do
      nil ->
        flunk("""
        Missing mppx reference source for MCP cross-validation.

        Expected one of:
          refs/mppx/#{relative}
          node_modules/mppx/#{relative}
        """)

      path ->
        File.read!(path)
    end
  end

  defp read_mppx_transport_source! do
    [
      "refs/mppx/src/server/Transport.ts",
      "refs/mppx/src/mcp/server/Transport.ts",
      "node_modules/mppx/src/server/Transport.ts"
    ]
    |> Enum.find(&File.exists?/1)
    |> case do
      nil ->
        flunk("""
        Missing mppx reference source for MCP cross-validation.

        Expected one of:
          refs/mppx/src/server/Transport.ts
          refs/mppx/src/mcp/server/Transport.ts
          node_modules/mppx/src/server/Transport.ts
        """)

      path ->
        File.read!(path)
    end
  end

  # -------------------------------------------------------------------
  # Constants
  # -------------------------------------------------------------------

  describe "constants" do
    test "payment_required_code is -32042" do
      assert Mcp.payment_required_code() == -32_042
    end

    test "verification_failed_code is -32043" do
      assert Mcp.verification_failed_code() == -32_043
    end

    test "invalid_params_code is -32602" do
      assert Mcp.invalid_params_code() == -32_602
    end

    test "internal_error_code is -32603" do
      assert Mcp.internal_error_code() == -32_603
    end

    test "credential_meta_key matches spec" do
      assert Mcp.credential_meta_key() == "org.paymentauth/credential"
    end

    test "payment_required_meta_key matches spec" do
      assert Mcp.payment_required_meta_key() == "org.paymentauth/payment-required"
    end

    test "receipt_meta_key matches spec" do
      assert Mcp.receipt_meta_key() == "org.paymentauth/receipt"
    end
  end

  # draft-payment-transport-mcp-00 § 10.1 plus mppx errorCode extras
  # (invalid-payload → -32602). Every type must be classified explicitly.
  @json_rpc_code_overrides %{
    payment_required: -32_042,
    malformed_credential: -32_602,
    invalid_payload: -32_602,
    internal_payment_error: -32_603,
    sponsor_capacity_exhausted: -32_042,
    payment_insufficient: -32_043,
    payment_expired: -32_043,
    verification_failed: -32_043,
    method_unsupported: -32_043,
    invalid_challenge: -32_043,
    credential_mismatch: -32_043,
    bad_request: -32_043,
    payment_action_required: -32_043,
    settlement_failed: -32_043,
    settlement_unavailable: -32_043,
    settlement_timeout: -32_043,
    payment_outcome_unknown: -32_043,
    insufficient_balance: -32_043,
    invalid_signature: -32_043,
    signer_mismatch: -32_043,
    amount_exceeds_deposit: -32_043,
    delta_too_small: -32_043,
    channel_not_found: -32_043,
    channel_closed: -32_043
  }

  describe "error_code/1" do
    test "maps every MPP problem type to the spec JSON-RPC code" do
      assert Enum.sort(Errors.types()) == Enum.sort(Map.keys(@json_rpc_code_overrides))

      for type <- Errors.types() do
        expected = Map.fetch!(@json_rpc_code_overrides, type)
        error = Errors.new(type, "detail")

        assert Mcp.error_code(error) == expected,
               "#{type} mapped to #{Mcp.error_code(error)}, expected #{expected}"
      end
    end

    test "every public error builder uses the selector for every problem" do
      builders =
        :functions
        |> Mcp.__info__()
        |> Enum.filter(fn {name, _arity} -> String.ends_with?(Atom.to_string(name), "_error") end)
        |> Enum.sort()

      assert builders == [payment_required_error: 1, verification_failed_error: 2]

      for type <- Errors.types() do
        problem = Errors.new(type, "detail")
        request = json_rpc_request_with_credential(%{"problem_type" => Atom.to_string(type)})

        for challenges <- [sample_challenge(), [sample_challenge()], []],
            {builder, arity} <- builders do
          args = if arity == 1, do: [challenges], else: [challenges, problem]
          expected_problem = if arity == 1, do: nil, else: problem
          error = apply(Mcp, builder, args)
          assert error["code"] == Mcp.error_code(expected_problem)

          if arity == 2 do
            assert error["message"] == problem.title
            assert error["data"]["problem"] == Errors.to_map(problem)
          end
        end

        for transport <- [Mcp, MPP.Transports.JsonRpc] do
          response = transport.call(request, server_config(), fn _ -> flunk("must reject") end)
          assert response["error"]["code"] == Mcp.error_code(problem)
          assert response["error"]["data"]["problem"] == Errors.to_map(problem)
        end

        conn = Plug.Test.conn(:post, "/rpc", Jason.encode!(request))
        state = %{config: server_config(), handler: fn _ -> flunk("must reject") end}
        response = conn |> MPP.Transports.JsonRpc.Plug.call(state) |> Map.fetch!(:resp_body) |> Jason.decode!()
        assert response["error"]["code"] == Mcp.error_code(problem)
        assert response["error"]["data"]["problem"] == Errors.to_map(problem)
      end
    end

    test "unknown problem URIs retain the verification-failed fallback" do
      problem = %{Errors.new(:verification_failed, "detail") | type: "urn:unknown:problem"}
      assert Mcp.error_code(problem) == Mcp.verification_failed_code()
      assert Mcp.verification_failed_error([], problem)["code"] == Mcp.error_code(problem)
    end

    test "nil maps to payment-required, matching mppx errorCode(!error)" do
      assert Mcp.error_code(nil) == -32_042
    end
  end

  # -------------------------------------------------------------------
  # Server Helpers
  # -------------------------------------------------------------------

  describe "capabilities/1" do
    test "advertises configured methods, intent, and credential types" do
      charge = mock_charge()

      config = %Config{
        secret_key: @secret_key,
        realm: @realm,
        intent: "session",
        method_entries: [
          %MethodEntry{method: MockMethod, charge: charge, request: "mock-request"},
          %MethodEntry{method: MPP.Methods.EVM, charge: charge, request: "evm-request"}
        ]
      }

      # Wire map matches draft-payment-transport-mcp-00 InitializeResult.capabilities
      # (`experimental.payment.methods.<name>.intents`), plus `credentialTypes`.
      assert Mcp.capabilities(config) == %{
               "experimental" => %{
                 "payment" => %{
                   "methods" => %{
                     "evm" => %{"intents" => ["session"], "credentialTypes" => ["authorization", "hash"]},
                     "mock" => %{"intents" => ["session"], "credentialTypes" => []}
                   }
                 }
               }
             }
    end

    test "builds the same map from init/1 config" do
      config = server_config()

      assert Mcp.capabilities(config) == %{
               "experimental" => %{
                 "payment" => %{
                   "methods" => %{
                     "mock" => %{"intents" => ["charge"], "credentialTypes" => []}
                   }
                 }
               }
             }
    end

    test "is registered for MCP API discovery" do
      assert Enum.any?(MPP.describe(:mcp), &(&1.name == :capabilities))
    end
  end

  # A JSON transport carries any string (mppx `Mppx.create` exempts MCP from the
  # header realm check); a challenge parsed with a legacy escape is not passed on.
  describe "values a header cannot carry" do
    test "init accepts a realm outside printable ASCII and offers it unchanged" do
      config = server_config(realm: "café")
      assert config.realm == "café"
    end

    test "payment_required_error/1 refuses a legacy-escaped challenge" do
      legacy = %{
        Challenge.create([realm: @realm, method: "mock", intent: "charge", request: "e30"], @secret_key)
        | legacy_unicode_escape: true
      }

      assert_raise ArgumentError, ~r/legacy unicode escape/, fn -> Mcp.payment_required_error(legacy) end

      assert_raise ArgumentError, ~r/legacy unicode escape/, fn ->
        MPP.Transports.WebSocket.Frame.challenge_to_wire(legacy)
      end
    end
  end

  describe "payment_required_error/1" do
    test "builds error from single challenge" do
      challenge = sample_challenge()
      error = Mcp.payment_required_error(challenge)

      assert error["code"] == -32_042
      assert error["message"] == "Payment Required"
      assert error["data"]["httpStatus"] == 402
      assert is_nil(error["data"]["problem"])

      [ch] = error["data"]["challenges"]
      assert ch["id"] == "ch_test_123"
      assert ch["realm"] == "api.example.com"
      assert ch["method"] == "tempo"
      assert ch["intent"] == "charge"
      assert ch["expires"] == "2026-12-31T23:59:59Z"
      assert ch["description"] == "API call fee"

      # MCP wire format: request must be a native JSON object, not base64url
      assert is_map(ch["request"])
      assert ch["request"]["amount"] == "1000"
      assert ch["request"]["currency"] == "usd"
    end

    test "builds error from multiple challenges" do
      c1 = sample_challenge()
      c2 = %{c1 | id: "ch_stripe_456", method: "stripe"}

      error = Mcp.payment_required_error([c1, c2])

      assert [_, _] = error["data"]["challenges"]
      assert Enum.map(error["data"]["challenges"], & &1["method"]) == ["tempo", "stripe"]
    end

    test "omits nil optional fields from challenge" do
      challenge = %Challenge{
        id: "ch_minimal",
        realm: "api.example.com",
        method: "tempo",
        intent: "charge",
        request: "eyJ0ZXN0IjoxfQ"
      }

      error = Mcp.payment_required_error(challenge)
      [ch] = error["data"]["challenges"]

      refute Map.has_key?(ch, "expires")
      refute Map.has_key?(ch, "description")
      refute Map.has_key?(ch, "digest")
      refute Map.has_key?(ch, "opaque")
    end
  end

  describe "verification_failed_error/2" do
    test "includes problem details" do
      challenge = sample_challenge()
      problem = Errors.new(:verification_failed, "Invalid transaction hash")

      error = Mcp.verification_failed_error(challenge, problem)

      assert error["code"] == -32_043
      assert error["message"] == "Verification Failed"
      assert error["data"]["httpStatus"] == 402
      assert error["data"]["problem"]["type"] == "https://paymentauth.org/problems/verification-failed"
      assert error["data"]["problem"]["detail"] == "Invalid transaction hash"
      assert [_] = error["data"]["challenges"]
    end

    test "accepts list of challenges" do
      challenges = [sample_challenge(), %{sample_challenge() | id: "ch_2", method: "stripe"}]
      problem = Errors.new(:malformed_credential, "Missing payload")

      error = Mcp.verification_failed_error(challenges, problem)

      assert error["data"]["httpStatus"] == 402
      assert [_, _] = error["data"]["challenges"]
    end
  end

  describe "extract_credential/1" do
    test "extracts credential from params._meta" do
      credential = sample_credential()
      params = Mcp.attach_credential(%{"tool" => "test"}, credential)

      assert {:ok, extracted} = Mcp.extract_credential(params)
      assert extracted.challenge.id == "ch_test_123"
      assert extracted.challenge.realm == "api.example.com"
      assert extracted.payload == %{"txHash" => "0xabc123"}
      assert extracted.source == "0x1234567890abcdef"
    end

    test "returns error when _meta is missing" do
      assert {:error, :no_credential} = Mcp.extract_credential(%{"tool" => "test"})
    end

    test "returns error when credential key is missing from _meta" do
      params = %{"_meta" => %{"other_key" => "value"}}
      assert {:error, :no_credential} = Mcp.extract_credential(params)
    end

    test "returns error for malformed credential map" do
      params = %{"_meta" => %{"org.paymentauth/credential" => %{"invalid" => true}}}
      assert {:error, :invalid_credential} = Mcp.extract_credential(params)
    end

    test "returns invalid_credential when credential value is not a map" do
      params = %{"_meta" => %{"org.paymentauth/credential" => "not-a-map"}}
      assert {:error, :invalid_credential} = Mcp.extract_credential(params)
    end

    test "returns error when credential has malformed challenge" do
      params = %{
        "_meta" => %{
          "org.paymentauth/credential" => %{
            "challenge" => %{"not" => "valid"},
            "payload" => %{"txHash" => "0xabc"}
          }
        }
      }

      assert {:error, :invalid_challenge} = Mcp.extract_credential(params)
    end

    test "returns error when credential challenge request contains floats" do
      params = %{
        "_meta" => %{
          "org.paymentauth/credential" => %{
            "challenge" => %{
              "id" => "ch_1",
              "realm" => "api.example.com",
              "method" => "tempo",
              "intent" => "charge",
              "request" => %{"amount" => 1.5}
            },
            "payload" => %{"txHash" => "0xabc"}
          }
        }
      }

      assert {:error, :invalid_challenge} = Mcp.extract_credential(params)
    end

    test "handles credential without optional source field" do
      credential = %{sample_credential() | source: nil}
      params = Mcp.attach_credential(%{}, credential)

      assert {:ok, extracted} = Mcp.extract_credential(params)
      assert is_nil(extracted.source)
      assert extracted.payload == %{"txHash" => "0xabc123"}
    end

    test "rejects explicit null in the source or optional challenge echo fields" do
      params = Mcp.attach_credential(%{}, sample_credential())
      credential = ["_meta", Mcp.credential_meta_key()]

      assert {:error, :invalid_credential} = Mcp.extract_credential(put_in(params, credential ++ ["source"], nil))

      for key <- ~w(expires digest description opaque) do
        assert {:error, :invalid_challenge} =
                 Mcp.extract_credential(put_in(params, credential ++ ["challenge", key], nil))
      end
    end
  end

  describe "attach_receipt/3" do
    test "attaches receipt with challengeId to result._meta" do
      result = %{"content" => [%{"type" => "text", "text" => "Hello"}]}
      receipt = sample_receipt()

      updated = Mcp.attach_receipt(result, receipt, "ch_test_123")

      mcp_receipt = updated["_meta"]["org.paymentauth/receipt"]
      assert mcp_receipt["status"] == "success"
      assert mcp_receipt["method"] == "tempo"
      assert mcp_receipt["reference"] == "0xtx789"
      assert mcp_receipt["timestamp"] == "2026-04-04T12:00:00Z"
      assert mcp_receipt["challengeId"] == "ch_test_123"
      refute Map.has_key?(mcp_receipt, "externalId")
    end

    test "preserves existing _meta keys" do
      result = %{"_meta" => %{"existing" => "value"}, "data" => 42}
      receipt = sample_receipt()

      updated = Mcp.attach_receipt(result, receipt, "ch_123")

      assert updated["_meta"]["existing"] == "value"
      assert updated["_meta"]["org.paymentauth/receipt"]["method"] == "tempo"
      assert updated["data"] == 42
    end

    test "includes externalId when present on receipt" do
      receipt = %{sample_receipt() | external_id: "ext-001"}

      updated = Mcp.attach_receipt(%{}, receipt, "ch_123")

      assert updated["_meta"]["org.paymentauth/receipt"]["externalId"] == "ext-001"
    end

    test "includes subscriptionId and extension fields when present on receipt" do
      receipt = %{
        sample_receipt()
        | subscription_id: "sub_123",
          funding_currency: "0xabc",
          extensions: %{"originTxHash" => "0xdef456"}
      }

      updated = Mcp.attach_receipt(%{}, receipt, "ch_123")
      mcp_receipt = updated["_meta"]["org.paymentauth/receipt"]

      assert mcp_receipt["subscriptionId"] == "sub_123"
      assert mcp_receipt["fundingCurrency"] == "0xabc"
      assert mcp_receipt["originTxHash"] == "0xdef456"
      assert mcp_receipt["challengeId"] == "ch_123"
    end
  end

  # -------------------------------------------------------------------
  # Client Helpers
  # -------------------------------------------------------------------

  describe "payment_required?/1" do
    test "returns true for -32042 error" do
      error = Mcp.payment_required_error(sample_challenge())
      assert Mcp.payment_required?(error)
    end

    test "returns true for payment-required result metadata" do
      result = %{
        "result" => %{
          "_meta" => %{
            "org.paymentauth/payment-required" => %{
              "challenges" => [
                sample_challenge() |> Mcp.payment_required_error() |> get_in(["data", "challenges"]) |> hd()
              ]
            }
          }
        }
      }

      assert Mcp.payment_required?(result)
    end

    test "returns false for -32043 error" do
      error = Mcp.verification_failed_error(sample_challenge(), Errors.new(:verification_failed, "bad"))
      refute Mcp.payment_required?(error)
    end

    test "returns false for other error codes" do
      refute Mcp.payment_required?(%{"code" => -32_600, "message" => "Invalid Request"})
    end

    test "returns false for map without code" do
      refute Mcp.payment_required?(%{"message" => "something"})
    end

    test "returns false for malformed payment-required result metadata" do
      result = %{"result" => %{"_meta" => %{"org.paymentauth/payment-required" => %{"challenges" => []}}}}

      refute Mcp.payment_required?(result)
    end
  end

  test "payment_expired? recognizes the exact problem type in errors and payment-required metadata" do
    error = Mcp.verification_failed_error(sample_challenge(), Errors.new(:payment_expired, "expired"))
    assert error["data"]["problem"]["type"] == "https://paymentauth.org/problems/payment-expired"
    assert Mcp.payment_expired?(error)
    assert Mcp.payment_expired?(%{"error" => error})
    assert Mcp.payment_expired?(%{"result" => %{"_meta" => %{Mcp.payment_required_meta_key() => error["data"]}}})
    refute Mcp.invalid_challenge?(error)
    refute Mcp.payment_expired?(put_in(error, ["data", "problem", "type"], "payment-expired"))
    refute Mcp.payment_expired?(Mcp.payment_required_error(sample_challenge()))
  end

  describe "rechallenge?/1" do
    test "returns true for -32043 with a parseable challenge list" do
      error = Mcp.verification_failed_error(sample_challenge(), Errors.new(:verification_failed, "bad"))
      assert Mcp.rechallenge?(error)
      assert Mcp.rechallenge?(%{"jsonrpc" => "2.0", "id" => 1, "error" => error})
    end

    test "returns false for -32043 without challenges, empty lists, and malformed lists" do
      refute Mcp.rechallenge?(%{"code" => -32_043, "message" => "Payment Verification Failed"})

      refute Mcp.rechallenge?(%{
               "code" => -32_043,
               "data" => %{"challenges" => []}
             })

      refute Mcp.rechallenge?(%{
               "code" => -32_043,
               "data" => %{"challenges" => [%{"not" => "a challenge"}]}
             })
    end

    test "returns false for -32042 even when challenges are present" do
      refute Mcp.rechallenge?(Mcp.payment_required_error(sample_challenge()))
    end
  end

  describe "extract_challenges/1" do
    test "parses challenges from error data" do
      challenge = sample_challenge()
      error = Mcp.payment_required_error(challenge)

      assert {:ok, [parsed]} = Mcp.extract_challenges(error)
      assert parsed.id == "ch_test_123"
      assert parsed.realm == "api.example.com"
      assert parsed.method == "tempo"
      assert parsed.intent == "charge"
      assert parsed.request == challenge.request
      assert parsed.expires == "2026-12-31T23:59:59Z"
      assert parsed.description == "API call fee"
    end

    test "parses challenges from payment-required result metadata" do
      challenge = sample_challenge()
      error = Mcp.payment_required_error(challenge)

      response = %{
        "result" => %{
          "_meta" => %{
            "org.paymentauth/payment-required" => %{
              "challenges" => error["data"]["challenges"]
            }
          }
        }
      }

      assert {:ok, [parsed]} = Mcp.extract_challenges(response)
      assert parsed.id == challenge.id
      assert parsed.request == challenge.request
    end

    test "parses multiple challenges" do
      c1 = sample_challenge()
      c2 = %{c1 | id: "ch_stripe", method: "stripe"}
      error = Mcp.payment_required_error([c1, c2])

      assert {:ok, parsed} = Mcp.extract_challenges(error)
      assert [_, _] = parsed
      assert Enum.map(parsed, & &1.method) == ["tempo", "stripe"]
    end

    test "encodes a native-object request with list, integer, boolean, and nil values" do
      # Per the MCP transport spec, `request` arrives as a native JSON object; it is
      # re-canonicalized (JCS) and base64url-encoded for internal HMAC use. This
      # exercises every jcs_compatible?/1 value branch (list, integer, boolean, nil).
      error = %{
        "data" => %{
          "challenges" => [
            %{
              "id" => "ch_obj",
              "realm" => "api.example.com",
              "method" => "tempo",
              "intent" => "charge",
              "request" => %{
                "items" => ["a", "b"],
                "count" => 5,
                "active" => true,
                "note" => nil,
                "currency" => "usd"
              }
            }
          ]
        }
      }

      assert {:ok, [parsed]} = Mcp.extract_challenges(error)
      assert is_binary(parsed.request)
    end

    test "accepts a request already encoded as a base64url binary string" do
      error = %{
        "data" => %{
          "challenges" => [
            %{
              "id" => "ch_bin",
              "realm" => "api.example.com",
              "method" => "tempo",
              "intent" => "charge",
              "request" => "eyJ0ZXN0IjoxfQ"
            }
          ]
        }
      }

      assert {:ok, [parsed]} = Mcp.extract_challenges(error)
      assert parsed.request == "eyJ0ZXN0IjoxfQ"
    end

    test "returns error for missing challenges" do
      assert {:error, :no_challenges} = Mcp.extract_challenges(%{"data" => %{}})
    end

    test "returns error for empty challenges list" do
      assert {:error, :no_challenges} = Mcp.extract_challenges(%{"data" => %{"challenges" => []}})
    end

    test "returns error for map without data" do
      assert {:error, :no_challenges} = Mcp.extract_challenges(%{"code" => -32_042})
    end

    test "returns error for malformed challenge objects" do
      error = %{
        "data" => %{
          "challenges" => [%{"not" => "a valid challenge"}]
        }
      }

      assert {:error, :invalid_challenge} = Mcp.extract_challenges(error)
    end

    test "keeps parseable challenges when one entry is malformed (mpp-rs #447)" do
      valid = %{
        "id" => "ch_bin",
        "realm" => "api.example.com",
        "method" => "tempo",
        "intent" => "charge",
        "request" => "eyJ0ZXN0IjoxfQ"
      }

      error = %{
        "data" => %{
          "challenges" => [%{"not" => "a valid challenge"}, valid, %{"id" => 1}]
        }
      }

      assert {:ok, [parsed]} = Mcp.extract_challenges(error)
      assert parsed.id == "ch_bin"
      assert parsed.request == "eyJ0ZXN0IjoxfQ"
    end

    test "returns error when every challenge in the list is malformed" do
      error = %{
        "data" => %{
          "challenges" => [%{"not" => "a valid challenge"}, %{"id" => 1}]
        }
      }

      assert {:error, :invalid_challenge} = Mcp.extract_challenges(error)
    end

    test "returns error when request is a non-map/non-binary value" do
      error = %{
        "data" => %{
          "challenges" => [
            %{
              "id" => "ch_1",
              "realm" => "api.example.com",
              "method" => "tempo",
              "intent" => "charge",
              "request" => []
            }
          ]
        }
      }

      assert {:error, :invalid_challenge} = Mcp.extract_challenges(error)
    end

    test "returns invalid_challenge when challenges value is not a list" do
      error = %{"data" => %{"challenges" => "not-a-list"}}
      assert {:error, :invalid_challenge} = Mcp.extract_challenges(error)
    end

    test "returns error when a native request map has non-string keys" do
      # `JCS.canonicalize/1` raises on non-string keys (RFC 8785 contract), so
      # the JCS pre-check must reject them gracefully instead of leaking the raise.
      error = %{
        "data" => %{
          "challenges" => [
            %{
              "id" => "ch_1",
              "realm" => "api.example.com",
              "method" => "tempo",
              "intent" => "charge",
              "request" => %{amount: "100"}
            }
          ]
        }
      }

      assert {:error, :invalid_challenge} = Mcp.extract_challenges(error)
    end

    test "returns error when request map contains floats" do
      error = %{
        "data" => %{
          "challenges" => [
            %{
              "id" => "ch_1",
              "realm" => "api.example.com",
              "method" => "tempo",
              "intent" => "charge",
              "request" => %{"amount" => 1.5}
            }
          ]
        }
      }

      assert {:error, :invalid_challenge} = Mcp.extract_challenges(error)
    end

    test "returns error when nested request value contains floats" do
      error = %{
        "data" => %{
          "challenges" => [
            %{
              "id" => "ch_1",
              "realm" => "api.example.com",
              "method" => "tempo",
              "intent" => "charge",
              "request" => %{"amount" => "100", "details" => %{"rate" => 0.05}}
            }
          ]
        }
      }

      assert {:error, :invalid_challenge} = Mcp.extract_challenges(error)
    end

    test "returns error when optional field has non-string value" do
      error = %{
        "data" => %{
          "challenges" => [
            %{
              "id" => "ch_1",
              "realm" => "api.example.com",
              "method" => "tempo",
              "intent" => "charge",
              "request" => %{"amount" => "100"},
              "expires" => %{}
            }
          ]
        }
      }

      assert {:error, :invalid_challenge} = Mcp.extract_challenges(error)
    end
  end

  describe "attach_credential/2" do
    test "inserts credential into params._meta" do
      credential = sample_credential()
      params = Mcp.attach_credential(%{"name" => "test_tool"}, credential)

      cred_map = params["_meta"]["org.paymentauth/credential"]
      assert cred_map["challenge"]["id"] == "ch_test_123"
      assert cred_map["payload"] == %{"txHash" => "0xabc123"}
      assert cred_map["source"] == "0x1234567890abcdef"
      assert params["name"] == "test_tool"

      # Echoed challenge request must be native JSON on MCP wire
      assert is_map(cred_map["challenge"]["request"])
    end

    test "preserves existing _meta keys" do
      params = %{"_meta" => %{"progressToken" => "abc"}, "name" => "tool"}
      credential = sample_credential()

      updated = Mcp.attach_credential(params, credential)

      assert updated["_meta"]["progressToken"] == "abc"
      assert updated["_meta"]["org.paymentauth/credential"]["payload"] == %{"txHash" => "0xabc123"}
    end

    test "omits source when nil" do
      credential = %{sample_credential() | source: nil}
      params = Mcp.attach_credential(%{}, credential)

      cred_map = params["_meta"]["org.paymentauth/credential"]
      refute Map.has_key?(cred_map, "source")
    end
  end

  describe "server-side MCP transport adapter: secret key rotation" do
    @previous_key "previous-secret-key-for-mcp-xxxxx"
    @unlisted_key "unlisted-secret-key-for-mcp-xxxxx"

    defp rotation_paid_request(issuing_config) do
      request = sample_json_rpc_request()
      unpaid = Mcp.call(request, issuing_config, fn _ -> flunk("handler ran without payment") end)
      assert {:ok, [challenge]} = Mcp.extract_challenges(unpaid)
      credential = %Credential{challenge: challenge, payload: %{"proof" => "valid"}}
      {challenge, Map.update!(request, "params", &Mcp.attach_credential(&1, credential))}
    end

    test "init/1 validates every listed key" do
      assert_raise ArgumentError, ~r/secret key list must not be empty/, fn -> server_config(secret_key: []) end

      assert_raise ArgumentError, ~r/every MPP secret key in a list/, fn ->
        server_config(secret_key: [@secret_key, "short"])
      end
    end

    test "a challenge issued under a previous key verifies after rotation" do
      {challenge, paid_request} = rotation_paid_request(server_config(secret_key: @previous_key))
      rotated = server_config(secret_key: [@secret_key, @previous_key])

      paid = Mcp.call(paid_request, rotated, fn _ -> %{"content" => []} end)
      assert get_in(paid, ["result", "_meta", Mcp.receipt_meta_key(), "challengeId"]) == challenge.id

      # New challenges come from the first key.
      {fresh, _} = rotation_paid_request(rotated)
      assert :ok = Challenge.verify(fresh, @secret_key)
    end

    test "a previous-key challenge passes the pre-body binding path with digest: true" do
      {challenge, paid_request} = rotation_paid_request(server_config(secret_key: @previous_key, digest: true))
      rotated = server_config(secret_key: [@secret_key, @previous_key], digest: true)

      paid = Mcp.call(paid_request, rotated, fn _ -> %{"content" => []} end)
      assert get_in(paid, ["result", "_meta", Mcp.receipt_meta_key(), "challengeId"]) == challenge.id
    end

    test "a challenge under an unlisted key is rejected" do
      {_challenge, paid_request} = rotation_paid_request(server_config(secret_key: @unlisted_key))
      rotated = server_config(secret_key: [@secret_key, @previous_key])

      response = Mcp.call(paid_request, rotated, fn _ -> flunk("handler must not run") end)
      assert response["error"]["code"] == Mcp.verification_failed_code()
      assert response["error"]["data"]["problem"]["type"] =~ "invalid-challenge"
    end
  end

  describe "server-side MCP transport adapter" do
    test "digest: true issues a challenge without a body digest and accepts it on retry" do
      config = server_config(digest: true)
      request = sample_json_rpc_request()
      unpaid = Mcp.call(request, config, fn _ -> flunk("handler ran without payment") end)

      assert {:ok, [challenge]} = Mcp.extract_challenges(unpaid)
      refute Map.has_key?(hd(unpaid["error"]["data"]["challenges"]), "digest")

      credential = %Credential{challenge: challenge, payload: %{"proof" => "valid"}}
      paid_request = Map.update!(request, "params", &Mcp.attach_credential(&1, credential))
      paid = Mcp.call(paid_request, config, fn _ -> %{"content" => []} end)

      assert get_in(paid, ["result", "_meta", Mcp.receipt_meta_key(), "challengeId"]) == challenge.id
    end

    test "returns mppx-shaped payment-required JSON-RPC error when credential is missing" do
      response =
        Mcp.call(sample_json_rpc_request(), server_config(), fn _request ->
          flunk("handler must not run without a credential")
        end)

      assert response["jsonrpc"] == "2.0"
      assert response["id"] == "req-1"
      assert response["error"]["code"] == -32_042
      assert response["error"]["message"] == "Payment Required"

      data = response["error"]["data"]
      assert data["httpStatus"] == 402
      assert data["problem"]["type"] == "https://paymentauth.org/problems/payment-required"
      assert data["problem"]["title"] == "Payment Required"
      assert data["problem"]["detail"] == "No payment credential provided"

      [challenge] = data["challenges"]
      assert challenge["realm"] == @realm
      assert challenge["method"] == "mock"
      assert challenge["intent"] == "charge"
      assert challenge["request"] == %{"amount" => "1000", "currency" => "usd"}
      assert is_binary(challenge["expires"])
    end

    test "rejects a replayed credential — store-backed replay parity with MPP.Plug" do
      config = server_config(store: start_replay_store!())
      request = json_rpc_request_with_credential()

      first =
        Mcp.call(request, config, fn req ->
          %{"jsonrpc" => "2.0", "id" => req["id"], "result" => %{"content" => []}}
        end)

      assert first["result"]["_meta"]["org.paymentauth/receipt"],
             "first call must verify and attach a receipt"

      second =
        Mcp.call(request, config, fn _req ->
          flunk("handler must not run when the credential is replayed")
        end)

      # refs/mppx/src/Mcp.ts paymentVerificationFailedCode and refs/mpp-rs/src/mcp.rs
      # PAYMENT_VERIFICATION_FAILED_CODE: a replay keeps -32043, with problem type
      # invalid-challenge and fresh challenges.
      assert second["error"]["code"] == -32_043
      assert second["error"]["data"]["problem"]["type"] == "https://paymentauth.org/problems/invalid-challenge"
      assert second["error"]["data"]["problem"]["detail"] == "Payment credential already used"
      assert [_ | _] = fresh = second["error"]["data"]["challenges"]
      used = request["params"]["_meta"][Mcp.credential_meta_key()]["challenge"]["id"]
      assert is_binary(used)
      refute used in Enum.map(fresh, & &1["id"])
      assert Mcp.invalid_challenge?(second)
    end

    test "emits verify start/fail telemetry when a replayed credential is rejected — parity with MPP.Plug" do
      config = server_config(store: start_replay_store!())
      request = json_rpc_request_with_credential()
      challenge_id = get_in(request, ["params", "_meta", "org.paymentauth/credential", "challenge", "id"])

      handler_id = {:mcp_replay_telemetry, make_ref()}
      test_pid = self()

      :telemetry.attach(
        handler_id,
        [:mpp, :verify, :fail],
        fn event, _measurements, metadata, _config -> send(test_pid, {:telemetry, event, metadata}) end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler_id) end)

      first =
        Mcp.call(request, config, fn req ->
          %{"jsonrpc" => "2.0", "id" => req["id"], "result" => %{"content" => []}}
        end)

      assert first["result"], "first call must verify"

      second = Mcp.call(request, config, fn _req -> flunk("handler must not run when the credential is replayed") end)
      assert second["error"]["data"]["problem"]["detail"] == "Payment credential already used"

      assert_receive {:telemetry, [:mpp, :verify, :fail], %{challenge_id: ^challenge_id} = metadata}
      assert metadata.error_type == "https://paymentauth.org/problems/invalid-challenge"
    end

    test "treats non-map JSON-RPC params as carrying no credential" do
      # JSON-RPC params may legally be an array or an explicit null.
      for params <- [[1, 2], nil, "positional"] do
        request = Map.put(sample_json_rpc_request(), "params", params)

        response =
          Mcp.call(request, server_config(), fn _request ->
            flunk("handler must not run without a credential (params: #{inspect(params)})")
          end)

        assert response["error"]["code"] == -32_042
        assert [_challenge] = response["error"]["data"]["challenges"]
      end
    end

    test "rejects a credential whose payload the JCS subset cannot canonicalize instead of crashing" do
      config = server_config(store: start_replay_store!())
      request = json_rpc_request_with_credential(%{"proof" => "valid", "x" => 1.5})

      response = Mcp.call(request, config, fn _request -> flunk("handler must not run") end)

      assert response["error"]["code"] == -32_602
      assert response["error"]["data"]["problem"]["type"] == "https://paymentauth.org/problems/malformed-credential"
    end

    test "client helpers accept the full JSON-RPC error envelope emitted by call/3" do
      response =
        Mcp.call(sample_json_rpc_request(), server_config(), fn _request ->
          flunk("handler must not run without a credential")
        end)

      assert Mcp.payment_required?(response)
      assert {:ok, [challenge]} = Mcp.extract_challenges(response)
      assert challenge.realm == @realm

      refute Mcp.payment_required?(%{"jsonrpc" => "2.0", "id" => 1, "error" => %{"code" => -32_000}})
      assert {:error, :no_challenges} = Mcp.extract_challenges(%{"jsonrpc" => "2.0", "error" => %{"code" => -32_000}})
    end

    test "returns invalid params error when credential metadata is malformed" do
      request =
        Map.update!(sample_json_rpc_request(), "params", fn params ->
          Map.put(params, "_meta", %{"org.paymentauth/credential" => %{"not" => "a credential"}})
        end)

      response =
        Mcp.call(request, server_config(), fn _request ->
          flunk("handler must not run with malformed credential metadata")
        end)

      assert response["error"]["code"] == -32_602
      assert response["error"]["message"] == "Malformed Credential"
      assert response["error"]["data"]["problem"]["type"] == "https://paymentauth.org/problems/malformed-credential"
      assert [_challenge] = response["error"]["data"]["challenges"]
    end

    test "verifies credential then attaches receipt to successful JSON-RPC result metadata" do
      request = json_rpc_request_with_credential()

      response =
        Mcp.call(request, server_config(), fn verified_request ->
          assert get_in(verified_request, ["params", "_meta", "org.paymentauth/credential"])

          %{
            "jsonrpc" => "2.0",
            "id" => verified_request["id"],
            "result" => %{
              "content" => [%{"type" => "text", "text" => "premium data"}],
              "_meta" => %{"existing" => "kept"}
            }
          }
        end)

      assert response["jsonrpc"] == "2.0"
      assert response["id"] == "req-1"
      assert response["result"]["content"] == [%{"type" => "text", "text" => "premium data"}]
      assert response["result"]["_meta"]["existing"] == "kept"

      receipt = response["result"]["_meta"]["org.paymentauth/receipt"]
      assert receipt["status"] == "success"
      assert receipt["method"] == "mock"
      assert receipt["reference"] == "ref_mcp"
      assert receipt["timestamp"] == "2026-04-04T12:00:00Z"

      assert receipt["challengeId"] ==
               get_in(request, ["params", "_meta", "org.paymentauth/credential", "challenge", "id"])
    end

    test "does not attach a receipt when verified handler returns a JSON-RPC error" do
      response =
        Mcp.call(json_rpc_request_with_credential(), server_config(), fn request ->
          %{
            "jsonrpc" => "2.0",
            "id" => request["id"],
            "error" => %{"code" => -32_000, "message" => "handler failed"}
          }
        end)

      assert response["error"]["message"] == "handler failed"
      refute Map.has_key?(response, "result")
    end

    test "returns verification failure error when credential proof is rejected" do
      response =
        %{"proof" => "invalid"}
        |> json_rpc_request_with_credential()
        |> Mcp.call(server_config(), fn _request ->
          flunk("handler must not run when verifier rejects the credential")
        end)

      assert response["error"]["code"] == -32_043
      assert response["error"]["message"] == "Verification Failed"
      assert response["error"]["data"]["httpStatus"] == 402
      assert response["error"]["data"]["problem"]["detail"] == "Invalid proof"
      assert [_challenge] = response["error"]["data"]["challenges"]
    end

    test "returns verification failure error when credential method is unsupported" do
      request = sample_json_rpc_request()
      credential = %Credential{challenge: mock_challenge(method: "other"), payload: %{"proof" => "valid"}}
      request = Map.update!(request, "params", &Mcp.attach_credential(&1, credential))

      response =
        Mcp.call(request, server_config(), fn _request ->
          flunk("handler must not run when credential method is unsupported")
        end)

      assert response["error"]["code"] == -32_043
      assert response["error"]["message"] == "Method Unsupported"
      assert response["error"]["data"]["problem"]["detail"] == "Unknown payment method: other"
    end

    test "maps verifier payment-required and malformed-credential errors to mppx JSON-RPC codes" do
      payment_required =
        %{"proof" => "required"}
        |> json_rpc_request_with_credential()
        |> Mcp.call(server_config(), fn _request -> flunk("handler must not run") end)

      malformed =
        %{"proof" => "malformed"}
        |> json_rpc_request_with_credential()
        |> Mcp.call(server_config(), fn _request -> flunk("handler must not run") end)

      assert payment_required["error"]["code"] == -32_042
      assert payment_required["error"]["message"] == "Payment Required"
      assert malformed["error"]["code"] == -32_602
      assert malformed["error"]["message"] == "Malformed Credential"
    end

    test "maps invalid-payload to -32602 and internal-payment-error to -32603" do
      invalid =
        %{"no_proof" => true}
        |> json_rpc_request_with_credential()
        |> Mcp.call(server_config(), fn _request -> flunk("handler must not run") end)

      {internal, log} =
        ExUnit.CaptureLog.with_log(fn ->
          %{"proof" => "internal"}
          |> json_rpc_request_with_credential()
          |> Mcp.call(server_config(), fn _request -> flunk("handler must not run") end)
        end)

      assert invalid["error"]["code"] == -32_602
      assert invalid["error"]["data"]["problem"]["type"] == "https://paymentauth.org/problems/invalid-payload"
      assert [_challenge] = invalid["error"]["data"]["challenges"]

      assert internal["error"]["code"] == -32_603
      assert internal["error"]["data"]["httpStatus"] == 500
      assert internal["error"]["data"]["problem"]["type"] == "https://paymentauth.org/problems/internal-payment-error"
      assert internal["error"]["data"]["problem"]["title"] == "Internal Payment Error"
      assert internal["error"]["data"]["problem"]["detail"] == "An internal payment error occurred."
      refute Jason.encode!(internal) =~ "private-db-marker-mcp"
      assert log =~ "private-db-marker-mcp"
      assert [_retry] = internal["error"]["data"]["challenges"]
    end

    test "maps sponsor capacity to payment-required with retry timing" do
      response =
        %{"proof" => "capacity"}
        |> json_rpc_request_with_credential()
        |> Mcp.call(server_config(), fn _request -> flunk("handler must not run") end)

      assert response["error"]["code"] == -32_042
      assert response["error"]["data"]["httpStatus"] == 402
      assert response["error"]["data"]["retryAfter"] == 23

      problem = response["error"]["data"]["problem"]
      assert problem["type"] == "https://zenhive.github.io/mpp/problems/sponsor-capacity-exhausted"
      refute Map.has_key?(problem, "retryAfter")
    end

    test "attaches envelope _meta when a nested non-map result cannot carry result._meta" do
      # wrap_handler_response/2 accepts these JSON-RPC result shapes. Nested
      # receipt attachment used to raise FunctionClauseError after mark_used/2.
      for result <- ["ok", [1, 2], 42, true, nil] do
        config = server_config(store: start_replay_store!())
        request = json_rpc_request_with_credential()

        response = Mcp.call(request, config, fn _request -> result end)

        assert response["jsonrpc"] == "2.0"
        assert response["id"] == "req-1"
        assert response["result"] === result
        refute Map.has_key?(response, "error")

        receipt = response["_meta"][Mcp.receipt_meta_key()]
        assert receipt["status"] == "success"
        assert receipt["method"] == "mock"
        assert receipt["reference"] == "ref_mcp"

        replay = Mcp.call(request, config, fn _req -> flunk("handler must not run on replay") end)
        assert replay["error"]["code"] == -32_043
        assert replay["error"]["data"]["problem"]["detail"] == "Payment credential already used"
      end
    end

    test "normalizes handler result maps and tagged tuples before attaching receipt" do
      bare_result =
        Mcp.call(json_rpc_request_with_credential(), server_config(), fn _request -> %{"content" => []} end)

      ok_tuple =
        Mcp.call(json_rpc_request_with_credential(), server_config(), fn _request ->
          {:ok, %{"result" => %{"content" => []}}}
        end)

      error_tuple =
        Mcp.call(json_rpc_request_with_credential(), server_config(), fn _request ->
          {:error, %{"error" => %{"code" => -32_000}}}
        end)

      assert bare_result["jsonrpc"] == "2.0"
      assert bare_result["result"]["_meta"]["org.paymentauth/receipt"]["reference"] == "ref_mcp"
      assert ok_tuple["jsonrpc"] == "2.0"
      assert ok_tuple["id"] == "req-1"
      assert ok_tuple["result"]["_meta"]["org.paymentauth/receipt"]["reference"] == "ref_mcp"
      assert error_tuple["jsonrpc"] == "2.0"
      assert error_tuple["id"] == "req-1"
      assert error_tuple["error"]["code"] == -32_000
      refute Map.has_key?(error_tuple, "result")
    end

    test "rejects malformed challenge fields from MCP metadata without raising" do
      assert {:error, :invalid_challenge} =
               Mcp.extract_challenges(%{
                 "_meta" => %{
                   "org.paymentauth/payment-required" => %{
                     "challenges" => [
                       %{
                         "id" => "",
                         "realm" => "api.example.com",
                         "method" => "mock",
                         "intent" => "charge",
                         "request" => %{"amount" => "1000", "currency" => "usd"}
                       }
                     ]
                   }
                 }
               })

      assert {:error, :invalid_challenge} =
               Mcp.extract_challenges(%{
                 "_meta" => %{"org.paymentauth/payment-required" => %{"challenges" => "bad"}}
               })

      assert {:error, :no_challenges} =
               Mcp.extract_challenges(%{
                 "_meta" => %{"org.paymentauth/payment-required" => %{}}
               })
    end

    @tag :cross_validation
    test "raw JSON-RPC envelope matches mppx server transport contract" do
      # Contract source: refs/mppx/src/server/Transport.ts `mcp()`.
      # The fixture asserts the same top-level envelope, error code field,
      # data.challenge placement, and result._meta receipt placement.
      source = read_mppx_transport_source!()

      assert source =~ "export function mcp()"
      assert source =~ "jsonrpc: '2.0'"
      assert source =~ "id: input.id"
      assert source =~ "code: core_Mcp.errorCode(error)"
      assert source =~ "challenges: [challenge]"
      assert source =~ "[core_Mcp.receiptMetaKey]: mcpReceipt"

      error_response =
        Mcp.call(sample_json_rpc_request(), server_config(), fn _request ->
          flunk("handler must not run without payment")
        end)

      assert %{
               "jsonrpc" => "2.0",
               "id" => "req-1",
               "error" => %{
                 "code" => -32_042,
                 "data" => %{
                   "httpStatus" => 402,
                   "challenges" => [_],
                   "problem" => %{"type" => "https://paymentauth.org/problems/payment-required"}
                 }
               }
             } = error_response

      receipt_response =
        Mcp.call(json_rpc_request_with_credential(), server_config(), fn request ->
          %{"jsonrpc" => "2.0", "id" => request["id"], "result" => %{"content" => []}}
        end)

      assert %{
               "jsonrpc" => "2.0",
               "id" => "req-1",
               "result" => %{
                 "_meta" => %{
                   "org.paymentauth/receipt" => %{
                     "status" => "success",
                     "method" => "mock",
                     "reference" => "ref_mcp",
                     "challengeId" => _
                   }
                 }
               }
             } = receipt_response
    end

    @tag :cross_validation
    test "error_code/1 matches mppx Mcp.errorCode behaviour, not just exported constants" do
      mcp_source = read_mppx_source!("src/Mcp.ts")
      errors_source = read_mppx_source!("src/Errors.ts")

      assert mcp_source =~ "export function errorCode"
      assert mcp_source =~ "Errors.MalformedCredentialError"
      assert mcp_source =~ "Errors.InvalidPayloadError"
      assert mcp_source =~ "Errors.InternalPaymentError"

      our_by_uri =
        Map.new(Errors.types(), fn type ->
          error = Errors.new(type, "detail")
          {error.type, error}
        end)

      for {class, uri} <- mppx_payment_error_classes(errors_source) do
        mppx_code = eval_mppx_error_code(mcp_source, class)

        case our_by_uri do
          %{^uri => error} ->
            assert Mcp.error_code(error) == mppx_code,
                   "#{class} (#{uri}): MPP.Mcp.error_code/1=#{Mcp.error_code(error)} mppx errorCode=#{mppx_code}"

          _missing ->
            flunk("mppx #{class} type #{uri} has no MPP.Errors counterpart")
        end
      end

      assert eval_mppx_error_code(mcp_source, nil) == Mcp.error_code(nil)
    end
  end

  # -------------------------------------------------------------------
  # Round-Trip
  # -------------------------------------------------------------------

  describe "round-trip" do
    test "challenge → error → extract → credential → extract → receipt" do
      challenge = sample_challenge()

      # Server: issue payment-required error
      error = Mcp.payment_required_error(challenge)
      assert Mcp.payment_required?(error)

      # Client: extract challenges from error
      assert {:ok, [parsed_challenge]} = Mcp.extract_challenges(error)
      assert parsed_challenge.id == challenge.id
      assert parsed_challenge.method == challenge.method
      # request survives base64url → native JSON → base64url round-trip
      assert parsed_challenge.request == challenge.request

      # Client: "pay" and attach credential to request
      credential = %Credential{
        challenge: parsed_challenge,
        payload: %{"txHash" => "0xdeadbeef"},
        source: "0xclient"
      }

      params = Mcp.attach_credential(%{"name" => "api_call"}, credential)

      # Server: extract credential from request
      assert {:ok, extracted} = Mcp.extract_credential(params)
      assert extracted.challenge.id == challenge.id
      assert extracted.payload == %{"txHash" => "0xdeadbeef"}

      # Server: verify and attach receipt to result
      receipt = Receipt.new(method: "tempo", reference: "0xtx_final", timestamp: "2026-04-04T12:00:00Z")
      result = Mcp.attach_receipt(%{"content" => "resource_data"}, receipt, challenge.id)

      mcp_receipt = result["_meta"]["org.paymentauth/receipt"]
      assert mcp_receipt["status"] == "success"
      assert mcp_receipt["method"] == "tempo"
      assert mcp_receipt["challengeId"] == challenge.id
      assert result["content"] == "resource_data"
    end
  end
end
