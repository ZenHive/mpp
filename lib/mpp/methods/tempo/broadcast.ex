defmodule MPP.Methods.Tempo.Broadcast do
  @moduledoc false

  # Sends a signed 0x76 transaction and settles an ambiguous send by its
  # receipt (mppx `isAmbiguousBroadcastError` and the bounded receipt wait,
  # refs/mppx/src/tempo/server/Charge.ts:931-1015,1704-1735; mpp-rs
  # `recover_broadcast_receipt`,
  # refs/mpp-rs/src/protocol/methods/tempo/method/transaction_credential.rs:316-330,531-559).
  #
  # A send is ambiguous when the node may have taken the transaction: a
  # transport failure, an HTTP 5xx, a success answer without a usable result,
  # JSON-RPC code 4 (the EIP-7966 timeout for a pooled transaction), or a
  # message saying the node already holds it. Moderato (tempo/v1.18.2, probed
  # 2026-11-07) answers a resend of an included expiring-nonce transaction with
  # -32000 "expiring nonce transaction already included", and answered a sync
  # send with an HTTP 502 for a transaction it went on to mine. "nonce too low"
  # says some transaction used the nonce, so one receipt lookup tells whether
  # it was this one. Every other answer is a definitive rejection.
  #
  # An answer saying the node already holds or included the transaction means
  # this send was not the one that submitted it. A receipt recovered after such
  # an answer is reported as `:duplicate`, and a missing one as
  # `:duplicate_unresolved`, so the caller can tell its own broadcast from a
  # transaction submitted elsewhere (draft-tempo-charge-00 "Transaction
  # Verification"; mppx `isDuplicateBroadcastError`,
  # refs/mppx/src/tempo/server/Charge.ts:2013-2024).
  #
  # The sync send gets at most two thirds of the confirmation budget; receipt
  # polling runs until the budget ends, or until 2 s after `validBefore` and
  # then one final lookup, because an expired transaction can no longer be
  # included (mppx `confirmationTimeoutMs`).

  alias Onchain.Tempo.RPC

  @ambiguous_message ~r/\balready ?known\b|\bknown transaction\b|\bExpiringNonceReplay\b|\balready included\b/i
  @nonce_used_message ~r/\bnonce (?:too low|already used)\b/i
  @message_keys ~w(data detail details error errors message reason)
  @max_json_bytes 64 * 1024
  @max_json_depth 16
  @max_json_strings 256
  @eip7966_timeout 4
  @json_rpc_internal_error -32_603
  @validity_grace_ms 2_000

  @type option ::
          {:req_options, keyword()}
          | {:timeout_ms, pos_integer()}
          | {:interval_ms, pos_integer()}
          | {:valid_before, non_neg_integer() | nil}
          | {:clock, (-> integer()) | nil}

  @doc false
  @spec send_sync(String.t(), String.t(), String.t(), [option()]) ::
          {:ok, String.t(), map()}
          | {:duplicate, String.t(), map()}
          | {:error, :rejected | :unresolved | :duplicate_unresolved | :hash_mismatch}
  def send_sync(raw_hex, tx_hash, rpc_url, opts) do
    start = System.monotonic_time(:millisecond)
    timeout = Keyword.fetch!(opts, :timeout_ms)

    case rpc("eth_sendRawTransactionSync", raw_hex, rpc_url, opts[:req_options] || [], div(timeout * 2, 3)) do
      {:ok, %{"transactionHash" => hash} = receipt} when is_binary(hash) ->
        with :ok <- verify_hash(hash, tx_hash), do: {:ok, tx_hash, RPC.parse_receipt(receipt)}

      {:ok, _malformed} ->
        poll(tx_hash, rpc_url, opts, start + timeout)

      {:error, :ambiguous} ->
        poll(tx_hash, rpc_url, opts, start + timeout)

      {:error, :held} ->
        tx_hash |> poll(rpc_url, opts, start + timeout) |> duplicate()

      {:error, :nonce_used} ->
        tx_hash |> lookup_once(rpc_url, opts, :rejected) |> duplicate()

      {:error, :rejected} ->
        {:error, :rejected}
    end
  end

  # Without a receipt wait an ambiguous send is not polled; one lookup still
  # settles a resend of a transaction that is already included.
  @doc false
  @spec send_async(String.t(), String.t(), String.t(), [option()]) ::
          {:ok, String.t()}
          | {:ok, String.t(), map()}
          | {:duplicate, String.t(), map()}
          | {:error, :rejected | :unresolved | :duplicate_unresolved | :hash_mismatch}
  def send_async(raw_hex, tx_hash, rpc_url, opts) do
    case rpc("eth_sendRawTransaction", raw_hex, rpc_url, opts[:req_options] || [], Keyword.fetch!(opts, :timeout_ms)) do
      {:ok, hash} when is_binary(hash) ->
        with :ok <- verify_hash(hash, tx_hash), do: {:ok, tx_hash}

      {:ok, _malformed} ->
        lookup_once(tx_hash, rpc_url, opts, :unresolved)

      {:error, :ambiguous} ->
        lookup_once(tx_hash, rpc_url, opts, :unresolved)

      {:error, :held} ->
        tx_hash |> lookup_once(rpc_url, opts, :unresolved) |> duplicate()

      {:error, :nonce_used} ->
        tx_hash |> lookup_once(rpc_url, opts, :rejected) |> duplicate()

      {:error, :rejected} ->
        {:error, :rejected}
    end
  end

  # Reject mismatches in both modes as in refs/mppx/src/tempo/server/Charge.ts:1467-1470,1505-1508.
  # Using the receipt hash for replay and settlement as in refs/mpp-rs
  # transaction_credential.rs:1311,1340 would let the node choose the payment reference.
  defp verify_hash(hash, tx_hash) do
    if String.downcase(hash, :ascii) == String.downcase(tx_hash, :ascii), do: :ok, else: {:error, :hash_mismatch}
  end

  # Whether the transaction is included, asked before it is sent. Unlike the
  # recovery lookups, a failed or late lookup is an error here: the caller
  # must not send without knowing.
  @doc false
  @spec included(String.t(), String.t(), [option()]) :: {:ok, map()} | :not_found | :error
  def included(tx_hash, rpc_url, opts) do
    budget_ms = max(div(Keyword.fetch!(opts, :timeout_ms), 3), 1)

    case request("eth_getTransactionReceipt", tx_hash, rpc_url, opts[:req_options] || [], budget_ms) do
      {:ok, {:ok, %Req.Response{status: status, body: %{"result" => nil}}}} when status in 200..299 ->
        :not_found

      {:ok, {:ok, %Req.Response{status: status, body: %{"result" => %{} = receipt}}}} when status in 200..299 ->
        {:ok, RPC.parse_receipt(receipt)}

      _failed_or_late ->
        :error
    end
  end

  # One receipt lookup, bounded by a third of the confirmation budget: the
  # share the sync send leaves for receipt polling.
  @doc false
  @spec lookup(String.t(), String.t(), [option()]) :: {:ok, map()} | :not_found
  def lookup(tx_hash, rpc_url, opts) do
    fetch_receipt(tx_hash, rpc_url, opts, max(div(Keyword.fetch!(opts, :timeout_ms), 3), 1))
  end

  # Whether a node error message says the node already holds the transaction.
  @doc false
  @spec already_held?(String.t()) :: boolean()
  def already_held?(message) when is_binary(message), do: Regex.match?(@ambiguous_message, message)

  defp duplicate({:ok, tx_hash, receipt}), do: {:duplicate, tx_hash, receipt}
  defp duplicate({:error, :unresolved}), do: {:error, :duplicate_unresolved}
  defp duplicate({:error, :rejected}), do: {:error, :rejected}

  defp poll(tx_hash, rpc_url, opts, deadline) do
    valid_until = valid_until(opts)
    stop = min(deadline, monotonic_at(valid_until, opts))
    do_poll(tx_hash, rpc_url, opts, stop, stop < deadline)
  end

  defp do_poll(tx_hash, rpc_url, opts, stop, capped_by_validity?) do
    lookup_budget = max(stop - System.monotonic_time(:millisecond), 1)

    case fetch_receipt(tx_hash, rpc_url, opts, lookup_budget) do
      {:ok, receipt} ->
        {:ok, tx_hash, receipt}

      :not_found ->
        remaining = stop - System.monotonic_time(:millisecond)

        cond do
          remaining > 0 ->
            Process.sleep(min(Keyword.fetch!(opts, :interval_ms), remaining))
            do_poll(tx_hash, rpc_url, opts, stop, capped_by_validity?)

          # A transaction mined just before `validBefore` may only now be visible.
          capped_by_validity? ->
            lookup_once(tx_hash, rpc_url, opts, :unresolved)

          true ->
            {:error, :unresolved}
        end
    end
  end

  # A single lookup outside the polling window gets one poll interval.
  defp lookup_once(tx_hash, rpc_url, opts, miss) do
    case fetch_receipt(tx_hash, rpc_url, opts, Keyword.fetch!(opts, :interval_ms)) do
      {:ok, receipt} -> {:ok, tx_hash, receipt}
      :not_found -> {:error, miss}
    end
  end

  # A lookup failure or overrun is treated like a missing receipt: the outcome
  # stays open.
  defp fetch_receipt(tx_hash, rpc_url, opts, budget_ms) do
    req_options = Keyword.put(opts[:req_options] || [], :receive_timeout, budget_ms)

    case within(budget_ms, fn -> RPC.fetch_receipt(tx_hash, rpc_url, req_options: req_options) end) do
      {:ok, {:ok, receipt}} -> {:ok, receipt}
      _failed_or_late -> :not_found
    end
  end

  # Bounds a whole RPC call, connect and retries included, which a socket
  # receive timeout alone does not (mppx Charge.ts:943-970 `withDeadline`).
  # The call runs in a task, so `$callers` keeps Req.Test stubs reachable; a
  # raise inside it counts as a failed call rather than taking the caller down.
  defp within(budget_ms, fun) do
    task = Task.async(fn -> safely(fun) end)

    case Task.yield(task, budget_ms) || Task.shutdown(task, :brutal_kill) do
      {:ok, {:ok, result}} -> {:ok, result}
      _raised_or_late -> :timeout
    end
  end

  defp safely(fun) do
    {:ok, fun.()}
  rescue
    # reach:disable-next-line bare_rescue
    exception -> {:raised, exception}
  end

  defp valid_until(opts) do
    case opts[:valid_before] do
      valid_before when is_integer(valid_before) and valid_before > 0 -> valid_before * 1_000 + @validity_grace_ms
      _none -> :infinity
    end
  end

  # Converts a wall-clock deadline (unix ms, on the injected clock) to the
  # monotonic clock the poll loop runs on.
  defp monotonic_at(:infinity, _opts), do: :infinity

  defp monotonic_at(unix_ms, opts) do
    now = if is_function(opts[:clock], 0), do: opts[:clock].(), else: System.os_time(:millisecond)
    System.monotonic_time(:millisecond) + (unix_ms - now)
  end

  # The send is never retried: a resend after a lost answer is the caller's
  # receipt recovery, not a transport retry.
  defp rpc(method, raw_hex, rpc_url, req_options, budget_ms) do
    case request(method, raw_hex, rpc_url, Keyword.put(req_options, :decode_body, false), budget_ms) do
      {:ok, response} -> classify_response(response)
      :timeout -> {:error, :ambiguous}
    end
  end

  defp request(method, param, rpc_url, req_options, budget_ms) do
    body = Jason.encode!(%{"jsonrpc" => "2.0", "method" => method, "params" => [param], "id" => 1})
    http = [url: rpc_url, method: :post, headers: [{"content-type", "application/json"}], body: body]
    req_options = Keyword.merge(req_options, receive_timeout: budget_ms, retry: false)

    within(budget_ms, fn -> Req.request(http, req_options) end)
  end

  defp classify_response({:error, _exception}), do: {:error, :ambiguous}

  defp classify_response({:ok, %Req.Response{status: status, body: body}}) do
    raw = if is_binary(body), do: body, else: Jason.encode!(body)

    case rpc_envelope(raw) do
      {:ok, %{"result" => result}} when status in 200..299 ->
        {:ok, result}

      {:ok, %{"error" => %{"code" => @eip7966_timeout}}} when status not in 500..599 ->
        {:error, :ambiguous}

      {:ok, %{"error" => error}} ->
        {:error, duplicate_rpc_message(error) || duplicate_json(raw) || rpc_failure(error, status)}

      _other ->
        {:error, duplicate_json(raw) || http_failure(status)}
    end
  end

  # Large successful receipts still need ordinary RPC decoding. Other JSON
  # values are inspected only by the bounded duplicate classifier.
  defp rpc_envelope(<<?{, _::binary>> = raw), do: Jason.decode(raw)
  defp rpc_envelope(<<space, rest::binary>>) when space in [32, 9, 10, 13], do: rpc_envelope(rest)
  defp rpc_envelope(_raw), do: :not_rpc

  defp duplicate_rpc_message(%{"message" => message, "code" => code}) when is_binary(message) and is_integer(code),
    do: duplicate_message(message)

  defp duplicate_rpc_message(_other), do: nil

  defp rpc_failure(%{"code" => @json_rpc_internal_error}, _status), do: :ambiguous
  defp rpc_failure(_error, status) when status >= 500, do: :ambiguous
  defp rpc_failure(_error, _status), do: :rejected

  defp http_failure(status) when status in 200..299 or status >= 500, do: :ambiguous
  defp http_failure(_status), do: :rejected

  defp duplicate_message(text) do
    cond do
      already_held?(text) -> :held
      Regex.match?(@nonce_used_message, text) -> :nonce_used
      true -> nil
    end
  end

  defp duplicate_json(raw) do
    duplicate_message(raw) || decoded_duplicate(raw)
  end

  defp decoded_duplicate(raw) when byte_size(raw) <= @max_json_bytes do
    with true <- String.contains?(raw, "\\"),
         {:ok, value} <- Jason.decode(raw, objects: :ordered_objects),
         found when found in [:held, :nonce_used] <- scan(value, 0, @max_json_strings, true) do
      found
    else
      _ -> nil
    end
  end

  defp decoded_duplicate(_raw), do: nil

  # The traversal counts keys and values in wire order. Only message fields
  # and array elements on their paths contribute decoded text.
  defp scan(text, _depth, left, in_message?) when is_binary(text) do
    cond do
      left == 0 -> :limit
      in_message? -> duplicate_message(text) || left - 1
      true -> left - 1
    end
  end

  defp scan(%Jason.OrderedObject{values: fields}, depth, left, in_message?) do
    scan_children(fields, depth, left, fn
      _field, 0 ->
        :limit

      {key, value}, budget ->
        scan(value, depth + 1, budget - 1, in_message? and String.downcase(key, :ascii) in @message_keys)
    end)
  end

  defp scan(items, depth, left, in_message?) when is_list(items) do
    scan_children(items, depth, left, fn value, budget -> scan(value, depth + 1, budget, in_message?) end)
  end

  defp scan(_scalar, _depth, left, _in_message?), do: left

  defp scan_children(_children, @max_json_depth, _left, _visit), do: :limit

  defp scan_children(children, _depth, left, visit) do
    Enum.reduce_while(children, left, fn child, budget ->
      case visit.(child, budget) do
        left when is_integer(left) -> {:cont, left}
        stop -> {:halt, stop}
      end
    end)
  end
end
