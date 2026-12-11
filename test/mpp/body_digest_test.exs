defmodule MPP.BodyDigestTest do
  use ExUnit.Case, async: true

  alias MPP.BodyDigest

  describe "compute/1" do
    test "returns sha-256 prefixed digest for string body" do
      digest = BodyDigest.compute("hello")
      assert String.starts_with?(digest, "sha-256=")
    end

    test "produces consistent output for same input" do
      digest1 = BodyDigest.compute("test body")
      digest2 = BodyDigest.compute("test body")
      assert digest1 == digest2
    end

    test "produces different output for different input" do
      digest1 = BodyDigest.compute("body a")
      digest2 = BodyDigest.compute("body b")
      refute digest1 == digest2
    end

    test "JSON-encodes maps before hashing" do
      map_digest = BodyDigest.compute(%{"amount" => "1000"})
      string_digest = BodyDigest.compute(Jason.encode!(%{"amount" => "1000"}))
      assert map_digest == string_digest
    end

    # mppx `compute` (refs/mppx/src/BodyDigest.ts) and mpp-rs `compute`
    # (refs/mpp-rs/src/body_digest.rs `test_compute`) write the RFC 9530 byte
    # sequence over padded standard Base64.
    test "issues the RFC 9530 byte sequence over padded standard base64" do
      assert BodyDigest.compute("hello") == "sha-256=:LPJNul+wow4m6DsqxbninhsWHlwfp0JecwQzYpOLmCQ=:"
      assert BodyDigest.compute("") == "sha-256=:47DEQpj8HBSa+/TImW+5JCeuQeRkm5NMpJWZG3hSuFU=:"
    end

    # Vectors of refs/mpp-rs/src/server/mpp/tests/body_digest.rs.
    test "verify/2 accepts the bare and the RFC 9530 form, padded or not" do
      hash = "LPJNul+wow4m6DsqxbninhsWHlwfp0JecwQzYpOLmCQ"

      for digest <- ["sha-256=#{hash}=", "sha-256=#{hash}", "sha-256=:#{hash}=:", "sha-256=:#{hash}:"] do
        assert BodyDigest.verify(digest, "hello")
        refute BodyDigest.verify(digest, "hello!")
      end
    end

    # Vectors from refs/mppx/src/BodyDigest.test.ts:4-14,44-75 and
    # refs/mpp-rs/src/body_digest.rs:80-125.
    test "verify/2 accepts the reference SDKs' digests" do
      assert BodyDigest.compute(~s({"amount":"1000"})) == "sha-256=:Bxp4xJtbVfsB9npD5AEWUnIk76Cuv8Au4ECDA+F0biY=:"
      assert BodyDigest.verify("sha-256=Bxp4xJtbVfsB9npD5AEWUnIk76Cuv8Au4ECDA+F0biY=", ~s({"amount":"1000"}))
      assert BodyDigest.verify("sha-256=:47DEQpj8HBSa+/TImW+5JCeuQeRkm5NMpJWZG3hSuFU=:", "")
      assert BodyDigest.verify("sha-256=:LPJNul+wow4m6DsqxbninhsWHlwfp0JecwQzYpOLmCQ=:", "hello")
      assert BodyDigest.verify("sha-256=:LPJNul+wow4m6DsqxbninhsWHlwfp0JecwQzYpOLmCQ:", "hello")
    end

    test "verify/2 rejects the reference SDKs' malformed byte sequences" do
      hash = "LPJNul+wow4m6DsqxbninhsWHlwfp0JecwQzYpOLmCQ="

      for digest <- [
            "sha-256=:#{hash}",
            "sha-256=#{hash}:",
            "sha-256=::#{hash}::",
            "sha-256=:#{hash}::",
            "sha-256=::#{hash}:",
            "SHA-256=:#{hash}:",
            "sha-512=:#{hash}:",
            " sha-256=:#{hash}:",
            "sha-256=:#{hash}: ",
            "sha-256=#{hash} ",
            "sha-256=:#{hash}:;param=1",
            "sha-256=:#{hash}:, sha-512=:#{hash}:",
            "sha-256=::"
          ] do
        refute BodyDigest.verify(digest, "hello"), "accepted #{inspect(digest)}"
      end
    end

    test "verify/2 refuses a digest that is not a sha-256 hash" do
      hash = "LPJNul+wow4m6DsqxbninhsWHlwfp0JecwQzYpOLmCQ="

      for digest <- [
            "",
            "sha-256=",
            "sha-256=::",
            "sha-256=:",
            "sha-256=:#{hash}",
            "sha-256=#{hash}:",
            "sha-256==",
            "sha-512=#{hash}",
            hash
          ] do
        refute BodyDigest.verify(digest, "hello")
      end
    end

    test "matches known SHA-256 vector" do
      # SHA-256("") = e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855
      digest = BodyDigest.compute("")
      [_digest, hash] = Regex.run(~r/\Asha-256=:(.+):\z/, digest)
      {:ok, raw} = Base.decode64(hash)
      assert Base.encode16(raw, case: :lower) == "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
    end
  end

  describe "normalize/1" do
    @hash "LPJNul+wow4m6DsqxbninhsWHlwfp0JecwQzYpOLmCQ"
    @canonical "sha-256=:LPJNul+wow4m6DsqxbninhsWHlwfp0JecwQzYpOLmCQ=:"

    # refs/mppx/src/internal/bodyDigest.ts; refs/mpp-rs/src/body_digest.rs `test_normalize`.
    test "returns the padded byte sequence for every accepted form" do
      for digest <- [
            "sha-256=:#{@hash}=:",
            "sha-256=:#{@hash}:",
            "sha-256=#{@hash}=",
            "sha-256=#{@hash}",
            # mppx drops any run of padding (`=*`) before it pads again.
            "sha-256=#{@hash}==",
            "sha-256=:#{@hash}==:"
          ] do
        assert BodyDigest.normalize(digest) == @canonical
      end
    end

    test "is the identity on compute/1 output" do
      for body <- ["", "hello", <<0, 255, 254>>] do
        digest = BodyDigest.compute(body)
        assert BodyDigest.normalize(digest) == digest
      end
    end

    test "pads by the length of the hash" do
      assert BodyDigest.normalize("sha-256=abc") == "sha-256=:abc=:"
      assert BodyDigest.normalize("sha-256=:ab:") == "sha-256=:ab==:"
      assert BodyDigest.normalize("sha-256=abcd") == "sha-256=:abcd:"
    end

    test "leaves text in neither form unchanged" do
      for digest <- [
            "",
            "sha-256=",
            "sha-256=::",
            "sha-256=:=:",
            "sha-256=:#{@hash}",
            "sha-256=#{@hash}:",
            "sha-256=::#{@hash}::",
            "SHA-256=:#{@hash}:",
            "sha-512=:#{@hash}:",
            " sha-256=:#{@hash}:",
            "sha-256=:#{@hash}: ",
            "sha-256=:#{@hash}:\n",
            "sha-256=#{@hash}\n",
            "sha-256=:#{@hash}:;param=1",
            # base64url is not the RFC 9530 alphabet
            "sha-256=:LPJNul-wow4m6DsqxbninhsWHlwfp0JecwQzYpOLmCQ=:"
          ] do
        assert BodyDigest.normalize(digest) == digest
      end
    end
  end

  describe "verify/2" do
    # mppx `verify` normalizes first, so excess padding on the right hash matches
    # (refs/mppx/src/internal/bodyDigest.ts `=*`).
    test "accepts excess padding on the matching hash" do
      assert BodyDigest.verify("sha-256=LPJNul+wow4m6DsqxbninhsWHlwfp0JecwQzYpOLmCQ==", "hello")
      refute BodyDigest.verify("sha-256=LPJNul+wow4m6DsqxbninhsWHlwfp0JecwQzYpOLmCQ==", "hello!")
    end

    test "returns true for matching digest" do
      body = ~s({"amount":"1000"})
      digest = BodyDigest.compute(body)
      assert BodyDigest.verify(digest, body)
    end

    test "returns false for non-matching digest" do
      digest = BodyDigest.compute("original")
      refute BodyDigest.verify(digest, "tampered")
    end

    test "works with map bodies" do
      map = %{"key" => "value"}
      digest = BodyDigest.compute(map)
      assert BodyDigest.verify(digest, map)
    end

    test "returns false for corrupted digest" do
      body = "test"
      digest = BodyDigest.compute(body)
      corrupted = digest <> "x"
      refute BodyDigest.verify(corrupted, body)
    end

    test "map digest may differ from hand-ordered JSON string (expected behavior)" do
      # Jason may serialize keys in a different order than a hand-written JSON string.
      # For wire-format binding, always pass raw body bytes — not a map.
      map_digest = BodyDigest.compute(%{"b" => 1, "a" => 2})
      hand_ordered = BodyDigest.compute(~s({"b":1,"a":2}))
      jason_encoded = Jason.encode!(%{"b" => 1, "a" => 2})
      same_via_jason = BodyDigest.compute(jason_encoded)

      # Map path always matches Jason.encode! of the same map
      assert map_digest == same_via_jason

      # If Jason reorders keys, the hand-ordered string produces a different digest
      if ~s({"b":1,"a":2}) != jason_encoded do
        refute map_digest == hand_ordered
      end
    end
  end
end
