defmodule MPP.Client.Providers.Tempo.Simulation do
  @moduledoc false

  # Pre-signing simulation of a charge transaction, as one `eth_call` of the
  # 0x76 request from the payer (mppx `Simulation.run`,
  # refs/mppx/src/tempo/internal/simulation.ts, which wraps the gas estimate
  # of `prepareTransactionRequest`).
  #
  # Tempo reverts with `SpendingLimitExceeded()` when the signing access key's
  # remaining limit is below the payment, and with
  # `InsufficientBalance(available, required, token)` when the account holds
  # too little of a token. Both would also revert on chain, where a fee payer
  # still pays for the failed transaction, so the provider signs nothing and
  # returns a typed error. Only a successful `eth_call` is `:ok`: any other
  # revert, node error, HTTP failure or transport error is
  # `{:error, {:simulation_failed, reason}}`, as mppx `Simulation.run` rethrows
  # the original error (simulation.ts:73-82). The revert data is read from
  # `error.data` and from `error.data.data` (simulation.ts:20-23).
  #
  # The request carries zero fee fields and no `feeToken`, so the node bills
  # nobody and a sponsored payer that holds no fee token is not rejected
  # (the same shape as `MPP.Methods.Tempo.SponsoredSimulation.sender_request/1`).
  # Request shape and the revert `data` were observed live on Moderato
  # (2026-12-14): JSON-RPC error code 3 with the ABI-encoded error as `data`.

  # Selectors pinned by refs/mppx/src/tempo/internal/simulation.test.ts
  # ("match the Tempo revert selectors").
  @spending_limit_exceeded "8a9e71ea"
  @insufficient_balance "832f98b5"
  @word_digits 64
  @address_digits 40

  @type call :: %{to: binary(), value: non_neg_integer(), input: binary()}
  @type error ::
          {:spending_limit_exceeded, %{account: String.t()}}
          | {:insufficient_balance,
             %{reason: String.t(), available: non_neg_integer(), required: non_neg_integer(), token: String.t()}}
          | {:simulation_failed, term()}
          | {:invalid_config, :nonce_key | :valid_before}

  @doc false
  @spec check([call()], String.t(), keyword()) :: :ok | {:error, error()}
  def check(calls, account, opts) do
    request = %{
      "from" => account,
      "calls" => Enum.map(calls, &call_request/1),
      "maxFeePerGas" => "0x0",
      "maxPriorityFeePerGas" => "0x0"
    }

    with {:ok, request} <- put_quantity(request, "nonceKey", :nonce_key, opts),
         {:ok, request} <- put_quantity(request, "validBefore", :valid_before, opts) do
      simulate(request, account, opts)
    end
  end

  defp simulate(request, account, opts) do
    body = %{"jsonrpc" => "2.0", "id" => 1, "method" => "eth_call", "params" => [request, "latest"]}

    case Req.post(opts[:rpc_url], Keyword.merge([json: body], opts[:req_options] || [])) do
      {:ok, %Req.Response{status: status, body: %{"result" => _result}}} when status in 200..299 -> :ok
      {:ok, %Req.Response{body: %{"error" => error}}} -> classify(error, account)
      {:ok, %Req.Response{status: status}} -> {:error, {:simulation_failed, status}}
      {:error, reason} -> {:error, {:simulation_failed, reason}}
    end
  end

  defp classify(error, account) do
    case revert(revert_data(error), account) do
      :unclassified -> {:error, {:simulation_failed, error}}
      typed -> typed
    end
  end

  defp revert_data(%{"data" => "0x" <> _digits = data}), do: data
  defp revert_data(%{"data" => %{"data" => "0x" <> _digits = data}}), do: data
  defp revert_data(_error), do: nil

  defp revert("0x" <> digits, account) do
    case String.downcase(digits) do
      @spending_limit_exceeded <> _rest ->
        {:error, {:spending_limit_exceeded, %{account: account}}}

      @insufficient_balance <>
          <<available::binary-size(@word_digits), required::binary-size(@word_digits),
            _padding::binary-size(@word_digits - @address_digits), token::binary-size(@address_digits)>> ->
        insufficient_balance(available, required, "0x" <> token, account)

      _other_revert ->
        :unclassified
    end
  end

  defp revert(nil, _account), do: :unclassified

  defp insufficient_balance(available, required, token, account) do
    with {available, ""} <- Integer.parse(available, 16),
         {required, ""} <- Integer.parse(required, 16) do
      {:error,
       {:insufficient_balance,
        %{
          reason: "#{account} holds #{available} of token #{token}, but the payment requires #{required}",
          available: available,
          required: required,
          token: token
        }}}
    else
      _malformed -> :unclassified
    end
  end

  defp call_request(%{to: to, value: value, input: input}) do
    %{"to" => hex(to), "value" => quantity(value), "input" => hex(input)}
  end

  # Both values can come from the caller's provider config.
  defp put_quantity(request, field, key, opts) do
    case opts[key] do
      unset when unset in [nil, 0] -> {:ok, request}
      value when is_integer(value) and value > 0 -> {:ok, Map.put(request, field, quantity(value))}
      _invalid -> {:error, {:invalid_config, key}}
    end
  end

  defp hex(bytes), do: "0x" <> Base.encode16(bytes, case: :lower)

  defp quantity(value), do: "0x" <> String.downcase(Integer.to_string(value, 16))
end
