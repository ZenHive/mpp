defmodule MPP.Client.SelectionPolicy do
  @moduledoc """
  Transport-neutral challenge selection and ordering.

  HTTP (`MPP.Client.Req`) and MCP client orchestration share this policy so
  challenge ranking is not owned by any one wire transport. The default
  preserves server-advertised order — first `MultiProvider`-supported challenge
  wins — matching mppx client orchestration and the mpp-rs provider default
  (`select_challenge` keeps caller order).

  ## Policies

    * `:server_order` — keep the server's offer order (default)
    * `{:accept_payment, entries}` — reorder by `Accept-Payment` preferences
    * an arity-1 function — receives the supported challenges and returns them
      filtered/reordered; the first remaining challenge is selected. A returned
      challenge that was not in the list it received is dropped
  """

  use Descripex, namespace: "/client"

  alias MPP.AcceptPayment
  alias MPP.Challenge
  alias MPP.Client.MultiProvider

  @max_reason_chars 512

  @type t ::
          :server_order
          | {:accept_payment, [AcceptPayment.entry()]}
          | ([Challenge.t()] -> [Challenge.t()])

  api(:default, "Return the default policy (`:server_order`).", returns: %{type: :atom, description: "`:server_order`"})

  @doc "Return the default policy (`:server_order`)."
  @spec default() :: :server_order
  def default, do: :server_order

  api(:select, "Pick a challenge using a selection policy and MultiProvider support.",
    params: [
      challenges: [kind: :value, description: "Challenges in server offer order"],
      multi: [kind: :value, description: "MPP.Client.MultiProvider struct"],
      policy: [kind: :value, description: "Selection policy (defaults to `:server_order`)"]
    ],
    returns: %{
      type: :tagged_tuple,
      description: "`{:ok, challenge}`, `{:error, :no_supported_challenge}` or `{:error, :legacy_unicode_escape}`"
    },
    errors: [:no_supported_challenge, :legacy_unicode_escape]
  )

  @doc """
  Pick one supported challenge according to `policy`.

  Unsupported challenges are dropped first. The policy then orders what remains
  and the first entry is selected. Returns `{:error, :no_supported_challenge}`
  when nothing is left, including the empty-list case.

  A challenge whose header carried a legacy backslash-u escape in a bound
  parameter is never selected: a quoted-pair reads that escape as other text
  than the server bound into the challenge id, so paying it would fail
  verification after funds may have moved. When every challenge the policy
  leaves is of that kind the result is `{:error, :legacy_unicode_escape}`.
  """
  @spec select([Challenge.t()], MultiProvider.t(), t()) ::
          {:ok, Challenge.t()} | {:error, :no_supported_challenge | :legacy_unicode_escape}
  def select(challenges, %MultiProvider{} = multi, policy \\ default()) when is_list(challenges) do
    # The policy runs first, so the legacy verdict is about the offers the
    # caller would otherwise have paid (mppx `selectChallenge`,
    # refs/mppx/src/internal/AcceptPayment.ts).
    eligible = challenges |> Enum.filter(&supported?(&1, multi)) |> order(policy)

    case Enum.reject(eligible, & &1.legacy_unicode_escape) do
      [%Challenge{} = challenge | _rest] -> {:ok, challenge}
      [] when eligible != [] -> {:error, :legacy_unicode_escape}
      _empty -> {:error, :no_supported_challenge}
    end
  end

  api(:no_supported_challenge_message, "Explain why none of the offered challenges is payable.",
    params: [
      challenges: [kind: :value, description: "Challenges in server offer order"],
      multi: [kind: :value, description: "MPP.Client.MultiProvider struct the selection used"]
    ],
    returns: %{type: :string, description: "Message naming each offer and why a configured provider declined it"}
  )

  @doc """
  Error message for a `:no_supported_challenge` result of `select/3`.

  Names every offer, what the configured providers pay
  (`c:MPP.Client.PaymentProvider.supported_kinds/0`) and, for each offer a
  provider configured for its method and intent declined, the reason from
  `c:MPP.Client.PaymentProvider.rejection_reason/2`:

      No method found for challenges: tempo.charge. Available: tempo.charge. Rejected: tempo.charge: amount ...

  Control, line-separator and invisible formatting characters (such as
  bidirectional overrides) become `U+FFFD`, and each entry is at most
  #{@max_reason_chars} characters long.
  """
  @spec no_supported_challenge_message([Challenge.t()], MultiProvider.t()) :: String.t()
  def no_supported_challenge_message(challenges, %MultiProvider{} = multi) when is_list(challenges) do
    # Wording and rules follow mpp-rs `with_rejection_reasons`
    # (refs/mpp-rs/src/client/challenge_selection.rs:77-150).
    offered = Enum.map_join(challenges, ", ", &printable(kind(&1)))
    message = "No method found for challenges: #{offered}. Available: #{available(multi)}"

    rejected =
      for challenge <- challenges,
          Challenge.payable?(challenge),
          reason <- MultiProvider.rejection_reasons(multi, challenge) do
        printable("#{kind(challenge)}: #{String.trim_trailing(reason, ".")}")
      end

    if rejected == [], do: message, else: "#{message}. Rejected: #{Enum.join(rejected, "; ")}"
  end

  defp available(%MultiProvider{providers: []}), do: "none"

  defp available(%MultiProvider{providers: providers}) do
    providers
    |> Enum.flat_map(fn {mod, _cfg} ->
      Code.ensure_loaded(mod)

      if function_exported?(mod, :supported_kinds, 0),
        do: Enum.map(mod.supported_kinds(), fn {method, intent} -> "#{method}.#{intent}" end),
        else: [inspect(mod)]
    end)
    |> Enum.uniq()
    |> Enum.join(", ")
  end

  defp kind(%Challenge{method: method, intent: intent}), do: "#{method}.#{intent}"

  # U+2065 is unassigned, so no category names it; mpp-rs lists it as unsafe.
  defp printable(text) do
    text
    |> truncate(@max_reason_chars, "")
    |> String.replace(~r/[\p{Cc}\p{Cf}\p{Zl}\p{Zp}\x{2065}]/u, "\uFFFD")
  end

  # Counts codepoints, as one grapheme can hold any number of combining marks,
  # and reads no further than the limit.
  defp truncate("", _left, kept), do: kept
  defp truncate(<<last::utf8>>, 1, kept), do: <<kept::binary, last::utf8>>
  defp truncate(_text, 1, kept), do: kept <> "…"

  defp truncate(<<char::utf8, rest::binary>>, left, kept), do: truncate(rest, left - 1, <<kept::binary, char::utf8>>)

  defp truncate(<<_invalid, rest::binary>>, left, kept), do: truncate(rest, left - 1, kept <> "\uFFFD")

  defp supported?(%Challenge{} = challenge, multi) do
    Challenge.payable?(%{challenge | legacy_unicode_escape: false}) and
      MultiProvider.supports_challenge?(multi, challenge)
  end

  defp order(challenges, :server_order), do: challenges

  defp order(challenges, {:accept_payment, []}), do: challenges

  defp order(challenges, {:accept_payment, preferences}) when is_list(preferences) do
    AcceptPayment.rank(challenges, preferences)
  end

  defp order(challenges, fun) when is_function(fun, 1) do
    case fun.(challenges) do
      # Only a challenge it was given may come back: the input is what support
      # checks and Accept-Payment exclusions left.
      ordered when is_list(ordered) -> Enum.filter(ordered, &(&1 in challenges))
      _other -> []
    end
  end

  defp order(_challenges, policy) do
    raise ArgumentError, "unknown MPP.Client.SelectionPolicy: #{inspect(policy)}"
  end
end
