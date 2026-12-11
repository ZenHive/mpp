defmodule MPP.BodyDigest do
  @moduledoc """
  SHA-256 body digest computation and verification.

  `compute/1` produces the RFC 9530 byte-sequence form `"sha-256=:<base64>:"`
  (padded Base64, as mppx and mpp-rs write it) for binding request bodies to
  challenges. `verify/2` and `normalize/1` also accept that form without
  padding and the bare form `"sha-256=<base64>"` that earlier releases issued,
  padded or not. Maps are JSON-encoded before hashing. Verification uses
  constant-time comparison to prevent timing attacks.

  **Note:** When passing a map, the digest is computed over `Jason.encode!/1` output.
  For request body binding, pass the raw body bytes to ensure the digest matches
  the exact wire format. The map convenience path matches the mppx TypeScript
  reference but may produce different digests than raw body strings if key
  ordering differs.

  ## Examples

      iex> MPP.BodyDigest.compute(~s({"amount":"1000"}))
      "sha-256=:Bxp4xJtbVfsB9npD5AEWUnIk76Cuv8Au4ECDA+F0biY=:"

      iex> digest = MPP.BodyDigest.compute(%{"amount" => "1000"})
      iex> MPP.BodyDigest.verify(digest, %{"amount" => "1000"})
      true

      iex> MPP.BodyDigest.normalize("sha-256=Bxp4xJtbVfsB9npD5AEWUnIk76Cuv8Au4ECDA+F0biY=")
      "sha-256=:Bxp4xJtbVfsB9npD5AEWUnIk76Cuv8Au4ECDA+F0biY=:"
  """

  use Descripex, namespace: "/protocol"

  # The forms mppx `normalize` accepts (refs/mppx/src/internal/bodyDigest.ts):
  # the RFC 9530 byte sequence and the bare form, each with or without padding.
  @byte_sequence ~r/\Asha-256=:([A-Za-z0-9+\/]+)=*:\z/
  @bare ~r/\Asha-256=([A-Za-z0-9+\/]+)=*\z/

  api(:compute, "Compute a SHA-256 digest of the given body.",
    params: [
      body: [
        kind: :value,
        description: "Request body as a string or map (maps are JSON-encoded before hashing)"
      ]
    ],
    returns: %{
      type: :string,
      description: ~s(Digest string in the RFC 9530 format "sha-256=:<base64>:"),
      example: "sha-256=:X48E9qOokqqrvdts8nOJRJN3OWDUoyWxBf7kbu9DBPE=:"
    },
    composes_with: [:verify, :normalize]
  )

  @spec compute(String.t() | map()) :: String.t()
  def compute(body) when is_binary(body) do
    hash = :crypto.hash(:sha256, body)
    "sha-256=:" <> Base.encode64(hash) <> ":"
  end

  @spec compute(map()) :: String.t()
  def compute(body) when is_map(body) do
    body
    |> Jason.encode!()
    |> compute()
  end

  api(:verify, "Verify a digest matches the given body using constant-time comparison.",
    params: [
      digest: [
        kind: :value,
        description: ~s(Digest string to verify: "sha-256=:<base64>:" or the bare "sha-256=<base64>", padded or not)
      ],
      body: [
        kind: :value,
        description: "Request body as a string or map (maps are JSON-encoded before hashing)"
      ]
    ],
    returns: %{type: :boolean, description: "True if the digest matches, false otherwise"},
    composes_with: [:compute, :normalize]
  )

  # mppx `verify` (refs/mppx/src/BodyDigest.ts): the computed digest against
  # the normalized one.
  @spec verify(String.t(), String.t() | map()) :: boolean()
  def verify(digest, body) when is_binary(digest) and is_binary(body) do
    Plug.Crypto.secure_compare(compute(body), normalize(digest))
  end

  def verify(digest, body) when is_binary(digest) and is_map(body), do: verify(digest, Jason.encode!(body))
  def verify(digest, _body) when is_binary(digest), do: false

  api(
    :normalize,
    "Return a digest in the RFC 9530 byte-sequence form compute/1 issues, so two digests of the same body compare equal as strings.",
    params: [
      digest: [
        kind: :value,
        description:
          ~s(Digest string: "sha-256=:<base64>:" or the bare "sha-256=<base64>", padded or not. Other text is returned unchanged)
      ]
    ],
    returns: %{
      type: :string,
      description: ~s(Padded "sha-256=:<base64>:", or the input when it is in neither form),
      example: "sha-256=:X48E9qOokqqrvdts8nOJRJN3OWDUoyWxBf7kbu9DBPE=:"
    },
    composes_with: [:compute, :verify]
  )

  @spec normalize(String.t()) :: String.t()
  def normalize(digest) when is_binary(digest) do
    case Regex.run(@byte_sequence, digest) || Regex.run(@bare, digest) do
      [_digest, hash] -> "sha-256=:" <> hash <> String.duplicate("=", rem(4 - rem(byte_size(hash), 4), 4)) <> ":"
      nil -> digest
    end
  end
end
