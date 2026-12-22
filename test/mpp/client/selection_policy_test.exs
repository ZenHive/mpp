defmodule MPP.Client.SelectionPolicyTest do
  use ExUnit.Case, async: true

  alias MPP.AcceptPayment
  alias MPP.Challenge
  alias MPP.Client.MultiProvider
  alias MPP.Client.PaymentProvider
  alias MPP.Client.Providers
  alias MPP.Client.SelectionPolicy
  alias MPP.Client.Transport
  alias MPP.Credential

  @secret_key "test-secret-key-xxxxxxxxxxxxxxxx"
  @request "eyJhbW91bnQiOiIxMDAwIiwiY3VycmVuY3kiOiJ1c2QifQ"

  defmodule TempoProvider do
    @moduledoc false
    use PaymentProvider

    @impl PaymentProvider
    def supports?(method, intent, _config), do: method == "tempo" and intent == "charge"

    @impl PaymentProvider
    def pay(challenge, _config), do: {:ok, %Credential{challenge: challenge, payload: %{}, source: nil}}
  end

  defmodule StripeProvider do
    @moduledoc false
    use PaymentProvider

    @impl PaymentProvider
    def supports?(method, intent, _config), do: method == "stripe" and intent == "charge"

    @impl PaymentProvider
    def pay(challenge, _config), do: {:ok, %Credential{challenge: challenge, payload: %{}, source: nil}}
  end

  defmodule DecliningProvider do
    @moduledoc false
    use PaymentProvider

    @impl PaymentProvider
    def supports?(method, intent, _config), do: method == "tempo" and intent == "charge"

    @impl PaymentProvider
    def supports_challenge?(_challenge, _config), do: false

    @impl PaymentProvider
    def supported_kinds, do: [{"tempo", "charge"}]

    @impl PaymentProvider
    def rejection_reason(_challenge, %{reason: reason}) when is_function(reason, 0), do: reason.()
    def rejection_reason(_challenge, %{reason: reason}), do: reason

    @impl PaymentProvider
    def pay(_challenge, _config), do: {:error, :declined}
  end

  defmodule SilentDecliningProvider do
    @moduledoc false
    use PaymentProvider

    @impl PaymentProvider
    def supports?(method, intent, _config), do: method == "stripe" and intent == "charge"

    @impl PaymentProvider
    def supports_challenge?(_challenge, _config), do: false

    @impl PaymentProvider
    def pay(_challenge, _config), do: {:error, :declined}
  end

  defp make_challenge(method) do
    Challenge.create(
      [realm: "api.example.com", method: method, intent: "charge", request: @request],
      @secret_key
    )
  end

  describe "default/0" do
    test "is server-advertised order" do
      assert SelectionPolicy.default() == :server_order
    end
  end

  describe "select/3" do
    test "server_order picks the first supported challenge" do
      challenges = [make_challenge("tempo"), make_challenge("stripe")]
      multi = MultiProvider.new([{TempoProvider, %{}}, {StripeProvider, %{}}])

      assert {:ok, challenge} = SelectionPolicy.select(challenges, multi, :server_order)
      assert challenge.method == "tempo"
    end

    # mppx `AcceptPayment.selectChallenge` (refs/mppx/src/internal/AcceptPayment.ts);
    # mpp-rs `ensure_payable` (refs/mpp-rs/src/protocol/core/challenge.rs).
    test "never selects a legacy-escaped challenge and names it when nothing else is payable" do
      legacy = %{make_challenge("tempo") | legacy_unicode_escape: true}
      multi = MultiProvider.new([{TempoProvider, %{}}, {StripeProvider, %{}}])

      assert {:ok, %Challenge{method: "stripe"}} = SelectionPolicy.select([legacy, make_challenge("stripe")], multi)
      assert {:error, :legacy_unicode_escape} = SelectionPolicy.select([legacy], multi)
      assert {:error, :legacy_unicode_escape} = Transport.select_challenge([legacy], multi)

      # A custom policy cannot bring it back, and an unsupported legacy offer is not the reason.
      assert {:error, :legacy_unicode_escape} = SelectionPolicy.select([legacy], multi, fn _ -> [legacy] end)

      assert {:error, :no_supported_challenge} =
               SelectionPolicy.select([legacy], MultiProvider.new([{StripeProvider, %{}}]))
    end

    test "the legacy verdict is about the offers the preferences leave" do
      legacy = %{make_challenge("tempo") | legacy_unicode_escape: true}
      multi = MultiProvider.new([{TempoProvider, %{}}, {StripeProvider, %{}}])

      assert {:error, :legacy_unicode_escape} =
               SelectionPolicy.select(
                 [legacy, make_challenge("stripe")],
                 multi,
                 {:accept_payment, [{"tempo", "charge", 1.0}]}
               )

      assert {:error, :no_supported_challenge} =
               SelectionPolicy.select([legacy], multi, {:accept_payment, [{"tempo", "charge", 0.0}]})
    end

    test "skips unsupported offers and keeps server order" do
      challenges = [make_challenge("tempo"), make_challenge("stripe")]
      multi = MultiProvider.new([{StripeProvider, %{}}])

      assert {:ok, challenge} = SelectionPolicy.select(challenges, multi)
      assert challenge.method == "stripe"
    end

    test "accept_payment ranks before picking" do
      challenges = [make_challenge("stripe"), make_challenge("tempo")]
      multi = MultiProvider.new([{TempoProvider, %{}}, {StripeProvider, %{}}])
      prefs = AcceptPayment.parse("tempo/charge, stripe/charge;q=0.1")

      assert {:ok, challenge} =
               SelectionPolicy.select(challenges, multi, {:accept_payment, prefs})

      assert challenge.method == "tempo"
    end

    test "empty accept_payment preferences keep server order" do
      challenges = [make_challenge("tempo"), make_challenge("stripe")]
      multi = MultiProvider.new([{TempoProvider, %{}}, {StripeProvider, %{}}])

      assert {:ok, challenge} = SelectionPolicy.select(challenges, multi, {:accept_payment, []})
      assert challenge.method == "tempo"
    end

    test "custom function reorders supported challenges" do
      challenges = [make_challenge("tempo"), make_challenge("stripe")]
      multi = MultiProvider.new([{TempoProvider, %{}}, {StripeProvider, %{}}])

      assert {:ok, challenge} =
               SelectionPolicy.select(challenges, multi, fn supported -> Enum.reverse(supported) end)

      assert challenge.method == "stripe"
    end

    test "custom function can reject every candidate" do
      challenges = [make_challenge("tempo")]
      multi = MultiProvider.new([{TempoProvider, %{}}])

      assert {:error, :no_supported_challenge} =
               SelectionPolicy.select(challenges, multi, fn _supported -> [] end)
    end

    test "custom function cannot select a challenge it was not given" do
      tempo = make_challenge("tempo")
      stripe = make_challenge("stripe")
      multi = MultiProvider.new([{TempoProvider, %{}}])

      # stripe is unsupported, so the function only receives tempo.
      assert {:error, :no_supported_challenge} =
               SelectionPolicy.select([stripe], multi, fn _supported -> [tempo] end)

      assert {:ok, ^tempo} = SelectionPolicy.select([tempo, stripe], multi, fn _supported -> [stripe, tempo] end)
    end

    test "non-list function result is treated as no match" do
      challenges = [make_challenge("tempo")]
      multi = MultiProvider.new([{TempoProvider, %{}}])

      assert {:error, :no_supported_challenge} =
               SelectionPolicy.select(challenges, multi, fn _supported -> :drop end)
    end

    test "returns error when no challenge is supported" do
      assert {:error, :no_supported_challenge} =
               SelectionPolicy.select([make_challenge("tempo")], MultiProvider.new([]))
    end

    test "returns error on an empty challenge list" do
      assert {:error, :no_supported_challenge} =
               SelectionPolicy.select([], MultiProvider.new([{TempoProvider, %{}}]))
    end

    test "does not select a challenge whose header is not Payment-Authorization" do
      payable = make_challenge("tempo")
      unrecognized = %{payable | header: "X-Custom"}
      multi = MultiProvider.new([{TempoProvider, %{}}])

      assert {:error, :no_supported_challenge} = SelectionPolicy.select([unrecognized], multi)
      assert {:ok, ^payable} = SelectionPolicy.select([unrecognized, payable], multi)
    end

    test "unknown policy raises ArgumentError" do
      challenges = [make_challenge("tempo")]
      multi = MultiProvider.new([{TempoProvider, %{}}])

      assert_raise ArgumentError, ~r/unknown MPP.Client.SelectionPolicy/, fn ->
        apply(SelectionPolicy, :select, [challenges, multi, :newest])
      end
    end
  end

  # refs/mppx/src/internal/AcceptPayment.test.ts `noMethodFoundMessage`;
  # refs/mpp-rs/src/client/challenge_selection.rs:178-219.
  describe "no_supported_challenge_message/2" do
    defp declined(reason) do
      multi = MultiProvider.new([{DecliningProvider, %{reason: reason}}])
      SelectionPolicy.no_supported_challenge_message([make_challenge("tempo")], multi)
    end

    test "names each offer and why a configured provider declined it" do
      challenges = Enum.map(["tempo", "stripe", "other"], &make_challenge/1)

      multi =
        MultiProvider.new([{DecliningProvider, %{reason: "amount is too high."}}, {SilentDecliningProvider, %{}}])

      assert {:error, :no_supported_challenge} = SelectionPolicy.select(challenges, multi)

      assert SelectionPolicy.no_supported_challenge_message(challenges, multi) ==
               "No method found for challenges: tempo.charge, stripe.charge, other.charge. " <>
                 "Available: tempo.charge, #{inspect(SilentDecliningProvider)}. " <>
                 "Rejected: tempo.charge: amount is too high; stripe.charge: the configured method declined it"
    end

    test "lists no reasons when no configured provider declines an offer" do
      # `TempoProvider` has neither optional callback.
      multi = MultiProvider.new([{TempoProvider, %{}}])
      challenges = [make_challenge("tempo"), make_challenge("other")]

      assert SelectionPolicy.no_supported_challenge_message(challenges, multi) ==
               "No method found for challenges: tempo.charge, other.charge. Available: #{inspect(TempoProvider)}"
    end

    test "lists the built-in providers' methods when none matches the offer" do
      message = fn providers ->
        SelectionPolicy.no_supported_challenge_message([make_challenge("other")], MultiProvider.new(providers))
      end

      offered = "No method found for challenges: other.charge. Available: "

      assert message.([{Providers.Stripe, %{}}]) == offered <> "stripe.charge"
      assert message.([{Providers.X402Exact, %{}}]) == offered <> "evm.charge"

      assert message.([{Providers.Tempo, %{}}, {Providers.Stripe, %{}}, {Providers.Tempo, %{}}]) ==
               offered <> "tempo.charge, tempo.subscription, stripe.charge"
    end

    test "keeps a failing or silent rejection_reason from replacing the error" do
      for reason <- [nil, fn -> raise "boom" end, fn -> throw(:boom) end, fn -> exit(:boom) end] do
        assert declined(reason) ==
                 "No method found for challenges: tempo.charge. Available: tempo.charge. " <>
                   "Rejected: tempo.charge: the configured method declined it"
      end
    end

    test "replaces control, separator and invisible formatting characters" do
      assert declined("currency 0xabc\r\nInjected: yes \e[31m") =~
               "Rejected: tempo.charge: currency 0xabc\uFFFD\uFFFDInjected: yes \uFFFD[31m"

      # Line separator, right-to-left override, isolate, zero-width space, BOM.
      assert declined("a\u2028b\u202Ec\u2066d\u200Be\uFEFFf") =~
               "Rejected: tempo.charge: a\uFFFDb\uFFFDc\uFFFDd\uFFFDe\uFFFDf"

      # Unassigned, but listed by mpp-rs `is_unsafe_char`; the range ends are unsafe too.
      assert declined("a\u2060b\u2065c\u206Fd") =~ "Rejected: tempo.charge: a\uFFFDb\uFFFDc\uFFFDd"

      assert declined("bad" <> <<0xFF>> <> "bytes") =~ "bad\uFFFDbytes"
    end

    test "sanitizes the offered method name" do
      offer = %{make_challenge("tempo") | method: "evil\n\u202E"}

      assert SelectionPolicy.no_supported_challenge_message([offer], MultiProvider.new([])) ==
               "No method found for challenges: evil\uFFFD\uFFFD.charge. Available: none"
    end

    test "bounds each entry to 512 characters, counting combining marks" do
      entry = fn reason -> reason |> declined() |> String.split("Rejected: ") |> List.last() end
      room = 512 - String.length("tempo.charge: ")

      assert entry.(String.duplicate("x", room)) == "tempo.charge: " <> String.duplicate("x", room)

      for long <- [String.duplicate("x", room + 1), "e" <> String.duplicate("\u0301", 2000)] do
        truncated = entry.(long)
        assert length(String.codepoints(truncated)) == 512
        assert String.ends_with?(truncated, "…")
      end
    end
  end

  describe "Transport.select_challenge/3" do
    test "delegates a custom :selection policy" do
      challenges = [make_challenge("tempo"), make_challenge("stripe")]
      multi = MultiProvider.new([{TempoProvider, %{}}, {StripeProvider, %{}}])

      assert {:ok, challenge} =
               Transport.select_challenge(challenges, multi, selection: fn supported -> Enum.reverse(supported) end)

      assert challenge.method == "stripe"
    end
  end
end
