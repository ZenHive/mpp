defmodule MPP.ChallengeTest do
  use ExUnit.Case, async: true

  alias MPP.Challenge

  @secret_key "test-secret-key-for-hmac-xxxxxxx"
  @base_params [
    realm: "api.example.com",
    method: "stripe",
    intent: "charge",
    request: "eyJhbW91bnQiOiIxMDAwIiwiY3VycmVuY3kiOiJ1c2QifQ"
  ]

  describe "create/2" do
    test "creates challenge with computed HMAC ID" do
      challenge = Challenge.create(@base_params, @secret_key)

      assert challenge.id
      assert is_binary(challenge.id)
      assert challenge.realm == "api.example.com"
      assert challenge.method == "stripe"
      assert challenge.intent == "charge"
      assert challenge.request == "eyJhbW91bnQiOiIxMDAwIiwiY3VycmVuY3kiOiJ1c2QifQ"
    end

    test "ID is deterministic — same inputs produce same ID" do
      challenge1 = Challenge.create(@base_params, @secret_key)
      challenge2 = Challenge.create(@base_params, @secret_key)

      assert challenge1.id == challenge2.id
    end

    test "different secret keys produce different IDs" do
      challenge1 = Challenge.create(@base_params, "key-one-padded-to-32-bytes-xxxxxxxxxxxxxxxx")
      challenge2 = Challenge.create(@base_params, "key-two-padded-to-32-bytes-xxxxxxxxxxxxxxxx")

      refute challenge1.id == challenge2.id
    end

    test "accepts optional fields" do
      params =
        @base_params ++
          [
            description: "Pay for API call",
            digest: "sha-256=abc123",
            expires: "2026-12-31T23:59:59Z",
            opaque: "eyJzZXNzaW9uIjoiYWJjIn0"
          ]

      challenge = Challenge.create(params, @secret_key)

      assert challenge.description == "Pay for API call"
      assert challenge.digest == "sha-256=abc123"
      assert challenge.expires == "2026-12-31T23:59:59Z"
      assert challenge.opaque == "eyJzZXNzaW9uIjoiYWJjIn0"
    end

    test "optional fields affect the HMAC ID" do
      without_expires = Challenge.create(@base_params, @secret_key)
      with_expires = Challenge.create(@base_params ++ [expires: "2026-12-31T23:59:59Z"], @secret_key)

      refute without_expires.id == with_expires.id
    end

    test "Payment-Authorization header is bound into the HMAC ID" do
      without = Challenge.create(@base_params, @secret_key)
      with_header = Challenge.create(@base_params ++ [header: "Payment-Authorization"], @secret_key)

      refute without.id == with_header.id
      assert with_header.header == "Payment-Authorization"
      assert :ok = Challenge.verify(with_header, @secret_key)
    end

    test "Authorization is the implicit default and is not stored" do
      implicit = Challenge.create(@base_params, @secret_key)
      explicit = Challenge.create(@base_params ++ [header: "authorization"], @secret_key)

      assert explicit.header == nil
      assert explicit.id == implicit.id
      assert Challenge.credential_header(explicit) == "Authorization"
      assert Challenge.payable?(explicit)
    end

    test "create drops a header other than Payment-Authorization and does not HMAC-bind it" do
      implicit = Challenge.create(@base_params, @secret_key)
      challenge = Challenge.create(@base_params ++ [header: "Cookie"], @secret_key)

      assert challenge.header == nil
      assert challenge.id == implicit.id
      assert Challenge.credential_header(challenge) == "Authorization"
      assert Challenge.payable?(challenge)
      refute MPP.Headers.format_challenge(challenge) =~ "header="
    end

    test "Payment-Authorization matches case-insensitively and preserves spelling" do
      canonical = Challenge.create(@base_params ++ [header: "Payment-Authorization"], @secret_key)
      lower = Challenge.create(@base_params ++ [header: "payment-authorization"], @secret_key)

      assert lower.header == "payment-authorization"
      assert Challenge.payable?(lower)
      assert Challenge.credential_header(lower) == "payment-authorization"
      refute lower.id == canonical.id
      assert :ok = Challenge.verify(lower, @secret_key)
      assert MPP.Headers.format_challenge(lower) =~ ~s(header="payment-authorization")
    end

    test "a stored header other than Payment-Authorization is not emitted or paid" do
      challenge = %{Challenge.create(@base_params, @secret_key) | header: "Cookie"}

      assert Challenge.credential_header(challenge) == "Authorization"
      refute Challenge.payable?(challenge)
      refute MPP.Headers.format_challenge(challenge) =~ "header="
    end

    test "ID is valid base64url without padding" do
      challenge = Challenge.create(@base_params, @secret_key)

      refute String.contains?(challenge.id, "+")
      refute String.contains?(challenge.id, "/")
      refute String.contains?(challenge.id, "=")
    end

    test "overwrites any provided id" do
      params = @base_params ++ [id: "should-be-overwritten"]
      challenge = Challenge.create(params, @secret_key)

      refute challenge.id == "should-be-overwritten"
    end

    test "raises on missing required fields" do
      assert_raise ArgumentError, fn -> Challenge.create([realm: "r"], @secret_key) end
    end
  end

  describe "same_payment?/2" do
    # Charge vectors from refs/mppx/src/Challenge.test.ts, describe('isSamePayment').
    setup do
      request = %{"amount" => "1000", "currency" => "0x20c0000000000000000000000000000000000001"}

      approved = %Challenge{
        id: "ch_1",
        realm: "api.example.com",
        method: "tempo",
        intent: "charge",
        request: encode_json(request),
        expires: "2026-12-02T23:00:00.000Z",
        opaque: encode_json(%{"order" => "one", "_mpp_nonce" => "a"})
      }

      %{approved: approved, request: request}
    end

    test "matches reissued challenges as received over HTTP", %{approved: approved} do
      assert {:ok, received} = MPP.Headers.parse_challenge(MPP.Headers.format_challenge(approved))

      for key <- ~w(_mpp_nonce _mppx_nonce _mppx_identity _mppx_expiry_grace) do
        fresh = %{
          approved
          | id: "ch_2",
            expires: "2026-12-02T23:05:00.000Z",
            opaque: encode_json(%{"order" => "one", key => "b"})
        }

        assert {:ok, next} = MPP.Headers.parse_challenge(MPP.Headers.format_challenge(fresh))
        assert Challenge.same_payment?(received, next), key
      end
    end

    test "detects a change to any payment term", %{approved: approved, request: request} do
      for {field, value} <- [
            request: encode_json(%{request | "amount" => "2000"}),
            realm: "other.example.com",
            method: "stripe",
            intent: "session",
            description: "Something else",
            digest: "sha-256=:YWJj:",
            header: "Payment-Authorization",
            opaque: encode_json(%{"order" => "two", "_mpp_nonce" => "a"}),
            opaque: encode_json(%{"order" => "one", "_mppx_scope" => "GET /other"})
          ] do
        refute Challenge.same_payment?(approved, Map.replace!(approved, field, value)), inspect(field)
      end
    end

    test "compares request objects by content and preserves array order", %{approved: base} do
      approved = %{base | request: Base.url_encode64(~s({"a":[1,2],"b":3}), padding: false)}
      next = %{base | request: Base.url_encode64(~s({ "b": 3, "a": [1, 2] }), padding: false)}
      assert Challenge.same_payment?(approved, next)
      refute Challenge.same_payment?(approved, %{next | request: encode_json(%{"a" => [2, 1], "b" => 3})})
    end

    test "treats empty stable metadata as absent and preserves non-object opaque bytes", %{approved: base} do
      for metadata <- [%{}, %{"_mpp_nonce" => "a"}] do
        assert Challenge.same_payment?(%{base | opaque: nil}, %{base | opaque: encode_json(metadata)})
      end

      for raw <- ["[1]", "null", "raw text"] do
        approved = %{base | opaque: Base.url_encode64(raw, padding: false)}
        assert Challenge.same_payment?(approved, approved)
        refute Challenge.same_payment?(approved, %{base | opaque: Base.url_encode64(raw <> " ", padding: false)})
      end
    end

    test "compares advertised headers by spelling and recognizes implicit Authorization", %{approved: base} do
      assert Challenge.same_payment?(base, %{base | header: "authorization"})
      refute Challenge.same_payment?(%{base | header: "Payment-Authorization"}, %{base | header: "payment-authorization"})
    end

    test "excludes just the Tempo session snapshot and drops empty methodDetails", %{approved: base} do
      session = %{base | intent: "session", request: encode_json(%{})}
      snapshot = %{"sessionSnapshot" => %{"spent" => "1"}}
      next = %{session | request: encode_json(%{"methodDetails" => snapshot})}
      assert Challenge.same_payment?(session, next)
      assert Challenge.same_payment?(next, %{session | request: encode_json(%{"methodDetails" => %{}})})
      advanced = put_in(snapshot["sessionSnapshot"]["spent"], "2")
      assert Challenge.same_payment?(next, %{session | request: encode_json(%{"methodDetails" => advanced})})

      scoped = %{session | request: encode_json(%{"methodDetails" => %{"chainId" => 1}})}
      with_snapshot = %{session | request: encode_json(%{"methodDetails" => Map.put(snapshot, "chainId", 1)})}
      assert Challenge.same_payment?(scoped, with_snapshot)
      refute Challenge.same_payment?(next, with_snapshot)
      refute Challenge.same_payment?(next, %{session | request: encode_json(snapshot)})

      for {method, intent} <- [{"tempo", "charge"}, {"xrpl", "session"}] do
        refute Challenge.same_payment?(%{session | method: method, intent: intent}, %{
                 next
                 | method: method,
                   intent: intent
               })
      end
    end

    test "rejects unreadable requests and unpayable challenges", %{approved: base} do
      for invalid <- [
            %{base | request: "!"},
            %{base | request: encode_json([])},
            %{base | legacy_unicode_escape: true},
            %{base | header: "Cookie"}
          ] do
        refute Challenge.same_payment?(invalid, invalid)
      end
    end
  end

  defp encode_json(value), do: value |> Jason.encode!() |> Base.url_encode64(padding: false)

  describe "validate_secret_key!/1" do
    test "create/2 refuses a secret key shorter than 32 bytes" do
      for key <- ["", "short", String.duplicate("k", 31)] do
        assert_raise ArgumentError, ~r/secret key must be a binary of at least 32 bytes/, fn ->
          Challenge.create(@base_params, key)
        end
      end

      assert %Challenge{} = Challenge.create(@base_params, String.duplicate("k", 32))
    end

    test "returns a long enough key and raises for anything else" do
      key = String.duplicate("k", 32)
      assert Challenge.validate_secret_key!(key) == key
      assert_raise ArgumentError, fn -> apply(Challenge, :validate_secret_key!, [nil]) end
    end

    test "compute_id/2 is the id create/2 assigns" do
      challenge = Challenge.create(@base_params, @secret_key)
      assert Challenge.compute_id(%{challenge | id: nil}, @secret_key) == challenge.id
    end
  end

  describe "verify/2" do
    test "returns :ok for valid challenge" do
      challenge = Challenge.create(@base_params, @secret_key)

      assert :ok = Challenge.verify(challenge, @secret_key)
    end

    test "returns error for tampered realm" do
      challenge = Challenge.create(@base_params, @secret_key)
      tampered = %{challenge | realm: "evil.example.com"}

      assert {:error, :invalid_challenge} = Challenge.verify(tampered, @secret_key)
    end

    test "returns error for tampered method" do
      challenge = Challenge.create(@base_params, @secret_key)
      tampered = %{challenge | method: "tempo"}

      assert {:error, :invalid_challenge} = Challenge.verify(tampered, @secret_key)
    end

    test "returns error for tampered request" do
      challenge = Challenge.create(@base_params, @secret_key)
      tampered = %{challenge | request: "dGFtcGVyZWQ"}

      assert {:error, :invalid_challenge} = Challenge.verify(tampered, @secret_key)
    end

    test "the challenge ID binds the raw request string even for equivalent JSON" do
      # We intentionally bind the raw string because the verifier pins it to the
      # canonical request. mppx and mpp-rs canonicalize before computing the ID.
      challenge = Challenge.create(@base_params, @secret_key)
      equivalent = Base.url_encode64(~s({"currency":"usd","amount":"1000"}), padding: false)

      assert {:ok, request} = MPP.Codec.decode_base64_json(challenge.request)
      assert {:ok, ^request} = MPP.Codec.decode_base64_json(equivalent)
      assert {:error, :invalid_challenge} = Challenge.verify(%{challenge | request: equivalent}, @secret_key)
    end

    test "returns error for tampered ID" do
      challenge = Challenge.create(@base_params, @secret_key)
      tampered = %{challenge | id: "dGFtcGVyZWQtaWQ"}

      assert {:error, :invalid_challenge} = Challenge.verify(tampered, @secret_key)
    end

    test "returns error for wrong secret key" do
      challenge = Challenge.create(@base_params, @secret_key)

      assert {:error, :invalid_challenge} = Challenge.verify(challenge, "wrong-key")
    end

    test "returns error for nil ID" do
      challenge = Challenge.create(@base_params, @secret_key)
      no_id = %{challenge | id: nil}

      assert {:error, :invalid_challenge} = Challenge.verify(no_id, @secret_key)
    end

    test "verify works with all optional fields set" do
      params =
        @base_params ++
          [
            description: "Pay here",
            digest: "sha-256=xyz",
            expires: "2026-06-01T00:00:00Z",
            opaque: "eyJrZXkiOiJ2YWx1ZSJ9"
          ]

      challenge = Challenge.create(params, @secret_key)
      assert :ok = Challenge.verify(challenge, @secret_key)
    end

    test "tampered optional field fails verification" do
      params = @base_params ++ [expires: "2026-06-01T00:00:00Z"]
      challenge = Challenge.create(params, @secret_key)
      tampered = %{challenge | expires: "2099-01-01T00:00:00Z"}

      assert {:error, :invalid_challenge} = Challenge.verify(tampered, @secret_key)
    end

    test "tampered header fails verification" do
      challenge = Challenge.create(@base_params ++ [header: "Payment-Authorization"], @secret_key)
      tampered = %{challenge | header: nil}

      assert {:error, :invalid_challenge} = Challenge.verify(tampered, @secret_key)
    end
  end

  describe "verify_server_binding/3" do
    test "passes when echoed realm is tampered but server realm matches HMAC input" do
      challenge = Challenge.create(@base_params, @secret_key)
      tampered = %{challenge | realm: "evil.example.com"}

      assert :ok = Challenge.verify_server_binding(tampered, @secret_key, "api.example.com")
    end

    test "fails when server realm does not match HMAC binding" do
      challenge = Challenge.create(@base_params, @secret_key)

      assert {:error, :invalid_challenge} =
               Challenge.verify_server_binding(challenge, @secret_key, "other.example.com")
    end
  end

  describe "validate_fields/1 (parse-time field shapes, Task 72)" do
    defp valid_challenge, do: Challenge.create(@base_params, @secret_key)

    test "accepts a well-formed challenge" do
      assert :ok = Challenge.validate_fields(valid_challenge())
    end

    test "a custom intent parses unless it is empty or holds the HMAC separator" do
      for intent <- ["payment plan", "charge.now", ~s(say "hi" \\ there)] do
        challenge = Challenge.create(Keyword.put(@base_params, :intent, intent), @secret_key)
        assert :ok = Challenge.validate_fields(challenge)
        assert {:ok, parsed} = challenge |> MPP.Headers.format_challenge() |> MPP.Headers.parse_challenge()
        assert parsed.intent == intent
        assert parsed.id == challenge.id
      end

      for intent <- ["", "charge|extra", <<0xFF, 0xFE>>] do
        assert {:error, :invalid_intent} = Challenge.validate_fields(%{valid_challenge() | intent: intent})
      end
    end

    test "a custom intent is escaped on the wire and refused with CR or LF" do
      challenge = Challenge.create(Keyword.put(@base_params, :intent, ~s(a"b\\c)), @secret_key)
      assert MPP.Headers.format_challenge(challenge) =~ ~s(intent="a\\"b\\\\c")

      for intent <- ["pay\r\nX-Injected: 1", "pay\nplan"] do
        challenge = %{valid_challenge() | intent: intent}
        assert_raise ArgumentError, ~r/CR\/LF/, fn -> MPP.Headers.format_challenge(challenge) end
      end
    end

    test "rejects non-string intent, opaque and credential header fields" do
      for value <- [123, [], %{}] do
        assert {:error, :invalid_intent} = Challenge.validate_fields(%{valid_challenge() | intent: value})
        assert {:error, :invalid_opaque} = Challenge.validate_fields(%{valid_challenge() | opaque: value})
        assert {:error, :invalid_header} = Challenge.validate_fields(%{valid_challenge() | header: value})
      end
    end

    test "empty credential header validates and creates the default HMAC binding" do
      assert :ok = Challenge.validate_fields(%{valid_challenge() | header: ""})
      assert Challenge.create(@base_params ++ [header: ""], @secret_key) == valid_challenge()
    end

    test "accepts an optional sha-256 digest" do
      challenge = %{valid_challenge() | digest: "sha-256=abc123"}
      assert :ok = Challenge.validate_fields(challenge)
    end

    test "rejects empty id" do
      assert {:error, :empty_id} = Challenge.validate_fields(%{valid_challenge() | id: ""})
    end

    test "rejects nil id" do
      assert {:error, :empty_id} = Challenge.validate_fields(%{valid_challenge() | id: nil})
    end

    test "rejects empty method" do
      assert {:error, :invalid_method} = Challenge.validate_fields(%{valid_challenge() | method: ""})
    end

    test "rejects uppercase method (grammar [a-z][a-z0-9:_-]*)" do
      assert {:error, :invalid_method} = Challenge.validate_fields(%{valid_challenge() | method: "Stripe"})
    end

    # Core draft `payment-method-id = 1*LOWERALPHA`; mppx `methodPattern = /^[a-z]+$/`
    # (refs/mppx/src/Challenge.ts), mpp-rs `is_valid_method_id`
    # (refs/mpp-rs/src/protocol/core/types.rs).
    test "accepts method names of lowercase letters" do
      for method <- ["tempo", "a", "nearintents"] do
        assert :ok = Challenge.validate_fields(%{valid_challenge() | method: method}), method
      end
    end

    test "rejects method names holding anything but lowercase letters" do
      for method <- ["", "123", "-tempo", ":tempo", "_tempo", "*", "tempo!", "Tempo", "x402", "tempo-v2", "mock_b", "a:b"] do
        assert {:error, :invalid_method} = Challenge.validate_fields(%{valid_challenge() | method: method}), method
      end
    end

    test "rejects request that is not base64url" do
      assert {:error, :invalid_request} = Challenge.validate_fields(%{valid_challenge() | request: "@@not-base64@@"})
    end

    test "rejects request that decodes to non-JSON" do
      request = Base.url_encode64("not json at all", padding: false)
      assert {:error, :invalid_request} = Challenge.validate_fields(%{valid_challenge() | request: request})
    end

    test "rejects request whose JSON is not an object" do
      request = Base.url_encode64(Jason.encode!([1, 2, 3]), padding: false)
      assert {:error, :invalid_request} = Challenge.validate_fields(%{valid_challenge() | request: request})
    end

    test "rejects a non-sha-256 digest" do
      assert {:error, :invalid_digest} = Challenge.validate_fields(%{valid_challenge() | digest: "sha-512=abc"})
    end

    test "rejects a malformed expires timestamp (mpp-rs #377)" do
      assert {:error, :invalid_expires} = Challenge.validate_fields(%{valid_challenge() | expires: "not-a-date"})
    end

    test "accepts a valid RFC 3339 expires" do
      assert :ok = Challenge.validate_fields(%{valid_challenge() | expires: "2026-12-31T23:59:59Z"})
    end

    test "accepts a nil expires" do
      assert :ok = Challenge.validate_fields(%{valid_challenge() | expires: nil})
    end

    test "rejects a non-binary expires (defensive)" do
      assert {:error, :invalid_expires} = Challenge.validate_fields(%{valid_challenge() | expires: 123})
    end

    test "rejects a non-binary method (defensive)" do
      assert {:error, :invalid_method} = Challenge.validate_fields(%{valid_challenge() | method: 123})
    end

    test "rejects a non-binary request (defensive)" do
      assert {:error, :invalid_request} = Challenge.validate_fields(%{valid_challenge() | request: 123})
    end
  end

  describe "key rotation (several secret keys)" do
    @previous_key "previous-secret-key-for-hmac-xxxx"
    @unlisted_key "unlisted-secret-key-for-hmac-xxxx"

    test "create/2 signs with the first key of a list" do
      challenge = Challenge.create(@base_params, [@secret_key, @previous_key])

      assert challenge.id == Challenge.create(@base_params, @secret_key).id
      refute challenge.id == Challenge.create(@base_params, @previous_key).id
    end

    test "verify/2 accepts a challenge issued under any listed key, in any position" do
      current = Challenge.create(@base_params, @secret_key)
      previous = Challenge.create(@base_params, @previous_key)

      for keys <- [
            [@secret_key, @previous_key],
            [@previous_key, @secret_key],
            [@unlisted_key, @previous_key, @secret_key]
          ] do
        assert :ok = Challenge.verify(current, keys)
        assert :ok = Challenge.verify(previous, keys)
      end
    end

    test "verify/2 rejects a challenge issued under an unlisted key" do
      challenge = Challenge.create(@base_params, @unlisted_key)

      assert {:error, :invalid_challenge} = Challenge.verify(challenge, [@secret_key, @previous_key])
      assert {:error, :invalid_challenge} = Challenge.verify(challenge, [@secret_key])
    end

    test "verify/2 rejects a tampered challenge under every listed key" do
      challenge = Challenge.create(@base_params, @previous_key)
      tampered = %{challenge | request: "eyJhbW91bnQiOiIxIn0"}

      assert {:error, :invalid_challenge} = Challenge.verify(tampered, [@secret_key, @previous_key])
    end

    test "verify/2 with an empty key list matches nothing" do
      challenge = Challenge.create(@base_params, @secret_key)

      assert {:error, :invalid_challenge} = Challenge.verify(challenge, [])
      assert {:error, :invalid_challenge} = Challenge.verify_server_binding(challenge, [], "api.example.com")
    end

    # A key after the matching one is still fed to the HMAC: verification does
    # not stop at the first match, so an unusable later entry surfaces.
    test "verification evaluates every key and does not stop at the first match" do
      challenge = Challenge.create(@base_params, @secret_key)

      assert :ok = Challenge.verify(challenge, [@secret_key, @previous_key])
      assert_raise FunctionClauseError, fn -> Challenge.verify(challenge, [@secret_key, :not_a_key]) end

      assert_raise FunctionClauseError, fn ->
        Challenge.verify_server_binding(challenge, [@secret_key, :not_a_key], "api.example.com")
      end
    end

    test "verify_server_binding/3 accepts a previous key and rejects an unlisted one" do
      previous = Challenge.create(@base_params, @previous_key)
      unlisted = Challenge.create(@base_params, @unlisted_key)
      keys = [@secret_key, @previous_key]

      assert :ok = Challenge.verify_server_binding(previous, keys, "api.example.com")
      assert :ok = Challenge.verify_server_binding(%{previous | realm: "evil.example.com"}, keys, "api.example.com")
      assert {:error, :invalid_challenge} = Challenge.verify_server_binding(previous, keys, "other.example.com")
      assert {:error, :invalid_challenge} = Challenge.verify_server_binding(unlisted, keys, "api.example.com")
    end

    test "validate_secret_key!/1 returns a valid list unchanged" do
      keys = [@secret_key, @previous_key]
      assert Challenge.validate_secret_key!(keys) == keys
      assert Challenge.validate_secret_key!([@secret_key]) == [@secret_key]
    end

    test "validate_secret_key!/1 refuses an empty list" do
      assert_raise ArgumentError, ~r/secret key list must not be empty/, fn ->
        apply(Challenge, :validate_secret_key!, [[]])
      end

      # Built at runtime: a literal [] is refused by the compiler's type check.
      no_keys = Enum.reject([@secret_key], &is_binary/1)
      assert_raise ArgumentError, ~r/secret key list must not be empty/, fn -> Challenge.create(@base_params, no_keys) end
    end

    test "validate_secret_key!/1 validates every entry, not only the first" do
      for bad <- ["", String.duplicate("k", 31), nil, :atom, 42, [@previous_key]],
          keys <- [[bad, @secret_key], [@secret_key, bad], [@secret_key, @previous_key, bad]] do
        assert_raise ArgumentError, ~r/every MPP secret key in a list must be a binary of at least 32 bytes/, fn ->
          Challenge.validate_secret_key!(keys)
        end

        assert_raise ArgumentError, ~r/every MPP secret key in a list/, fn -> Challenge.create(@base_params, keys) end
      end
    end
  end

  describe "verify_server_binding/3 nil id" do
    test "rejects a challenge with a nil id" do
      challenge = %{Challenge.create(@base_params, @secret_key) | id: nil}

      assert {:error, :invalid_challenge} =
               Challenge.verify_server_binding(challenge, @secret_key, "api.example.com")
    end
  end
end
