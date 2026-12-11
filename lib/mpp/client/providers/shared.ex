defmodule MPP.Client.Providers.Shared do
  @moduledoc false

  alias MPP.Challenge
  alias MPP.Codec
  alias MPP.Intents.Charge
  alias MPP.Intents.Subscription

  @doc false
  @spec parse_charge(Challenge.t(), String.t()) :: {:ok, Charge.t()} | {:error, term()}
  def parse_charge(%Challenge{} = challenge, method) when is_binary(method) do
    with :ok <- validate_kind(challenge, method, "charge"),
         :ok <- refuse_legacy(challenge),
         :ok <- Challenge.validate_fields(challenge),
         :ok <- validate_expiration(challenge.expires) do
      decode_charge_request(challenge)
    end
  end

  @doc false
  @spec decode_charge_request(Challenge.t()) :: {:ok, Charge.t()} | {:error, term()}
  def decode_charge_request(%Challenge{request: encoded}) when is_binary(encoded) do
    with {:ok, request} when is_map(request) <- Codec.decode_base64_json(encoded),
         :ok <- validate_method_details(request["methodDetails"]) do
      Charge.from_request(request)
    else
      {:ok, _non_object} -> {:error, :invalid_request}
      {:error, _reason} = error -> error
    end
  end

  def decode_charge_request(%Challenge{}), do: {:error, :invalid_request}

  @doc false
  @spec parse_subscription(Challenge.t(), String.t()) :: {:ok, Subscription.t()} | {:error, term()}
  def parse_subscription(%Challenge{} = challenge, method) when is_binary(method) do
    with :ok <- validate_kind(challenge, method, "subscription"),
         :ok <- refuse_legacy(challenge),
         :ok <- Challenge.validate_fields(challenge),
         :ok <- validate_expiration(challenge.expires),
         {:ok, request} <- Codec.decode_base64_json(challenge.request),
         :ok <- validate_method_details(request["methodDetails"]),
         {:ok, subscription} <- Subscription.from_request(request) do
      {:ok, subscription}
    else
      {:error, _reason} = error -> error
    end
  end

  # Checked where a credential is created, so a provider called directly refuses
  # too (mppx `Method.ts` `assertNotLegacyUnicodeEscaped`, mpp-rs `ensure_payable`).
  defp refuse_legacy(%Challenge{legacy_unicode_escape: true}), do: {:error, :legacy_unicode_escape}
  defp refuse_legacy(%Challenge{}), do: :ok

  @doc false
  @spec expiration_unix(Challenge.t(), non_neg_integer()) :: {:ok, non_neg_integer()} | {:error, term()}
  def expiration_unix(%Challenge{expires: nil}, default_ttl_seconds) do
    {:ok, System.os_time(:second) + default_ttl_seconds}
  end

  def expiration_unix(%Challenge{expires: expires}, _default_ttl_seconds) do
    case DateTime.from_iso8601(expires) do
      {:ok, datetime, _offset} -> {:ok, DateTime.to_unix(datetime)}
      {:error, _reason} -> {:error, :invalid_expires}
    end
  end

  @doc false
  @spec required_config(map(), atom()) :: {:ok, String.t()} | {:error, {:missing_config | :invalid_config, atom()}}
  def required_config(config, key) do
    case config[key] do
      value when is_binary(value) and value != "" -> {:ok, value}
      nil -> {:error, {:missing_config, key}}
      _other -> {:error, {:invalid_config, key}}
    end
  end

  defp validate_kind(%Challenge{method: method, intent: intent}, method, intent), do: :ok
  defp validate_kind(%Challenge{}, _method, _intent), do: {:error, :unsupported_challenge}

  defp validate_method_details(nil), do: :ok
  defp validate_method_details(details) when is_map(details), do: :ok
  defp validate_method_details(_details), do: {:error, :invalid_method_details}

  @doc false
  @spec validate_expiration(term()) :: :ok | {:error, :invalid_expires | :payment_expired}
  def validate_expiration(nil), do: :ok

  def validate_expiration(expires) when is_binary(expires) do
    case DateTime.from_iso8601(expires) do
      {:ok, datetime, _offset} ->
        if DateTime.after?(datetime, DateTime.utc_now()), do: :ok, else: {:error, :payment_expired}

      {:error, _reason} ->
        {:error, :invalid_expires}
    end
  end

  def validate_expiration(_other), do: {:error, :invalid_expires}
end
