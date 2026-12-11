defmodule MPP.BodyDigestCrossValidationTest do
  @moduledoc """
  Cross-validates `MPP.BodyDigest` against mppx's `BodyDigest.compute` /
  `verify` (refs/mppx/src/BodyDigest.ts) and `normalize`
  (refs/mppx/src/internal/bodyDigest.ts) for the same bytes.

  Requires the gitignored JS toolchain (QuickBEAM + node + `zod`/`ox`).
  Excluded from the default gate; run with `--include cross_validation`.
  """

  use ExUnit.Case, async: false

  alias MPP.BodyDigest
  alias MPP.Test.MppxChallengeBundle

  @moduletag :cross_validation

  @bodies [
    "",
    "hello",
    ~s({"amount":"1000"}),
    "naïve — ünïcödé ✓",
    # A leading BOM and bytes that are not UTF-8 are hashed as they are.
    <<0xEF, 0xBB, 0xBF, ?a>>,
    <<0, 255, 254, 128, 10, 13>>,
    :binary.copy(<<0xA5>>, 4096)
  ]

  setup do
    if !Code.ensure_loaded?(QuickBEAM) do
      flunk("QuickBEAM not available. This test requires the dev/test dependency stack.")
    end

    rt = start_supervised!({QuickBEAM, apis: :browser})
    MppxChallengeBundle.load!(rt)
    %{rt: rt}
  end

  defp mppx_compute(rt, body) do
    {:ok, digest} = QuickBEAM.call(rt, "mppxBodyDigestCompute", [:binary.bin_to_list(body)])
    digest
  end

  defp mppx_verify(rt, digest, body) do
    {:ok, result} = QuickBEAM.call(rt, "mppxBodyDigestVerify", [digest, :binary.bin_to_list(body)])
    result
  end

  defp mppx_normalize(rt, digest) do
    {:ok, normalized} = QuickBEAM.call(rt, "mppxBodyDigestNormalize", [digest])
    normalized
  end

  test "compute/1 matches mppx for the same bytes", %{rt: rt} do
    for body <- @bodies do
      digest = BodyDigest.compute(body)
      assert digest == mppx_compute(rt, body), "digest of #{inspect(body, limit: 8)}"
      assert digest =~ ~r/\Asha-256=:[A-Za-z0-9+\/]{43}=:\z/
      assert mppx_verify(rt, digest, body)
      assert BodyDigest.verify(mppx_compute(rt, body), body)
    end
  end

  test "the published vector", %{rt: rt} do
    # refs/mpp-rs/src/body_digest.rs `test_compute`
    assert mppx_compute(rt, "hello") == "sha-256=:LPJNul+wow4m6DsqxbninhsWHlwfp0JecwQzYpOLmCQ=:"
    assert BodyDigest.compute("hello") == "sha-256=:LPJNul+wow4m6DsqxbninhsWHlwfp0JecwQzYpOLmCQ=:"
  end

  test "normalize/1 and verify/2 agree with mppx on every form", %{rt: rt} do
    hash = "LPJNul+wow4m6DsqxbninhsWHlwfp0JecwQzYpOLmCQ"

    digests = [
      "sha-256=:#{hash}=:",
      "sha-256=:#{hash}:",
      "sha-256=#{hash}=",
      "sha-256=#{hash}",
      "sha-256=#{hash}==",
      "sha-256=:#{hash}==:",
      "sha-256=abc",
      "sha-256=:ab:",
      "",
      "sha-256=",
      "sha-256==",
      "sha-256=::",
      "sha-256=:=:",
      "sha-256=:#{hash}=",
      "sha-256=#{hash}=:",
      "sha-256=::#{hash}=::",
      "sha-256=:#{hash}=::",
      "SHA-256=:#{hash}=:",
      "sha-512=:#{hash}=:",
      " sha-256=:#{hash}=:",
      "sha-256=:#{hash}=: ",
      "sha-256=:#{hash}=:\n",
      "sha-256=#{hash}=\n",
      "sha-256=:#{hash}=:;param=1",
      "sha-256=:#{hash}=:, sha-512=:#{hash}=:",
      "sha-256=:LPJNul-wow4m6DsqxbninhsWHlwfp0JecwQzYpOLmCQ=:",
      hash
    ]

    for digest <- digests do
      assert BodyDigest.normalize(digest) == mppx_normalize(rt, digest), "normalize of #{inspect(digest)}"
      assert BodyDigest.verify(digest, "hello") == mppx_verify(rt, digest, "hello"), "verify of #{inspect(digest)}"
    end

    assert Enum.count(digests, &BodyDigest.verify(&1, "hello")) == 6
  end
end
