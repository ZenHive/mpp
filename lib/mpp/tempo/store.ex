defmodule MPP.Tempo.Store do
  @moduledoc """
  Behaviour for atomic Tempo state stores used by `MPP.Methods.Tempo`.

  Prevents replay attacks by tracking which transaction hashes have already
  been used. HMAC-bound challenges prevent cross-request replay; this store
  prevents a client from resubmitting the same signed transaction within
  the store's TTL window.

  Single-use marks bound to a challenge are kept at least until the challenge
  expires plus 30 seconds (mpp-rs `tempo.rs` proof reservations), whatever the
  endpoint's `expires_in`: `MPP.Tempo.ConCacheStore` extends such a mark beyond
  its TTL when needed, and a custom store does the same by exporting the
  optional `c:check_and_mark_ttl/3`. A custom store without it keeps every mark
  for its own TTL, which must cover the challenge lifetime. For Tempo charges
  issued with credential grace, hash claims must last until five minutes after
  expiry across all servers sharing the store, even with a shorter configured
  grace. Recoverable Tempo receipts and their consumption marks use the same
  five-minute retention window.

  ## Built-in Store

  `MPP.Tempo.ConCacheStore` provides an ETS-based implementation with automatic
  TTL expiry via ConCache. It is started by the `:mpp` application as the **default**
  store, so replay protection is on out of the box (issue #7). For most
  single-node deployments this is all you need; for multi-node, configure a shared
  backend (Redis/Postgres) as your `:store`.

  The default is refused on a runtime that looks multi-instance: a payment on a
  route with no store configured raises `ArgumentError` when the node is
  connected to other visible nodes, or when one of `AWS_LAMBDA_FUNCTION_NAME`,
  `DYNO`, `FLY_APP_NAME`, `K_SERVICE`, `RAILWAY_ENVIRONMENT`, `RENDER` is set.
  Name `MPP.Tempo.ConCacheStore` explicitly as the store to accept dedup scoped
  to one instance there. `MPP.Session.Store` and `MPP.Subscription.Store` treat
  their ETS defaults the same way.

  ## Custom Implementations

  Implement this behaviour with your choice of backend (Redis, database, etc.)
  for custom needs. Store lifecycle and cleanup are the consumer's responsibility.

  Fee sponsorship additionally requires `update/3`. The update callback must be
  atomic for one key and must honor `:ttl_ms` without expiring the value earlier.
  All nodes and endpoints sponsoring the same wallet must select the same physical
  backend. Separate store instances provide separate bounds even when their module
  and configuration are otherwise identical.

  The transaction path may `delete/2` a reserved slot after a definite
  pre-broadcast failure (hosted fill, co-sign, missing config, simulate revert)
  so the same signed bytes remain retriable. The reservation value is an
  **attempt token**; `delete/2` is compare-and-delete on that token so a
  delayed release cannot remove a later attempt's reservation or mark after
  TTL eviction. `delete/2` is optional: stores that omit it fall back to
  `update/3` that compares the stored value to the expected token, otherwise
  the key is retained until TTL expiry (the conservative retain path).

  ## Deployment Strategies

  The store choice depends on your deployment topology:

  - **Single node:** `ConCacheStore` is sufficient — all requests hit the same ETS table.
  - **Multi-node:** Use one shared backend (Redis, Postgres) so a transaction
    presented to a different node is still caught. Sticky routing does not replace
    it: the client chooses which node a request reaches (by dropping the cookie or
    varying the routing key), so per-node stores are never effectively global.

  Keys are formatted as `"mpp:charge:<lowercase_hex_value>"` where the value is
  the transaction hash (for `type="hash"`) or the full serialized transaction
  hex (for `type="transaction"`). `MPP.Methods.Tempo` also writes
  `"mpp:charge:broadcast:<transaction_hash>"` for a send whose outcome is open;
  its value is the id of the challenge that sent it, and it is removed once
  the send is settled or rejected.

  ## Multi-tenant key prefixes

  When several endpoints share one `ConCacheStore` instance, pass a distinct
  `:key_prefix` in the store opts so identical transaction hashes do not collide:

      "store" => {MPP.Tempo.ConCacheStore, name: :shared_dedup, key_prefix: "billing:"}

  Prefixes are prepended to every backing key (mppx `Store.from/2` parity).
  Default is no prefix — behavior is unchanged when omitted.

  ## Example

      defmodule MyApp.PaymentStore do
        @behaviour MPP.Tempo.Store

        def get(key) do
          case :ets.lookup(:payment_dedup, key) do
            [{^key, value}] -> {:ok, value}
            [] -> :not_found
          end
        end

        def put(key, value) do
          :ets.insert(:payment_dedup, {key, value})
          :ok
        end

        def check_and_mark(key, value) do
          if :ets.insert_new(:payment_dedup, {key, value}) do
            :ok
          else
            {:error, :already_exists}
          end
        end

        # Compare and delete in one ETS operation; a lookup followed by a
        # delete would let a concurrent reserve slip in between.
        def delete(key, expected) do
          :ets.select_delete(:payment_dedup, [{{key, expected}, [], [true]}])
          :ok
        end
      end

  Then pass it in method_config:

      plug MPP.Plug,
        method: MPP.Methods.Tempo,
        method_config: %{
          "rpc_url" => "https://rpc.moderato.tempo.xyz",
          "store" => MyApp.PaymentStore
        }
  """

  alias MPP.InstanceLocal
  alias MPP.Tempo.ConCacheStore

  @type store_ref :: module() | {module(), keyword()}

  # The app-started default dedup store (started by MPP.Application). A bare
  # module ref resolves to the default ConCache instance (name :mpp_tempo_dedup).
  @default_store ConCacheStore

  @doc """
  Return the default dedup store started by the `:mpp` application.

  Replay protection is on by default (issue #7); this is the store
  used when a method/plug is configured without an explicit `:store`.
  """
  @spec default_store() :: module()
  def default_store, do: @default_store

  @doc """
  Resolve a configured `:store` option to the store actually used at runtime.

    * `nil` (absent / not configured) → the app-started `default_store/0` (on by default)
    * `false` → `nil` (explicit opt-out — no replay protection)
    * any other ref → returned unchanged

  Callers validate the ref separately (see each method's `validate_store!/1`);
  this only applies the default-on / opt-out policy.
  """
  @spec resolve(store_ref() | nil | false) :: store_ref() | nil
  def resolve(nil), do: @default_store
  def resolve(false), do: nil
  def resolve(store), do: store

  @doc """
  Resolve a route's configured `:store` at verification time.

  Same policy as `resolve/1`, except that the fall-back to `default_store/0`
  is refused on a multi-instance runtime: when no store is configured and the
  node is connected to other nodes, or a multi-instance platform variable is
  set (`FLY_APP_NAME`, `K_SERVICE`, `DYNO`, `RENDER`, `RAILWAY_ENVIRONMENT`,
  `AWS_LAMBDA_FUNCTION_NAME`), this raises `ArgumentError`. Naming the store,
  `MPP.Tempo.ConCacheStore` included, never raises. `method` is the payment
  method name used in the error message.
  """
  @spec for_method(store_ref() | nil | false, String.t()) :: store_ref() | nil
  def for_method(nil, method) when is_binary(method) do
    InstanceLocal.default!(@default_store, method: method, option: ~s(method_config "store"), behaviour: __MODULE__)
  end

  def for_method(store, method) when is_binary(method), do: resolve(store)

  @doc """
  Whether `store` exports the dedup callbacks every configured store must provide
  (`get/1`, `put/2`, `check_and_mark/2`).

  Loads the module first: `function_exported?/3` answers `false` for a module that
  is merely compiled but not yet loaded, so a valid custom store configured before
  its first call would otherwise be rejected at init.
  """
  @spec dedup_capable?(term()) :: boolean()
  def dedup_capable?(store) when is_atom(store) do
    Code.ensure_loaded?(store) and function_exported?(store, :get, 1) and
      function_exported?(store, :put, 2) and function_exported?(store, :check_and_mark, 2)
  end

  def dedup_capable?(_store), do: false

  @doc """
  Whether `store` exports the atomic `update/3` callback that fee sponsorship requires.

  Loads the module first, for the same reason as `dedup_capable?/1`.
  """
  @spec update_capable?(term()) :: boolean()
  def update_capable?({ConCacheStore, _opts}), do: update_capable?(ConCacheStore)
  def update_capable?(store) when is_atom(store), do: Code.ensure_loaded?(store) and function_exported?(store, :update, 3)
  def update_capable?(_store), do: false

  @doc """
  Whether `store` exports the optional `delete/2` callback used to release a
  reserved dedup slot with compare-and-delete on the attempt token.

  Loads the module first, for the same reason as `dedup_capable?/1`. Stores
  that return `false` still participate in `delete/3` via the `update/3`
  fallback when they export it.
  """
  @spec delete_capable?(term()) :: boolean()
  def delete_capable?({ConCacheStore, _opts}), do: delete_capable?(ConCacheStore)
  def delete_capable?(store) when is_atom(store), do: Code.ensure_loaded?(store) and function_exported?(store, :delete, 2)
  def delete_capable?(_store), do: false

  @doc """
  Apply an optional `:key_prefix` from store opts to a logical dedup key.

  Used by `MPP.Tempo.ConCacheStore`; custom stores may call this for parity with
  mppx's `Store.from(store, { keyPrefix })` wrapper. Default is no prefix.
  """
  @spec storage_key(String.t(), keyword()) :: String.t()
  def storage_key(key, opts \\ []) do
    case Keyword.get(opts, :key_prefix, "") do
      "" -> key
      prefix when is_binary(prefix) -> prefix <> key
    end
  end

  @doc """
  Look up a key in the store.

  Returns `{:ok, value}` if found, `:not_found` if the key doesn't exist,
  or `{:error, reason}` on store failure.
  """
  @callback get(key :: String.t()) :: {:ok, term()} | :not_found | {:error, term()}

  @doc """
  Store a key-value pair.

  Returns `:ok` on success or `{:error, reason}` on store failure.
  """
  @callback put(key :: String.t(), value :: term()) :: :ok | {:error, term()}

  @doc """
  Store a value with a per-write expiry. A positive `:ttl_ms` in milliseconds
  replaces the key's previous TTL. A plain put uses the store's default again.

  Optional. Stores without this callback receive `c:put/2` and retain the
  value according to their own expiry policy.
  """
  @callback put(key :: String.t(), value :: term(), opts :: keyword()) :: :ok | {:error, term()}

  @doc """
  Atomically check if a key exists and mark it if not.

  This is the critical operation for preventing concurrent replay attacks.
  The store MUST implement it atomically (Redis SETNX, DB upsert with a unique
  constraint, ConCache row isolation, etc.) so concurrent requests with the same
  key are serialized — only the first succeeds.

  Returns `:ok` if the key was not present and is now marked,
  `{:error, :already_exists}` if the key was already present,
  or `{:error, reason}` on store failure.

  **Required.** A store that does not export `check_and_mark/2` is rejected at
  `Plug.init` / `validate_config!` — the library never falls back to a
  non-atomic `get/1` + `put/2`, which would leave a TOCTOU replay window
  (see GHSA-w8j7-7qc3-5f24).
  """
  @callback check_and_mark(key :: String.t(), value :: term()) ::
              :ok | {:error, :already_exists} | {:error, term()}

  @doc """
  Atomically update one key and return a caller-defined result.

  The callback receives `:not_found` or the current value and returns one of:

    * `{:put, new_value, result}` — store `new_value`
    * `{:delete, result}` — delete the key
    * `{:noop, result}` — leave the key unchanged

  Options used by sponsor budgets:

    * `:ttl_ms` — a positive millisecond TTL or a function deriving it from the
      exact new value inside the atomic update
    * `:ignore_key_prefix` — bypass caller-specific replay prefixes

  This callback is optional for replay-only stores, but a sponsorship-enabled
  configuration is rejected unless the explicitly selected store exports it.
  """
  @callback update(
              key :: String.t(),
              fun :: (term() | :not_found -> {:put, term(), result} | {:delete, result} | {:noop, result}),
              opts :: keyword()
            ) :: {:ok, result} | {:error, term()}
            when result: term()

  @doc """
  Delete a previously reserved key only when it still holds `expected`.

  Used to **release** a transaction-path dedup slot after a failure that
  definitely did not broadcast (hosted fill, co-sign, missing `rpc_url`,
  a reverting or operationally failing `eth_simulateV1`, which is read-only
  and cannot broadcast). Ambiguous broadcast outcomes must **retain**
  the slot instead of calling this.

  The stored value is the attempt token written at reserve time. Delete
  only when it still matches `expected`. A mismatch — the slot was replaced
  after TTL expiry by a later attempt's reservation or mark — is a
  successful no-op: return `:ok` and leave the current value.

  The compare and the delete MUST be one atomic operation (ETS
  `select_delete`, a Redis Lua script or `WATCH`/`MULTI`, a SQL `DELETE ...
  WHERE value = ?`). A read followed by a separate delete lets a concurrent
  attempt reserve the slot between the two steps, and the stale release then
  removes that attempt's reservation — the ownership bug this callback exists
  to prevent. The built-in `MPP.Tempo.ConCacheStore` runs both steps inside
  `ConCache.isolated/3`.

  Optional. The `delete/3` dispatcher prefers this callback, falls back to
  `update/3` that compares the stored value to `expected` when this callback
  is missing, and returns `{:error, :unsupported}` when the store exports
  neither — the caller then retains the key until TTL expiry.
  """
  @callback delete(key :: String.t(), expected :: term()) :: :ok | {:error, term()}

  @doc """
  Atomically check and mark a key, keeping the mark for at least `ttl_ms`.

  Same contract as `c:check_and_mark/2`. `ttl_ms` is a lower bound: a store
  with a longer TTL keeps its own. Called for marks bound to a challenge, with
  the time until the challenge expires plus a margin.

  Optional. A store without it gets `c:check_and_mark/2`, and its TTL must
  then cover the full retention window described above.
  """
  @callback check_and_mark_ttl(key :: String.t(), value :: term(), ttl_ms :: pos_integer()) ::
              :ok | {:error, :already_exists} | {:error, term()}

  @optional_callbacks [put: 3, update: 3, delete: 2, check_and_mark_ttl: 3]

  @doc """
  Look up a key using either a store module or `{MPP.Tempo.ConCacheStore, opts}`.
  """
  @spec get(store_ref(), String.t()) ::
          {:ok, term()} | :not_found | {:error, term()}
  def get({ConCacheStore, opts}, key), do: ConCacheStore.get(key, opts)
  def get(store, key), do: store.get(key)

  @doc """
  Store a key-value pair using either a store module or `{MPP.Tempo.ConCacheStore, opts}`.
  """
  @spec put(store_ref(), String.t(), term()) :: :ok | {:error, term()}
  def put({ConCacheStore, opts}, key, value), do: ConCacheStore.put(key, value, opts)
  def put(store, key, value), do: store.put(key, value)

  @doc """
  Store a value with an optional positive `:ttl_ms` in milliseconds.
  Stores without `c:put/3` use their ordinary `c:put/2` expiry policy.
  """
  @spec put(store_ref(), String.t(), term(), keyword()) :: :ok | {:error, term()}
  def put(store, key, value, opts) do
    case Keyword.fetch(opts, :ttl_ms) do
      :error -> put(store, key, value)
      {:ok, ttl_ms} when is_integer(ttl_ms) and ttl_ms > 0 -> put_with_ttl(store, key, value, ttl_ms)
      {:ok, invalid} -> {:error, {:invalid_ttl_ms, invalid}}
    end
  end

  defp put_with_ttl({ConCacheStore, opts}, key, value, ttl_ms),
    do: ConCacheStore.put(key, value, Keyword.put(opts, :ttl_ms, ttl_ms))

  defp put_with_ttl(store, key, value, ttl_ms) do
    if Code.ensure_loaded?(store) and function_exported?(store, :put, 3),
      do: store.put(key, value, ttl_ms: ttl_ms),
      else: store.put(key, value)
  end

  @doc """
  Atomically check and mark a key using either a store module or `{MPP.Tempo.ConCacheStore, opts}`.
  """
  @spec check_and_mark(store_ref(), String.t(), term()) ::
          :ok | {:error, :already_exists} | {:error, term()}
  def check_and_mark({ConCacheStore, opts}, key, value), do: ConCacheStore.check_and_mark(key, value, opts)
  def check_and_mark(store, key, value), do: store.check_and_mark(key, value)

  @doc """
  Atomically check and mark a key bound to a challenge.

  `:challenge_expires` (the challenge's RFC 3339 `expires`, or `nil`) keeps
  the mark until that time plus 30 seconds, through
  `c:check_and_mark_ttl/3` where the store supports it. Without an expiry this
  is `check_and_mark/3`.
  """
  @spec check_and_mark(store_ref(), String.t(), term(), keyword()) ::
          :ok | {:error, :already_exists} | {:error, term()}
  def check_and_mark(store, key, value, opts) do
    case expiry_ttl_ms(Keyword.get(opts, :challenge_expires)) do
      nil -> check_and_mark(store, key, value)
      ttl_ms -> check_and_mark_ttl(store, key, value, ttl_ms)
    end
  end

  defp check_and_mark_ttl({ConCacheStore, opts}, key, value, ttl_ms),
    do: ConCacheStore.check_and_mark(key, value, Keyword.put(opts, :min_ttl_ms, ttl_ms))

  defp check_and_mark_ttl(store, key, value, ttl_ms) do
    if Code.ensure_loaded?(store) and function_exported?(store, :check_and_mark_ttl, 3) do
      store.check_and_mark_ttl(key, value, ttl_ms)
    else
      store.check_and_mark(key, value)
    end
  end

  # mpp-rs reserves proofs until `expires + 30 s`
  # (`refs/mpp-rs/src/protocol/methods/tempo/method/proof_credential.rs`, #673).
  @mark_margin_ms 30_000

  @doc "Milliseconds until an RFC 3339 expiry plus the 30-second retention margin."
  @spec expiry_ttl_ms(String.t() | nil) :: pos_integer() | nil
  def expiry_ttl_ms(expires) when is_binary(expires) do
    case DateTime.from_iso8601(expires) do
      {:ok, expires_at, _offset} -> max(DateTime.diff(expires_at, DateTime.utc_now(), :millisecond), 0) + @mark_margin_ms
      {:error, _reason} -> nil
    end
  end

  def expiry_ttl_ms(_expires), do: nil

  @doc """
  Atomically update a key using either a store module or configured `ConCacheStore`.
  """
  @spec update(store_ref(), String.t(), (term() | :not_found -> term()), keyword()) ::
          {:ok, term()} | {:error, term()}
  def update(store, key, fun, opts \\ [])

  def update({ConCacheStore, store_opts}, key, fun, opts) do
    ConCacheStore.update(key, fun, Keyword.merge(store_opts, opts))
  end

  def update(store, key, fun, opts), do: store.update(key, fun, opts)

  @doc """
  Compare-and-delete a key using either a store module or configured `ConCacheStore`.

  Prefers native `delete/2` with the expected attempt token. Stores that omit
  it fall back to `update/3` that deletes only when the stored value matches
  `expected`. Otherwise returns `{:error, :unsupported}` so the caller can
  retain the slot until TTL expiry.
  """
  @spec delete(store_ref(), String.t(), term()) :: :ok | {:error, term()}
  def delete({ConCacheStore, opts}, key, expected), do: ConCacheStore.delete(key, expected, opts)

  def delete(store, key, expected) when is_atom(store) do
    cond do
      delete_capable?(store) -> store.delete(key, expected)
      update_capable?(store) -> delete_via_update(store, key, expected)
      true -> {:error, :unsupported}
    end
  end

  def delete(_store, _key, _expected), do: {:error, :unsupported}

  @spec delete_via_update(store_ref(), String.t(), term()) :: :ok | {:error, term()}
  defp delete_via_update(store, key, expected) do
    case update(store, key, &compare_delete(&1, expected)) do
      {:ok, _result} -> :ok
      {:error, _reason} = error -> error
    end
  end

  @spec compare_delete(term() | :not_found, term()) :: {:delete, :ok} | {:noop, :ok}
  defp compare_delete(current, expected) when current === expected, do: {:delete, :ok}
  defp compare_delete(_current, _expected), do: {:noop, :ok}
end
