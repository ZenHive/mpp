defmodule MPP.Methods.XRPL.RedeemLockLynxTest do
  @moduledoc """
  Lean 4 kernel-checked laws (Lynx) for the `MPP.Methods.XRPL.RedeemLock` lease
  protocol. Run with `mix test.lynx`.

  Each law is a concrete concurrent program over one address:

    * `waiter_acquires_after_release` / `waiter_acquires_after_crash`
      (`reaches:`) - a holder takes the lease and stays inside its callback;
      a waiter arrives, finds the holder's lease and monitors it; only then is
      the holder released, or killed. In some run the waiter is woken and
      acquires, the holder was alone when it entered, and the waiter's
      callback finds the holder no longer inside (or, after a kill, dead).
      The run is named by `PatientSchedule.patient` (prelude: no receive
      times out while another step exists) and followed by the kernel
      (`Lynx.reachable_of_schedule`); the schedule itself is not trusted.

    * `killed_holder_never_orphans_the_lease` (`ensures:`) - a holder is
      killed at any point of its call: before it asks, while holding, while
      releasing, or after. In every interleaving the lease is never orphaned:
      the table ends empty and the next caller acquires at once, alone, and
      leaves it empty; or it holds the entry of a lease process that has
      ended, and the next caller either acquires alone and leaves the table
      empty, or gives up with exactly `RedeemLock`'s timeout error, leaving
      the table empty or holding only that dead entry. `lynx_check`
      evaluates every run in Lean's kernel.

    * `caller_reclaims_a_stale_lease` (`reaches:`) - the table holds the
      entry of a lease process that has already ended. In some run a caller
      reclaims it: it acquires, its callback runs alone, and it leaves the
      table empty. Because Lynx timers are untimed (below), the `ensures:`
      law alone would also hold if a caller always gave up on a stale entry;
      this law shows reclaiming happens. Proven as the `waiter_acquires_*`
      laws are.

  ## Modeled boundaries

    * The laws call `RedeemLock.with_lease/5`, the body of `with_account/3`.
      `with_account/3` only adds its guards, the `RedeemLock` named table and
      `System.monotonic_time/1`. Lynx 0.4.0 models neither named ETS tables nor
      `:erlang.monotonic_time/1`, so the laws pass an unnamed table created
      with the same options as `RedeemLock.init/1` (minus `:named_table`), owned
      by the law's root process instead of the GenServer, and a model clock:
      `frozen/0` never advances, and `announcing/1` also tells the root each
      time it is read. `RedeemLock.init/1` and the GenServer are not verified.

    * Lynx timers are untimed: a `receive ... after n` with `n > 0` may expire
      at any step once its queued signals are handled. A caller that waits may
      therefore time out in the model whatever the clock says, and the
      `ensures:` law accepts the exact timeout error where a caller had to
      wait; the `reaches:` laws show the caller that does not time out.

    * Not verified here: mutual exclusion over every interleaving of two
      callers that hold or wait at the same time. Lean's kernel walks each
      interleaving of the two callers and their lease processes; every such
      program tried (an unordered race, and a holder with a waiter that must
      be woken) exceeded 11 GiB. `trust: :native` checks them in under 1 GiB,
      but trusts Lean's compiler, so they are not part of this suite.

    * `Kernel.inspect/1` and `ArgumentError` are cut off. Only
      `MPP.Errors.new/2` reaches them, for an unknown problem type. A cutoff
      that is reached fails the proof, so the laws also show it is not.
  """
  use ExUnit.Case, async: false
  use Lynx.Case

  alias MPP.Methods.XRPL.RedeemLock

  @moduletag :lynx
  @moduletag timeout: :infinity

  @address "rDestination"
  @timeout_ms 5

  defp table, do: :ets.new(:leases, [:public, :set, read_concurrency: true])

  defp frozen, do: fn -> 0 end

  # `frozen/0` that also tells the root each time the caller reads it.
  defp announcing(root) do
    fn ->
      send(root, {:clock, self()})
      0
    end
  end

  # The critical section: true when no other caller is inside. Entering and
  # leaving are separate steps, so two callers inside at once see each other
  # in some interleaving.
  defp alone?(occupancy) do
    inside = :atomics.add_get(occupancy, 1, 1)
    :atomics.sub(occupancy, 1, 1)
    inside == 1
  end

  # The waiter reads, inside its callback, that the holder is not inside: if
  # both could hold the lease at once, some interleaving would run the read
  # while the holder is. A released holder has counted itself out; a killed
  # one has not, so the waiter must also accept finding it dead.
  defp waiter_callback(:release, occupancy, _holder), do: fn -> :atomics.get(occupancy, 1) == 0 end
  defp waiter_callback(:kill, occupancy, holder), do: fn -> alone_or_holder_dead?(occupancy, holder) end

  # As `alone?/1`, for a caller that waited on `holder`: a holder that was
  # killed inside its callback stays counted, and cannot use the lease.
  defp alone_or_holder_dead?(occupancy, holder), do: :atomics.get(occupancy, 1) == 0 or not Process.alive?(holder)

  # Exactly the error `RedeemLock` gives when acquisition times out.
  @timeout_error MPP.Errors.new(:settlement_failed, "XRPL redemption lease acquisition timed out")

  defp timed_out?(result), do: result == {:error, @timeout_error}

  defp free?(table), do: :ets.lookup(table, @address) == []

  # A caller that arrives now does not wait: it acquires, alone, and leaves the table empty.
  defp acquires_at_once?(table, occupancy) do
    RedeemLock.with_lease(table, @address, fn -> alone?(occupancy) end, @timeout_ms, frozen()) == true and
      free?(table)
  end

  defp collect(0), do: []

  defp collect(count) do
    receive do
      {:result, result} -> [result | collect(count - 1)]
    end
  end

  # A holder keeps the lease until it is told to `:release` or is killed, and a
  # waiter asks for it meanwhile. The waiter's clock tells the root when it is
  # read: once for the deadline, and again after the waiter has found the
  # holder's lease and monitors it. Only then does the holder end, so the
  # waiter has to be woken. Returns whether the holder was alone and what the
  # waiter's call gave.
  def waiter_after(ending) do
    table = table()
    occupancy = :atomics.new(1, [])
    root = self()

    {holder, holder_down} =
      spawn_monitor(fn ->
        RedeemLock.with_lease(
          table,
          @address,
          fn ->
            # Inside from here until it is released, or killed.
            inside = :atomics.add_get(occupancy, 1, 1)
            send(root, {:held, inside == 1})

            receive do
              :release -> :atomics.sub(occupancy, 1, 1)
            end
          end,
          @timeout_ms,
          frozen()
        )
      end)

    held_alone =
      receive do
        {:held, alone} -> alone
      end

    waiter =
      spawn(fn ->
        send(
          root,
          {:result,
           RedeemLock.with_lease(
             table,
             @address,
             waiter_callback(ending, occupancy, holder),
             @timeout_ms,
             announcing(root)
           )}
        )
      end)

    await_clock_read(waiter)
    await_clock_read(waiter)

    case ending do
      :release -> send(holder, :release)
      :kill -> Process.exit(holder, :kill)
    end

    [result] = collect(1)
    await_down(holder_down, holder)
    %{held_alone: held_alone, result: result}
  end

  # The waiter is woken and acquires: its callback runs, and finds the holder
  # not inside (or, after a kill, dead).
  def waiter_acquires?(ending), do: match?(%{held_alone: true, result: true}, waiter_after(ending))

  # A holder is killed at any point of its call: before it asks, while it
  # holds the lease, as it releases, or after. The lease is never orphaned:
  # the table ends empty and the next caller acquires at once, or it holds the
  # entry of a lease process that has ended, which the next caller reclaims.
  def killed_holder_never_orphans? do
    table = table()
    occupancy = :atomics.new(1, [])

    {holder, holder_down} =
      spawn_monitor(fn ->
        RedeemLock.with_lease(table, @address, fn -> :held end, @timeout_ms, frozen())
      end)

    Process.exit(holder, :kill)
    await_down(holder_down, holder)
    settled(table, occupancy) in [:free, :reclaimable]
  end

  # What the table holds once every caller has ended: nothing (`:free`), or the
  # entry of a killed holder whose lease process has ended (`:stale`), which the
  # next caller removes once that process's `:DOWN` reaches it.
  defp lease_state(table) do
    case :ets.lookup(table, @address) do
      [] ->
        :free

      [{@address, lease}] ->
        ref = Process.monitor(lease)
        await_down(ref, lease)
        {:stale, lease}
    end
  end

  # How the lease stands once every caller has ended:
  #
  #   * `:free` - the table has no entry, and a caller arriving now acquires
  #     at once
  #   * `:reclaimable` - a killed holder left its entry behind, its lease
  #     process has ended, and a caller arriving now acquires alone and leaves
  #     the table empty, or times out leaving it empty or holding only that
  #     dead entry
  #
  # Anything else is an orphaned or broken lease.
  defp settled(table, occupancy) do
    case lease_state(table) do
      :free ->
        if acquires_at_once?(table, occupancy), do: :free, else: :broken

      {:stale, stale_lease} ->
        next = RedeemLock.with_lease(table, @address, fn -> alone?(occupancy) end, @timeout_ms, frozen())
        if after_stale?(next, table, stale_lease), do: :reclaimable, else: :broken
    end
  end

  defp after_stale?(true, table, _stale_lease), do: free?(table)

  defp after_stale?(next, table, stale_lease) do
    timed_out?(next) and :lists.member(:ets.lookup(table, @address), [[], [{@address, stale_lease}]])
  end

  # The table holds the entry of a lease process that has already ended. The
  # caller reclaims it: it acquires, runs its callback alone, and leaves the
  # table empty.
  def caller_reclaims_stale_lease? do
    table = table()
    occupancy = :atomics.new(1, [])
    {stale_lease, stale_down} = spawn_monitor(fn -> :ok end)
    await_down(stale_down, stale_lease)
    :ets.insert(table, {@address, stale_lease})

    RedeemLock.with_lease(table, @address, fn -> alone?(occupancy) end, @timeout_ms, frozen()) == true and
      free?(table)
  end

  defp await_down(ref, pid) do
    receive do
      {:DOWN, ^ref, :process, ^pid, _reason} -> :ok
    end
  end

  defp await_clock_read(caller) do
    receive do
      {:clock, ^caller} -> :ok
    end
  end

  laws "waiter acquires after release" do
    prelude("redeem_lock_lynx/prelude")
    cutoff(&Kernel.inspect/1)
    cutoff(ArgumentError)

    law(waiter_acquires_after_release,
      reaches: waiter_acquires?(:release),
      proof: ~LEAN"""
      refine ⟨24, ?_⟩
      exact Lynx.reachable_of_schedule _ Lynx.Outcome.isTrue (fun _ _ => 0)
        (schedule := PatientSchedule.patient 400
          (Lynx.Concurrent.Kernel.Config.start {}
            (Lynx.apply «waiter_acquires_after_release:reaches/0» Erlang.program.fun_table 24) (fun _ _ => 0)))
        (by lynx_concurrent_kernel) fun _ => Lynx.Outcome.eq_of_isTrue
      """
    )
  end

  laws "waiter acquires after crash" do
    prelude("redeem_lock_lynx/prelude")
    cutoff(&Kernel.inspect/1)
    cutoff(ArgumentError)

    law(waiter_acquires_after_crash,
      reaches: waiter_acquires?(:kill),
      proof: ~LEAN"""
      refine ⟨24, ?_⟩
      exact Lynx.reachable_of_schedule _ Lynx.Outcome.isTrue (fun _ _ => 0)
        (schedule := PatientSchedule.patient 400
          (Lynx.Concurrent.Kernel.Config.start {}
            (Lynx.apply «waiter_acquires_after_crash:reaches/0» Erlang.program.fun_table 24) (fun _ _ => 0)))
        (by lynx_concurrent_kernel) fun _ => Lynx.Outcome.eq_of_isTrue
      """
    )
  end

  laws "caller reclaims a stale lease" do
    prelude("redeem_lock_lynx/prelude")
    cutoff(&Kernel.inspect/1)
    cutoff(ArgumentError)

    law(caller_reclaims_a_stale_lease,
      reaches: caller_reclaims_stale_lease?(),
      proof: ~LEAN"""
      refine ⟨24, ?_⟩
      exact Lynx.reachable_of_schedule _ Lynx.Outcome.isTrue (fun _ _ => 0)
        (schedule := PatientSchedule.patient 400
          (Lynx.Concurrent.Kernel.Config.start {}
            (Lynx.apply «caller_reclaims_a_stale_lease:reaches/0» Erlang.program.fun_table 24) (fun _ _ => 0)))
        (by lynx_concurrent_kernel) fun _ => Lynx.Outcome.eq_of_isTrue
      """
    )
  end

  laws "killed holder never orphans the lease" do
    cutoff(&Kernel.inspect/1)
    cutoff(ArgumentError)

    law(killed_holder_never_orphans_the_lease,
      ensures: killed_holder_never_orphans?(),
      proof: ~LEAN"""
      lynx_check (depth := 24)
      """
    )
  end
end
