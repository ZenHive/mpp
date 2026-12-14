defmodule MPP.Methods.Tempo.PaymentReplay do
  @moduledoc false

  alias MPP.Challenge.Meta
  alias MPP.Credential
  alias MPP.Errors
  alias MPP.Intents.Charge
  alias MPP.Methods.Tempo
  alias MPP.Methods.Tempo.CredentialGrace
  alias MPP.Receipt
  alias MPP.Tempo.Store

  @type t :: %__MODULE__{}
  defstruct [:store, :receipt_key, :taken_key, :request, :expires]

  # Only an HTTP payment handler supplies the method and full URL. The verifier
  # authenticates the challenge and body before a receipt is taken.
  @doc false
  @spec prepare(map(), Credential.t(), Plug.Conn.t()) :: t() | nil
  def prepare(%{method: Tempo, charge: %Charge{}, method_config: config}, %Credential{} = credential, conn) do
    %{challenge: challenge, payload: payload} = credential

    with %{"type" => type} when type in ["hash", "transaction"] <- payload,
         true <- conn.method in ["GET", "HEAD"] or is_binary(challenge.digest),
         true <- Meta.nonce?(challenge.opaque),
         true <- config["store"] != false,
         expires when is_binary(expires) <- challenge.expires,
         {:ok, at, _offset} <- DateTime.from_iso8601(expires),
         {:ok, deadline} <-
           DateTime.from_unix(DateTime.to_unix(at, :microsecond) + CredentialGrace.max_ms() * 1000, :microsecond) do
      credential_digest =
        :sha256
        |> :crypto.hash(:erlang.term_to_binary([challenge.id, payload, credential.source], [:deterministic]))
        |> Base.url_encode64(padding: false)

      %__MODULE__{
        store: config["store"],
        receipt_key: "mpp:charge:settled:" <> credential_digest,
        taken_key: "mpp:charge:recovered:" <> challenge.id,
        request: :crypto.hash(:sha256, [conn.method, " ", Plug.Conn.request_url(conn)]),
        expires: deadline
      }
    else
      _ineligible -> nil
    end
  end

  def prepare(_entry, _credential, _conn), do: nil

  @doc false
  @spec check_expiry(t() | nil, :ok | {:error, atom()}) :: {:ok, :current | :expired} | {:error, atom()}
  def check_expiry(_replay, :ok), do: {:ok, :current}

  def check_expiry(%__MODULE__{} = replay, {:error, :payment_expired} = expired) do
    if available?(replay), do: {:ok, :expired}, else: expired
  end

  def check_expiry(_replay, error), do: error

  @typep payment_result :: {:ok, Receipt.t(), String.t() | nil} | {:error, Errors.t()}
  @doc false
  @spec settle(t() | nil, :current | :expired, (-> payment_result())) ::
          payment_result() | {:recovered, Receipt.t(), String.t() | nil}
  def settle(nil, :current, verify), do: verify.()

  def settle(replay, expiry, verify) do
    case {take(replay), expiry} do
      {{:ok, receipt, payer}, _expiry} ->
        {:recovered, receipt, payer}

      {:none, :expired} ->
        {:error, Errors.new(:payment_expired, "Challenge has expired")}

      {:none, :current} ->
        with {:ok, %Receipt{} = receipt, payer} <- verify.() do
          save(replay, {receipt, payer})
          {:ok, receipt, payer}
        end
    end
  end

  # The receipt carries its request binding. Challenge expiry is authenticated
  # on each read, including when the backend uses its own retention period.
  defp save(replay, receipt) do
    ttl_ms = DateTime.diff(replay.expires, DateTime.utc_now(), :millisecond)
    if ttl_ms > 0, do: best_effort(fn -> put_receipt(replay, receipt, ttl_ms) end)
  end

  defp put_receipt(replay, receipt, ttl_ms) do
    store = store(replay)
    # Backends with only check_and_mark/2 cannot extend their consumption
    # marker. Keep both entries on that backend's ordinary TTL.
    opts = if Store.update_capable?(store), do: [ttl_ms: ttl_ms], else: []
    Store.put(store, replay.receipt_key, {replay.request, receipt}, opts)
  end

  defp available?(replay) do
    best_effort(fn ->
      with {:ok, _receipt} <- lookup(replay),
           :not_found <- Store.get(store(replay), replay.taken_key) do
        true
      end
    end) == true
  end

  # The receipt is immutable. Exactly one caller can reserve its consumption
  # key, even on a backend without the optional atomic update callback.
  defp take(replay) do
    result =
      best_effort(fn ->
        with {:ok, receipt} <- lookup(replay),
             :ok <- claim_take(replay),
             true <- live?(replay) do
          forget(replay, receipt)
          {:ok, receipt}
        end
      end)

    case result do
      {:ok, {%Receipt{} = receipt, payer}} -> {:ok, receipt, payer}
      {:ok, %Receipt{} = receipt} -> {:ok, receipt, nil}
      _missing -> :none
    end
  end

  defp lookup(%{request: request} = replay) do
    case live?(replay) && Store.get(store(replay), replay.receipt_key) do
      {:ok, {^request, {%Receipt{}, payer} = payment}} when is_binary(payer) or is_nil(payer) -> {:ok, payment}
      # Records saved before payer support can only attest a receipt.
      {:ok, {^request, %Receipt{} = receipt}} -> {:ok, receipt}
      _missing -> :none
    end
  end

  defp claim_take(replay) do
    store = store(replay)

    if Store.update_capable?(store) do
      ttl_ms = max(1, DateTime.diff(replay.expires, DateTime.utc_now(), :millisecond) + 1)

      case Store.update(store, replay.taken_key, &mark_taken/1, ttl_ms: ttl_ms) do
        {:ok, result} -> result
        error -> error
      end
    else
      Store.check_and_mark(store, replay.taken_key, true)
    end
  end

  defp mark_taken(:not_found), do: {:put, true, :ok}
  defp mark_taken(_existing), do: {:noop, :already_taken}

  defp forget(replay, receipt) do
    best_effort(fn -> Store.delete(store(replay), replay.receipt_key, {replay.request, receipt}) end)
  end

  defp live?(replay), do: DateTime.before?(DateTime.utc_now(), replay.expires)
  defp store(replay), do: Store.for_method(replay.store, "tempo")

  # A recovery-store fault cannot turn an already settled payment into a failure.
  defp best_effort(fun) do
    fun.()
  rescue
    # reach:disable-next-line bare_rescue
    _store_error -> :none
  catch
    :exit, _reason -> :none
  end
end
