defmodule MPP.Client.BudgetLynxTest.Payer do
  @moduledoc false
  # A payment in flight: reserves an amount, then settles it one of the ways
  # its argument allows, or ends holding it. `counted` is what the payer knows
  # must count as spent, in tenths of a dollar.
  use Lynx.Recorder
  use Lynx.Client

  alias MPP.Client.Budget

  def init(%{budget: budget}, endings), do: %{budget: budget, endings: endings, counted: 0}

  def turn(%{budget: budget, endings: endings, counted: counted} = state) do
    # $2 or $3 as whole dollars, or $2.5 in tenths, which raises the budget's scale.
    # $2 followed by $2.5 fits inside $5, exercising `rescale/2` with an open reservation.
    {amount, decimals, tenths} = choose([{2, 0, 20}, {3, 0, 30}, {25, 1, 25}])
    requirement = %{network: "eip155:4217", asset: "0x20c0", amount: amount, currency: "USD", decimals: decimals}

    case Budget.reserve(budget, requirement) do
      {:ok, reservation} ->
        case choose(endings) do
          :commit ->
            :ok = Budget.commit(budget, reservation)
            {:ok, %{state | counted: counted + tenths}}

          :release ->
            :ok = Budget.release(budget, reservation)
            {:ok, state}

          :commit_twice ->
            :ok = Budget.commit(budget, reservation)
            :ok = Budget.commit(budget, reservation)
            {:ok, %{state | counted: counted + tenths}}

          :commit_then_release ->
            :ok = Budget.commit(budget, reservation)
            :ok = Budget.release(budget, reservation)
            {:ok, %{state | counted: counted + tenths}}

          :release_then_commit ->
            :ok = Budget.release(budget, reservation)
            :ok = Budget.commit(budget, reservation)
            {:ok, state}

          # The owner ends without settling: the budget commits the reservation.
          :crash ->
            {:stop, :crashed, %{state | counted: counted + tenths}}
        end

      {:error, :amount} ->
        {:ok, state}
    end
  end
end

defmodule MPP.Client.BudgetLynxTest.Ledger do
  @moduledoc false
  # What the budget must have counted, kept from the calls it answered and the
  # `:DOWN` messages it handled, in tenths of a dollar: an account of the
  # reservations still open and the total spent that does not read the
  # server's state. `valid` stays true while every `reserve` answer matches
  # the $5 limit: granted when the amount fits what is left, refused with
  # `{:error, :amount}` when it does not.
  use Lynx.Recorder
  use Lynx.Collector

  @limit_tenths 50

  def init(_arg), do: %{spent: 0, open: [], valid: true}

  def collect({:call, {:reserve, requirement}, {:ok, reservation}, {owner, _tag}}, ledger) do
    fits = tenths(requirement) <= remaining(ledger)
    %{ledger | open: [{reservation, owner, tenths(requirement)} | ledger.open], valid: ledger.valid and fits}
  end

  def collect({:call, {:reserve, requirement}, {:error, :amount}, _from}, ledger) do
    %{ledger | valid: ledger.valid and tenths(requirement) > remaining(ledger)}
  end

  def collect({:call, {:reserve, _requirement}, _reply, _from}, ledger), do: %{ledger | valid: false}

  def collect({:call, {:settle, reservation, how}, :ok, _from}, ledger) do
    case take(ledger.open, reservation) do
      {nil, _open} -> ledger
      {cost, open} when how == :commit -> %{ledger | open: open, spent: ledger.spent + cost}
      {_cost, open} -> %{ledger | open: open}
    end
  end

  def collect({:info, {:DOWN, _monitor, :process, owner, _reason}, _sender}, ledger) do
    {spent, open} = commit_owned(ledger.open, owner)
    %{ledger | open: open, spent: ledger.spent + spent}
  end

  def collect(_event, ledger), do: ledger

  defp tenths(%{amount: amount, decimals: 0}), do: amount * 10
  defp tenths(%{amount: amount, decimals: 1}), do: amount

  defp remaining(ledger), do: @limit_tenths - ledger.spent - open_tenths(ledger.open)

  defp open_tenths([]), do: 0
  defp open_tenths([{_reservation, _owner, cost} | open]), do: cost + open_tenths(open)

  defp take([], _reservation), do: {nil, []}
  defp take([{reservation, _owner, cost} | open], reservation), do: {cost, open}

  defp take([entry | open], reservation) do
    {cost, open} = take(open, reservation)
    {cost, [entry | open]}
  end

  defp commit_owned([], _owner), do: {0, []}

  defp commit_owned([{_reservation, owner, cost} | open], owner) do
    {spent, open} = commit_owned(open, owner)
    {spent + cost, open}
  end

  defp commit_owned([entry | open], owner) do
    {spent, open} = commit_owned(open, owner)
    {spent, [entry | open]}
  end
end

defmodule MPP.Client.BudgetLynxTest do
  @moduledoc """
  Lynx laws for `MPP.Client.Budget.Server`, checked in compiled Lean
  (`trust: :native`). Run with `mix test.lynx`.

  Each law starts the real server with a `{"5", "USD"}` budget and runs two
  `Payer` clients against it through `MPP.Client.Budget.reserve/2`,
  `commit/2` and `release/2`. `lynx_check` follows every interleaving of the
  two payers and every choice they make. The invariants hold each time a
  server callback returns, and `ensures:` at the end of every run:

    * `within_limit?` - no overspend: spent >= 0, reserved >= 0 and
      spent + reserved <= limit.
    * `reserved_is_open?` - reserved is the sum of the open reservations.
    * `matches_ledger?` - spent and reserved are what the `Ledger` history
      derives from the calls answered and the `:DOWN` messages handled: only
      a first settlement moves a reservation, a commit or the owner's `:DOWN`
      moves it to spent. Every `reserve` answer was right against the $5
      limit, as the ledger counts it (granted only when it fits, refused with
      `{:error, :amount}` only when it does not), and the server's limit,
      in tenths, is still $5 after `rescale/2`.
    * `settled?` - once every payer ended nothing is reserved, and spent is
      what the payers committed or ended holding.

  The groups differ in how a payer ends: committing or releasing once; a
  duplicate settlement (commit twice, commit then release, release then
  commit); or ending without settling (`:crash`), which makes the server
  commit on the owner's `:DOWN`.

  ## Why native, not the kernel

  Lean's kernel cannot evaluate this server in Lynx 0.4.0:

    * every `reserve` calls `Integer.pow/2`, that is `Kernel.integer_pow/3`.
      Lean cannot show it terminates, and the only suffix Lynx takes for it,
      `partial_fixpoint`, is defined through `Lean.Order.fix`, which is
      `noncomputable`;
    * the `:DOWN` handler and `rescale/2` enumerate the open map, and Lynx's
      map enumeration (`Lynx.Term.mapEnumeration`) is `opaque`, computed only
      in compiled code.

  So the laws trust Lean's compiler as well as its kernel.

  ## Modeled boundaries

    * Bounds: two payers taking one turn each. A turn reserves $2 or $3
      (decimals 0) or $2.5 (decimals 1, which makes `rescale/2` raise the
      scale of the limit, the spent and reserved totals and every open
      reservation), and ends one of the ways its group lists. Two payers
      reach a scale increase with an open reservation ($2 + $2.5), the exact
      limit ($2.5 + $2.5) and a refusal ($3 + $3, $3 + $2.5).

    * The server starts from `Server.state!({"5", "USD"})`, evaluated by
      Elixir: `state!/1` and the asset-budget branch of `countable/2` are not
      verified, nor are the `{:read, _}` calls and their formatting.

    * Every `Enumerable` implementation but `List` and `Map` is cut off, as
      are the string and warning helpers only reached by unverified paths. A
      cutoff that is reached fails the proof, so the laws also show the
      server reaches none of them.
  """
  use ExUnit.Case, async: false
  use Lynx.Case

  alias MPP.Client.Budget.Server
  alias MPP.Client.BudgetLynxTest.Ledger
  alias MPP.Client.BudgetLynxTest.Payer
  alias MPP.Client.Spend.Units

  @moduletag :lynx
  @moduletag timeout: :infinity

  @budget Server.state!({"5", "USD"})

  # No overspend: nothing is negative, and spent plus reserved fits the limit.
  def within_limit?(%{spent: spent, reserved: reserved, limit: limit}) do
    spent >= 0 and reserved >= 0 and spent + reserved <= limit
  end

  # The reserved total is the sum of the server's open reservations, looked
  # up by the ledger's references: every one is open, and there are no others.
  def reserved_is_open?(%{reserved: reserved, open: open}, ledger) do
    map_size(open) == length(ledger.open) and found_sum(ledger.open, open) == {:ok, reserved}
  end

  defp found_sum([], _open), do: {:ok, 0}

  defp found_sum([{reservation, _owner, _tenths} | rest], open) do
    with {:ok, {cost, _monitor}} <- :maps.find(reservation, open),
         {:ok, sum} <- found_sum(rest, open),
         do: {:ok, cost + sum}
  end

  # The server's totals are the ledger's: only a first settlement or the
  # owner's `:DOWN` moves a reservation, a commit and a `:DOWN` to spent.
  def matches_ledger?(%{scale: scale} = state, ledger) do
    ledger.valid and tenths(state.limit, scale) == 50 and tenths(state.spent, scale) == ledger.spent and
      tenths(state.reserved, scale) == sum_open(ledger.open)
  end

  defp sum_open([]), do: 0
  defp sum_open([{_reservation, _owner, cost} | open]), do: cost + sum_open(open)

  defp tenths(value, 0), do: value * 10
  defp tenths(value, 1), do: value

  # Once every payer ended, nothing is reserved, and what is spent is what
  # the payers committed or ended holding.
  def settled?([%{state: %{scale: scale} = state}], payers) do
    state.reserved == 0 and map_size(state.open) == 0 and tenths(state.spent, scale) == counted(payers)
  end

  defp counted([]), do: 0
  defp counted([%{state: payer} | payers]), do: payer.counted + counted(payers)

  laws "budget commit and release" do
    cutoff_impls(Enumerable, except: [List, Map])
    cutoff(&Units.asset_key/2)
    cutoff(&String.pad_leading/3)
    cutoff(&String.split_at/2)
    cutoff(&String.trim_trailing/2)
    cutoff(&IO.warn/1)
    cutoff(&Kernel.inspect/1)
    cutoff(ArgumentError)
    termination_suffix(&Kernel.integer_pow/3, ~LEAN"partial_fixpoint")
    termination_suffix(&:lists.seq_loop/4, ~LEAN"partial_fixpoint")

    server_law(commit_and_release_settle_once,
      servers: [budget: {Server, @budget}],
      clients: [payers: {Payer, [:commit, :release]}],
      turns: 1,
      instances: 2,
      history: {Ledger, nil},
      invariants: [
        budget: within_limit?(state),
        budget: reserved_is_open?(state, history),
        budget: matches_ledger?(state, history)
      ],
      ensures: settled?(servers.budget, clients.payers),
      trust: :native,
      proof: ~LEAN"""
      lynx_check (depth := 16)
      """
    )
  end

  laws "budget duplicate settlement" do
    cutoff_impls(Enumerable, except: [List, Map])
    cutoff(&Units.asset_key/2)
    cutoff(&String.pad_leading/3)
    cutoff(&String.split_at/2)
    cutoff(&String.trim_trailing/2)
    cutoff(&IO.warn/1)
    cutoff(&Kernel.inspect/1)
    cutoff(ArgumentError)
    termination_suffix(&Kernel.integer_pow/3, ~LEAN"partial_fixpoint")
    termination_suffix(&:lists.seq_loop/4, ~LEAN"partial_fixpoint")

    server_law(duplicate_settlement_is_idempotent,
      servers: [budget: {Server, @budget}],
      clients: [payers: {Payer, [:commit_twice, :commit_then_release, :release_then_commit]}],
      turns: 1,
      instances: 2,
      history: {Ledger, nil},
      invariants: [
        budget: within_limit?(state),
        budget: reserved_is_open?(state, history),
        budget: matches_ledger?(state, history)
      ],
      ensures: settled?(servers.budget, clients.payers),
      trust: :native,
      proof: ~LEAN"""
      lynx_check (depth := 16)
      """
    )
  end

  laws "budget owner down commits" do
    cutoff_impls(Enumerable, except: [List, Map])
    cutoff(&Units.asset_key/2)
    cutoff(&String.pad_leading/3)
    cutoff(&String.split_at/2)
    cutoff(&String.trim_trailing/2)
    cutoff(&IO.warn/1)
    cutoff(&Kernel.inspect/1)
    cutoff(ArgumentError)
    termination_suffix(&Kernel.integer_pow/3, ~LEAN"partial_fixpoint")
    termination_suffix(&:lists.seq_loop/4, ~LEAN"partial_fixpoint")

    server_law(owner_down_commits,
      servers: [budget: {Server, @budget}],
      clients: [payers: {Payer, [:commit, :crash]}],
      turns: 1,
      instances: 2,
      history: {Ledger, nil},
      invariants: [
        budget: within_limit?(state),
        budget: reserved_is_open?(state, history),
        budget: matches_ledger?(state, history)
      ],
      ensures: settled?(servers.budget, clients.payers),
      trust: :native,
      proof: ~LEAN"""
      lynx_check (depth := 16)
      """
    )
  end
end
