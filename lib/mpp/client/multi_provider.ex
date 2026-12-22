defmodule MPP.Client.MultiProvider do
  @moduledoc """
  Wraps multiple payment providers and dispatches to the first match.

  `MultiProvider` holds a list of `{module, config}` tuples, each implementing
  `MPP.Client.PaymentProvider`. When `pay/2` is called, it iterates through
  providers and delegates to the first that supports the offered challenge.

  ## Usage

      provider = MPP.Client.MultiProvider.new([
        {MyApp.TempoProvider, %{rpc_url: "https://rpc.tempo.xyz", private_key: key}},
        {MyApp.StripeProvider, %{api_key: "sk_test_..."}}
      ])

      # Dispatches to TempoProvider for tempo challenges, StripeProvider for stripe
      {:ok, credential} = MPP.Client.MultiProvider.pay(provider, challenge)

  ## Design

  Providers are tried in order. A provider can match the complete challenge
  using `supports_challenge?/2` or match the method and intent using `supports?/3`.
  """

  use Descripex, namespace: "/client"

  @type provider_entry :: {module(), map()}

  @type t :: %__MODULE__{
          providers: [provider_entry()]
        }

  defstruct providers: []

  api(:new, "Create a MultiProvider from a list of {module, config} tuples.",
    params: [
      providers: [
        kind: :value,
        description: "List of {module, config} tuples, each module implementing PaymentProvider"
      ]
    ],
    returns: %{type: :struct, description: "MultiProvider struct"}
  )

  @doc """
  Create a MultiProvider from a list of `{module, config}` tuples.

  Each module must implement the `MPP.Client.PaymentProvider` behaviour.
  """
  @spec new([provider_entry()]) :: t()
  def new(providers \\ []) when is_list(providers) do
    %__MODULE__{providers: providers}
  end

  api(:add, "Add a provider to an existing MultiProvider.",
    params: [
      multi: [kind: :value, description: "Existing MultiProvider struct"],
      module: [kind: :value, description: "Provider module implementing PaymentProvider"],
      config: [kind: :value, description: "Provider-specific configuration map"]
    ],
    returns: %{type: :struct, description: "Updated MultiProvider with the new provider appended"}
  )

  @doc """
  Add a provider to an existing MultiProvider.

  New providers are appended to the end of the list (lower priority than existing).
  """
  @spec add(t(), module(), map()) :: t()
  def add(%__MODULE__{providers: providers} = multi, module, config) do
    %{multi | providers: providers ++ [{module, config}]}
  end

  api(:supports?, "Check if any provider in this MultiProvider supports the method+intent.",
    params: [
      multi: [kind: :value, description: "MultiProvider struct"],
      method: [kind: :value, description: "Payment method name"],
      intent: [kind: :value, description: "Intent type"]
    ],
    returns: %{type: :boolean, description: "true if any provider supports this combination"}
  )

  @doc """
  Check if any provider in this MultiProvider supports the method+intent.
  """
  @spec supports?(t(), String.t(), String.t()) :: boolean()
  def supports?(%__MODULE__{providers: providers}, method, intent) do
    Enum.any?(providers, fn {mod, cfg} -> mod.supports?(method, intent, cfg) end)
  end

  api(:supports_challenge?, "Check if any provider supports this specific challenge.",
    params: [
      multi: [kind: :value, description: "MultiProvider struct"],
      challenge: [kind: :value, description: "Challenge being selected"]
    ],
    returns: %{type: :boolean, description: "true if a provider can pay this challenge"}
  )

  @doc """
  Check whether any provider can pay `challenge`.

  Providers that implement `c:MPP.Client.PaymentProvider.supports_challenge?/2`
  can inspect the offered terms and their configured payment capabilities.
  Other providers match native challenges by method and intent.
  """
  @spec supports_challenge?(t(), MPP.Challenge.t()) :: boolean()
  def supports_challenge?(%__MODULE__{providers: providers}, challenge) do
    Enum.any?(providers, fn {mod, cfg} -> provider_supports_challenge?(mod, cfg, challenge) end)
  end

  api(:rejection_reasons, "Say why each provider configured for a challenge's method and intent declines it.",
    params: [
      multi: [kind: :value, description: "MultiProvider struct"],
      challenge: [kind: :value, description: "Challenge that was not selected"]
    ],
    returns: %{type: :list, description: "One unsanitized reason per declining provider"}
  )

  @doc """
  Why each provider configured for `challenge`'s method and intent declines it.

  A provider without `c:MPP.Client.PaymentProvider.rejection_reason/2`, or
  whose callback returns `nil` or fails, is listed with a generic reason. The
  text can hold server-supplied values;
  `MPP.Client.SelectionPolicy.no_supported_challenge_message/2` makes it safe
  to print.
  """
  # As mppx `rejectionReasons` (refs/mppx/src/internal/AcceptPayment.ts:267-293).
  @spec rejection_reasons(t(), MPP.Challenge.t()) :: [String.t()]
  def rejection_reasons(%__MODULE__{providers: providers}, challenge) do
    for {mod, cfg} <- providers,
        mod.supports?(challenge.method, challenge.intent, cfg),
        not provider_supports_challenge?(mod, cfg, challenge) do
      rejection_reason(mod, cfg, challenge) || "the configured method declined it"
    end
  end

  defp rejection_reason(mod, cfg, challenge) do
    if function_exported?(mod, :rejection_reason, 2), do: mod.rejection_reason(challenge, cfg)
  rescue
    # Describing the failure must not replace it.
    # reach:disable-next-line bare_rescue
    _error -> nil
  catch
    _kind, _value -> nil
  end

  api(:pay, "Execute payment by dispatching to the first matching provider.",
    params: [
      multi: [kind: :value, description: "MultiProvider struct"],
      challenge: [kind: :value, description: "Challenge struct from 402 response"],
      context: [
        kind: :value,
        description: "Optional transport context merged over the selected provider config, e.g. `%{request_url: url}`"
      ]
    ],
    returns: %{type: :tuple, description: "{:ok, Credential.t()} or {:error, term()}"},
    errors: [:unsupported_payment_method, :legacy_unicode_escape]
  )

  @doc """
  Execute payment by dispatching to the first matching provider.

  `context` is transport-supplied request state merged over the selected
  provider's config before `pay/2` runs. Transports pass `:request_url` — the
  URL the credential will be sent to, or `nil` when the transport has no
  origin — so a provider can bind what it signs to that server (see
  `MPP.Client.Providers.Tempo`). Context keys override config keys of the
  same name.

  Returns `{:error, :unsupported_payment_method}` if no provider matches, and
  `{:error, :legacy_unicode_escape}` for a challenge whose header carried a
  legacy backslash-u escape in a bound parameter.
  """
  @spec pay(t(), MPP.Challenge.t(), map()) :: {:ok, MPP.Credential.t()} | {:error, term()}
  def pay(multi, challenge, context \\ %{})

  # The values read from the header are not the ones the server bound into the
  # challenge id (mppx `assertNotLegacyUnicodeEscaped`, mpp-rs `ensure_payable`).
  def pay(%__MODULE__{}, %{legacy_unicode_escape: true}, context) when is_map(context) do
    {:error, :legacy_unicode_escape}
  end

  def pay(%__MODULE__{providers: providers}, challenge, context) when is_map(context) do
    providers
    |> Stream.map(fn {mod, cfg} -> {mod, Map.merge(cfg, context)} end)
    |> Enum.find(fn {mod, cfg} -> provider_supports_challenge?(mod, cfg, challenge) end)
    |> case do
      {mod, cfg} -> mod.pay(challenge, cfg)
      nil -> {:error, :unsupported_payment_method}
    end
  end

  api(:transaction_hash, "The on-chain hash a credential's payment has if it settles, when derivable.",
    params: [
      multi: [kind: :value, description: "MultiProvider struct"],
      credential: [kind: :value, description: "Credential returned by pay/3"]
    ],
    returns: %{type: :string, description: "Transaction hash, or nil when it cannot be derived"}
  )

  @doc """
  The on-chain hash `credential`'s payment has if it settles, from the
  provider that pays its challenge
  (`c:MPP.Client.PaymentProvider.transaction_hash/2`). `nil` when that provider
  has no such callback, cannot derive the hash, or fails doing so.
  """
  @spec transaction_hash(t(), MPP.Credential.t()) :: String.t() | nil
  def transaction_hash(%__MODULE__{providers: providers}, %MPP.Credential{} = credential) do
    with {mod, cfg} <- Enum.find(providers, fn {mod, cfg} -> provider_supports_credential?(mod, cfg, credential) end),
         true <- function_exported?(mod, :transaction_hash, 2),
         hash when is_binary(hash) <- mod.transaction_hash(credential, cfg) do
      hash
    else
      _other -> nil
    end
  rescue
    # The hash is reconciliation metadata; deriving it must not hide the outcome.
    # reach:disable-next-line bare_rescue
    _error -> nil
  catch
    _kind, _value -> nil
  end

  defp provider_supports_credential?(mod, cfg, credential) do
    Code.ensure_loaded(mod)

    if function_exported?(mod, :supports_credential?, 2) do
      mod.supports_credential?(credential, cfg)
    else
      provider_supports_challenge?(mod, cfg, credential.challenge)
    end
  end

  defp provider_supports_challenge?(mod, cfg, challenge) do
    Code.ensure_loaded(mod)

    if function_exported?(mod, :supports_challenge?, 2) do
      mod.supports_challenge?(challenge, cfg)
    else
      not MPP.X402.synthetic?(challenge) and mod.supports?(challenge.method, challenge.intent, cfg)
    end
  end
end
