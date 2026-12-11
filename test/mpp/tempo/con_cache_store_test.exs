defmodule MPP.Tempo.ConCacheStoreTest do
  use ExUnit.Case, async: true

  alias MPP.Tempo.ConCacheStore
  alias MPP.Tempo.Store

  # Only the tests tagged :short_ttl exercise expiry; every other test runs
  # against a long-lived cache so a slow suite cannot expire a value between
  # two assertions (observed once under full-suite load, Task 113).
  @ttl_ms 25
  @long_ttl_ms to_timeout(minute: 1)
  @ttl_check_interval_ms 10
  @expiry_timeout_ms 250
  @poll_interval_ms 5
  @atomic_attempts 12
  @task_timeout_ms to_timeout(second: 5)

  setup context do
    cache_name = unique_cache_name()
    ttl = if context[:short_ttl], do: @ttl_ms, else: @long_ttl_ms

    start_supervised!(
      ConCacheStore.child_spec(
        name: cache_name,
        ttl: ttl,
        ttl_check_interval: @ttl_check_interval_ms
      )
    )

    {:ok, store_opts: [name: cache_name]}
  end

  describe "child_spec/1" do
    test "uses the default cache id when no name is configured" do
      spec = ConCacheStore.child_spec()

      assert spec.id == {ConCacheStore, :mpp_tempo_dedup}

      assert {ConCacheStore, :start_link, [[name: :mpp_tempo_dedup, ttl_check_interval: _, global_ttl: global_ttl]]} =
               spec.start

      assert global_ttl == to_timeout(minute: 10)
    end

    test "uses a custom cache id when name is configured" do
      cache_name = unique_cache_name()
      spec = ConCacheStore.child_spec(name: cache_name)

      assert spec.id == {ConCacheStore, cache_name}
      assert {ConCacheStore, :start_link, [[name: ^cache_name, ttl_check_interval: _, global_ttl: _]]} = spec.start
      assert spec.type == :supervisor
    end
  end

  describe "get/2 and put/3" do
    test "stores and retrieves values", %{store_opts: store_opts} do
      key = "mpp:charge:put"
      value = %{tx_hash: "0xabc"}

      assert :not_found = ConCacheStore.get(key, store_opts)
      assert :ok = ConCacheStore.put(key, value, store_opts)
      assert {:ok, ^value} = ConCacheStore.get(key, store_opts)
    end
  end

  describe "TTL expiry" do
    test "a per-value TTL expires the prefixed key and a later plain put resets it", %{store_opts: opts} do
      store = {ConCacheStore, Keyword.put(opts, :key_prefix, "tenant:")}

      assert :ok = Store.put(store, "short", :first, ttl_ms: @ttl_ms)
      assert :ok = Store.put(store, "replaced", :first, ttl_ms: @ttl_ms)
      assert :ok = Store.put(store, "replaced", :second)
      assert {:ok, :first} = ConCacheStore.get("tenant:short", opts)

      assert_eventually_not_found("tenant:short", opts)
      assert {:ok, :second} = Store.get(store, "replaced")
    end

    @tag :short_ttl
    test "expires stored values after the configured TTL", %{store_opts: store_opts} do
      key = "mpp:charge:ttl"

      assert :ok = ConCacheStore.put(key, :seen, store_opts)
      assert {:ok, :seen} = ConCacheStore.get(key, store_opts)

      assert_eventually_not_found(key, store_opts)
    end
  end

  describe "check_and_mark/3 with :min_ttl_ms" do
    @tag :short_ttl
    test "keeps a mark past the cache TTL until :min_ttl_ms", %{store_opts: store_opts} do
      assert :ok =
               ConCacheStore.check_and_mark("mpp:proof:long", :seen, Keyword.put(store_opts, :min_ttl_ms, @long_ttl_ms))

      assert :ok = ConCacheStore.check_and_mark("mpp:proof:short", :seen, store_opts)

      assert_eventually_not_found("mpp:proof:short", store_opts)
      assert {:ok, :seen} = ConCacheStore.get("mpp:proof:long", store_opts)

      assert {:error, :already_exists} =
               ConCacheStore.check_and_mark("mpp:proof:long", :again, Keyword.put(store_opts, :min_ttl_ms, @long_ttl_ms))
    end

    @tag :short_ttl
    test "never shortens a mark below the cache TTL", %{store_opts: store_opts} do
      assert :ok = ConCacheStore.check_and_mark("mpp:proof:min", :seen, Keyword.put(store_opts, :min_ttl_ms, 1))
      assert {:ok, :seen} = ConCacheStore.get("mpp:proof:min", store_opts)
      assert_eventually_not_found("mpp:proof:min", store_opts)
    end

    test "a failed duplicate start keeps the running cache's TTL" do
      cache_name = unique_cache_name()

      start_supervised!(
        ConCacheStore.child_spec(name: cache_name, ttl: @ttl_ms, ttl_check_interval: @ttl_check_interval_ms)
      )

      opts = [name: cache_name]

      assert {:error, {:already_started, _pid}} =
               ConCacheStore.start_link(
                 name: cache_name,
                 global_ttl: @long_ttl_ms * 120,
                 ttl_check_interval: @ttl_check_interval_ms
               )

      assert :ok = ConCacheStore.check_and_mark("mpp:proof:dup", :seen, Keyword.put(opts, :min_ttl_ms, @long_ttl_ms))
      assert :ok = ConCacheStore.check_and_mark("mpp:proof:plain", :seen, opts)

      assert_eventually_not_found("mpp:proof:plain", opts)
      assert {:ok, :seen} = ConCacheStore.get("mpp:proof:dup", opts)
    end

    test "keeps the cache default for a cache not started by child_spec/1" do
      cache_name = unique_cache_name()
      start_supervised!({ConCache, name: cache_name, ttl_check_interval: false})

      assert :ok = ConCacheStore.check_and_mark("mpp:proof:plain", :seen, name: cache_name, min_ttl_ms: @long_ttl_ms)
      assert {:ok, :seen} = ConCacheStore.get("mpp:proof:plain", name: cache_name)
    end
  end

  describe "key_prefix" do
    test "same tx hash under two prefixes is independent", %{store_opts: store_opts} do
      tx_key = "mpp:charge:0xabc123"
      tenant_a_opts = Keyword.put(store_opts, :key_prefix, "tenant-a:")
      tenant_b_opts = Keyword.put(store_opts, :key_prefix, "tenant-b:")

      assert :ok = ConCacheStore.check_and_mark(tx_key, :tenant_a, tenant_a_opts)
      assert :ok = ConCacheStore.check_and_mark(tx_key, :tenant_b, tenant_b_opts)

      assert {:ok, :tenant_a} = ConCacheStore.get(tx_key, tenant_a_opts)
      assert {:ok, :tenant_b} = ConCacheStore.get(tx_key, tenant_b_opts)

      assert {:error, :already_exists} =
               ConCacheStore.check_and_mark(tx_key, :tenant_a_retry, tenant_a_opts)
    end

    test "omitting key_prefix leaves keys unchanged", %{store_opts: store_opts} do
      key = "mpp:charge:0xno-prefix"

      assert :ok = ConCacheStore.put(key, :value, store_opts)
      assert {:ok, :value} = ConCacheStore.get(key, store_opts)
      assert {:error, :already_exists} = ConCacheStore.check_and_mark(key, :other, store_opts)
    end
  end

  describe "check_and_mark/3" do
    test "marks a new key and rejects an existing key", %{store_opts: store_opts} do
      key = "mpp:charge:single"

      assert :ok = ConCacheStore.check_and_mark(key, :first, store_opts)
      assert {:error, :already_exists} = ConCacheStore.check_and_mark(key, :second, store_opts)
      assert {:ok, :first} = ConCacheStore.get(key, store_opts)
    end

    test "delete/3 removes a reserved key so it can be marked again", %{store_opts: store_opts} do
      key = "mpp:charge:release"

      assert :ok = ConCacheStore.check_and_mark(key, :reserved, store_opts)
      assert :ok = ConCacheStore.delete(key, :reserved, store_opts)
      assert :not_found = ConCacheStore.get(key, store_opts)
      assert :ok = ConCacheStore.check_and_mark(key, :retried, store_opts)
    end

    test "delete/3 leaves a later attempt's value when the token does not match", %{store_opts: store_opts} do
      key = "mpp:charge:stale-release"

      assert :ok = ConCacheStore.check_and_mark(key, :first, store_opts)
      assert :ok = ConCacheStore.put(key, :second, store_opts)
      assert :ok = ConCacheStore.delete(key, :first, store_opts)
      assert {:ok, :second} = ConCacheStore.get(key, store_opts)
    end

    test "delete/2 releases a matching key in the default cache" do
      key = "mpp:charge:default-delete-#{System.unique_integer([:positive])}"

      assert :ok = ConCacheStore.check_and_mark(key, :reserved)
      assert :ok = ConCacheStore.delete(key, :reserved)
      assert :not_found = ConCacheStore.get(key)
    end

    test "atomically allows only one concurrent mark per key", %{store_opts: store_opts} do
      key = "mpp:charge:atomic"
      parent = self()

      tasks =
        for attempt <- 1..@atomic_attempts do
          Task.async(fn ->
            send(parent, {:ready, attempt})

            receive do
              :go -> ConCacheStore.check_and_mark(key, {:attempt, attempt}, store_opts)
            after
              @task_timeout_ms -> {:error, :not_released}
            end
          end)
        end

      for attempt <- 1..@atomic_attempts do
        assert_receive {:ready, ^attempt}, @task_timeout_ms
      end

      Enum.each(tasks, fn task -> send(task.pid, :go) end)

      results = Task.await_many(tasks, @task_timeout_ms)
      unexpected = Enum.reject(results, &(&1 in [:ok, {:error, :already_exists}]))

      assert unexpected == []
      assert Enum.count(results, &(&1 == :ok)) == 1
      assert Enum.count(results, &(&1 == {:error, :already_exists})) == @atomic_attempts - 1
      assert {:ok, {:attempt, winner}} = ConCacheStore.get(key, store_opts)
      assert winner in 1..@atomic_attempts
    end
  end

  describe "update/3" do
    test "supports put, noop, and delete while returning callback results", %{store_opts: store_opts} do
      key = "mpp:sponsor-budget:update"

      assert {:ok, :created} =
               ConCacheStore.update(key, fn :not_found -> {:put, %{count: 1}, :created} end, store_opts)

      assert {:ok, %{count: 1}} = ConCacheStore.get(key, store_opts)

      assert {:ok, :unchanged} =
               ConCacheStore.update(key, fn _current -> {:noop, :unchanged} end, store_opts)

      assert {:ok, %{count: 1}} = ConCacheStore.get(key, store_opts)

      assert {:ok, :deleted} =
               ConCacheStore.update(key, fn _current -> {:delete, :deleted} end, store_opts)

      assert :not_found = ConCacheStore.get(key, store_opts)
    end

    @tag :short_ttl
    test "derives TTL from the exact value written", %{store_opts: store_opts} do
      key = "mpp:sponsor-budget:derived-ttl"
      derived_ttl_ms = @ttl_ms * 3

      assert {:ok, :stored} =
               ConCacheStore.update(
                 key,
                 fn :not_found -> {:put, %{ttl_ms: derived_ttl_ms}, :stored} end,
                 Keyword.put(store_opts, :ttl_ms, & &1.ttl_ms)
               )

      assert {:ok, %{ttl_ms: ^derived_ttl_ms}} = ConCacheStore.get(key, store_opts)
      assert_eventually_not_found(key, store_opts)
    end

    test "rejects invalid callback results and TTLs without overwriting", %{store_opts: store_opts} do
      key = "mpp:sponsor-budget:invalid"
      assert :ok = ConCacheStore.put(key, :original, store_opts)

      assert {:error, {:invalid_update_result, :bad}} =
               ConCacheStore.update(key, fn _current -> :bad end, store_opts)

      assert {:error, {:invalid_ttl_ms, 0}} =
               ConCacheStore.update(key, fn _current -> {:put, :changed, :ok} end, Keyword.put(store_opts, :ttl_ms, 0))

      assert {:ok, :original} = ConCacheStore.get(key, store_opts)
    end

    test "ignore_key_prefix addresses the shared physical row", %{store_opts: store_opts} do
      key = "mpp:sponsor-budget:42431:wallet"
      prefixed_opts = Keyword.put(store_opts, :key_prefix, "tenant-a:")

      assert {:ok, :stored} =
               ConCacheStore.update(
                 key,
                 fn :not_found -> {:put, :shared, :stored} end,
                 Keyword.put(prefixed_opts, :ignore_key_prefix, true)
               )

      assert {:ok, :shared} = ConCacheStore.get(key, store_opts)
      assert :not_found = ConCacheStore.get(key, prefixed_opts)
    end
  end

  defp assert_eventually_not_found(key, store_opts) do
    deadline = System.monotonic_time(:millisecond) + @expiry_timeout_ms
    wait_until_not_found(key, store_opts, deadline)
  end

  defp wait_until_not_found(key, store_opts, deadline) do
    case ConCacheStore.get(key, store_opts) do
      :not_found ->
        :ok

      {:ok, _value} ->
        if System.monotonic_time(:millisecond) >= deadline do
          flunk("expected #{inspect(key)} to expire within #{@expiry_timeout_ms}ms")
        else
          Process.sleep(@poll_interval_ms)
          wait_until_not_found(key, store_opts, deadline)
        end
    end
  end

  defp unique_cache_name do
    [:positive]
    |> System.unique_integer()
    |> then(&:"#{__MODULE__}.#{&1}")
  end
end
