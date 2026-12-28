defmodule MPP.Session.Actions do
  @moduledoc """
  Server-side session credential action handlers.

  Dispatches on `credential.payload.action` to `open`, `voucher`, `top_up`,
  and `close`. Each handler updates per-channel deposit / voucher /
  spend balances through `MPP.Session.Store`.

  `open` and `topUp` require funding verifiers, passed as the `:verify_open` /
  `:verify_top_up` options or the server-only `"verify_open"` /
  `"verify_top_up"` method-config keys. `open` calls `verify.(payload, opts)`
  and `topUp` calls `verify.(payload, channel, opts)`. Without a verifier the
  action is rejected.

  A verifier MUST confirm on-chain, at the finality the server requires, that
  the credential's transaction succeeded, that it targets the configured
  `escrow_contract` on the configured `chain_id`, and that it funds the
  credential's `channelId` with the configured payee and token. It returns
  the escrow's current channel state, or `{:error, %MPP.Errors{}}`:

      {:ok, %{
        deposit: non_neg_integer(),      # total escrowed deposit
        settled: non_neg_integer(),      # paid out of the escrow, at most deposit
        close_requested: boolean(),      # a close is pending on-chain
        finalized: boolean(),            # the channel is closed on-chain
        payer: String.t(),               # open only, optional
        authorized_signer: String.t(),   # open only, optional
        opening_commitment: <<_::256>>,  # EVM open only, from the confirmed receipt
        tx_hash: String.t()              # optional; this action's receipt txHash
      }}

  For an EVM open the verifier returns the opening commitment recorded for
  the channel signer, or an explicit zero bytes32 when the confirmed receipt
  records none. A distinct payer authorizing a cooperative close requires a
  current commitment read through the configured `rpc_url`.

  A reported `tx_hash` is copied onto that action's receipt only. It is not
  stored on the channel, so a later voucher does not inherit it. `verify_top_up`
  MUST confirm the transaction calldata is an escrow `topUp` for this
  `channelId` and `additionalDeposit`. Actions does not decode the calldata.

  `deposit`, `settled`, `close_requested`, and `finalized` are all required;
  a result missing any of them, or of any other shape, is a verification
  failure. A zero deposit is rejected as an unfunded channel;
  `close_requested` or `finalized` reject the action as a closed channel. The payload's `additionalDeposit` and any configured
  or suggested deposit are never trusted as the ceiling.

  Settled funds were already paid out of the escrow for earlier vouchers. At
  `open` the voucher's `cumulativeAmount` must lie between `settled` and
  `deposit`, the channel records `settled` as already spent, and only
  `cumulativeAmount - settled` counts toward the request. At `topUp` the
  deposit must increase, `settled` never decreases, and spent and cumulative
  are raised to it, so settled funds are never counted twice.

  At `open` a verified payer must match the configured payer, and a verified
  signer becomes the channel signer (a descriptor must agree with it).
  For both legacy and descriptor opens, a supplied credential source must
  identify the payer authenticated by the opening transaction signature.
  A delegated voucher signer never replaces that payer. A keychain signature
  requires a valid inline authorization or an active on-chain access key.
  If the lookup fails, a supplied source triggers a retryable 503 before
  funding. Without a source, the open proceeds without an attested payer.

  The voucher signer is fixed at `open` and stored on the channel. A zero
  signer address, from any source, means the payer signs. The signer is the
  descriptor's `authorizedSigner` once the descriptor hashes to `channelId`
  under the configured `escrow_contract` and `chain_id`; otherwise the
  verified signer, then the configured `:authorized_signer`, falling back to
  the payer. A descriptor's payee and
  token must match the configured recipient and token. A credential's
  top-level `authorizedSigner` must equal that signer. Vouchers and closes are
  verified against the stored signer only.

  The highest accepted voucher signature is kept on the channel as its
  settlement proof.

  Local open checks run before `verify_open` broadcasts. The channel must be
  absent, and the voucher's cumulative amount must cover the request. When a
  signer is already known (the configured key, or a bound descriptor's signer),
  the signature must recover to that signer even if the payer is still
  missing. A descriptor or credential signer that already disagrees with
  server configuration is rejected once payer, recipient, and token are known.
  A missing payer may still be supplied by the callback. The on-chain deposit
  is known only after `verify_open`, so a callback that broadcasts must reject
  a voucher above the decoded deposit before sending. Actions repeats that
  bound, and rejects an unsettled deposit below the request, only after the
  callback returns. When that callback names a different signer, the signature
  is checked again against it.

  Every `voucher` re-reads the escrow first through a required channel-state
  verifier, passed as the `:verify_channel_state` option or the server-only
  `"verify_channel_state"` method-config key. It is called as
  `verify.(channel, opts)` with the stored `MPP.Session.Channel` and returns the
  same `{:ok, %{deposit, settled, close_requested, finalized}}` /
  `{:error, %MPP.Errors{}}` shape as the funding verifiers, read live from the
  escrow (`getChannelState`) on every call. Without a verifier, on a read
  error, or on a malformed result the voucher is rejected. A pending close
  (`close_requested`) or a `finalized` channel rejects the voucher and records
  `close_requested` on the stored channel in the same atomic update, so later
  vouchers, top-ups and metered spends stop as well; the highest accepted
  voucher can still be settled through `close`. A zero deposit, or a deposit
  below the accepted cumulative amount, rejects the voucher. The on-chain
  `settled` amount is folded into the channel (it only moves up), and a voucher
  below it is rejected. `verify_channel_state/2` exposes the same check for
  transports that meter a stream: `MPP.Transports.WebSocket` calls it before
  each metered deduction, reusing a successful read for at most five seconds
  (`"channel_state_ttl_ms"` method-config key, capped at 5000) and never
  caching a failure. Methods that re-read the channel themselves before
  dispatching (`MPP.Methods.XRPL.Session`) pass `verify_channel_state:
  :already_verified`.

  `:voucher_state_max_age_ms` (method-config `"voucher_state_max_age_ms"`,
  default `0`) accepts a voucher within the stored deposit against channel state
  verified at most that many milliseconds ago, without waiting for a fresh read.
  A successful `open` or `topUp` counts as such a verification.
  Once that state is older than five seconds the voucher also starts a read in
  the background: a pending close it finds is recorded, so later vouchers are
  rejected, and a read that keeps failing lets the state age out, after which
  vouchers wait for the escrow again. A payer can withdraw only after the
  escrow's close grace period (900 seconds on Tempo), so keep the age well below
  it (mppx `voucherStateMaxAge`,
  `refs/mppx/src/tempo/session/server/Session.ts:792-803`).

  `"retain_vouchers" => true` in the method config keeps up to 16 superseded voucher
  signatures on an escrow-backed channel, so `MPP.Session.Settlement` can settle one
  that `spent` covers. By default only the highest voucher is kept.

  `"reusable_challenges" => true` in the method config lets one session challenge
  pay for later requests until it expires, each charged the route's own amount;
  see `MPP.Verifier`.

  `MPP.Session.Accounting` charges and credits channels outside a request,
  `MPP.Session.Settlement` settles open channels within their spend, and
  `MPP.Session.CloseSupervisor` answers on-chain close requests. Once credits are
  in use, a `settle_close` callback must capture `max(spent, settled)` of the
  channel it is given rather than the voucher's whole amount.

  `close` requires a settlement callback, passed as the `:settle_close` option
  or the server-only `"settle_close"` method-config key. Once the close voucher
  has been validated, `close` calls `settle.(payload, closing_channel, opts)`.
  The callback MUST submit the escrow close (or settle) for that voucher, wait
  for the transaction to succeed at the finality the server requires, and
  return `{:ok, %{tx_hash: "0x" <> 64 hex}}` or `{:error, %MPP.Errors{}}`. Only
  then is the channel marked closed. The hash is recorded on its proof and
  returned as the receipt `txHash`; the receipt reference stays the channel id.
  A `close` must also carry `closeSignature`, an EIP-712
  `CloseAuthorization(bytes32 channelId,uint96 cumulativeAmount)` signature
  under the voucher domain, recovering to the channel payer or its stored
  signer (see `MPP.Session.Voucher`). EVM close authorization is verified
  independently of a custom voucher signature verifier.
  Before the callback runs, the channel is reserved as closing: it accepts no
  vouchers, spends, top-ups or competing closes. `{:error, %MPP.Errors{}}`
  must mean the close definitively did not settle; it releases the reservation
  and the channel stays active. Any other result (or a raise) leaves the
  outcome unknown, so the close is rejected and the channel stays reserved
  for the operator to reconcile. Methods
  that redeem closed channels themselves (`MPP.Methods.XRPL.Session`) pass
  `settle_close: :caller`.
  """

  alias MPP.DID
  alias MPP.Errors
  alias MPP.Intents.Session
  alias MPP.Methods.Shared
  alias MPP.Methods.Tempo.AccountConfig
  alias MPP.Methods.Tempo.SessionPayer
  alias MPP.Receipt
  alias MPP.Session.Channel
  alias MPP.Session.ChannelErrors
  alias MPP.Session.Payload
  alias MPP.Session.Store
  alias MPP.Session.Voucher
  alias Onchain.Address

  require Logger

  @type opts :: keyword()

  # refs/mppx/src/tempo/session/server/Session.ts:790 `channelStateTtl` default
  @background_read_after_ms 5_000

  @doc "Parse a session payload and apply the matching channel-state handler."
  @spec dispatch(map(), opts()) :: {:ok, Receipt.t()} | {:error, Errors.t()}
  def dispatch(payload, opts \\ []) when is_list(opts) do
    case Payload.parse(payload) do
      {:ok, parsed} -> handle(parsed, opts)
      {:error, reason} -> {:error, payload_error(reason)}
    end
  end

  @doc "Dispatch a session credential payload using fields on the session intent."
  @spec verify(map(), Session.t()) :: {:ok, Receipt.t()} | {:error, Errors.t()}
  def verify(payload, %Session{} = session) when is_map(payload) do
    dispatch(payload, opts_from_session(session))
  end

  @doc "Return the channel payer authenticated at open for this session receipt, if available."
  @spec verified_payer(Session.t(), Receipt.t()) :: String.t() | nil
  def verified_payer(%Session{} = session, %Receipt{
        reference: id,
        extensions: %{"intent" => "session", "channelId" => id} = extensions
      }) do
    opts = opts_from_session(session)

    with true <- is_function(opts[:verify_open], 2),
         true <- extensions["challengeId"] == opts[:challenge_id],
         {:ok, %Channel{channel_id: ^id} = channel} <- Store.get(store(opts), id),
         :ok <- verify_binding(channel, opts) do
      attested_payer(channel)
    else
      _ -> nil
    end
  end

  def verified_payer(%Session{}, %Receipt{}), do: nil

  @doc "Return the effective minimum voucher delta for a session intent."
  @spec minimum_voucher_delta(Session.t()) :: non_neg_integer()
  def minimum_voucher_delta(%Session{} = session) do
    session |> opts_from_session() |> min_voucher_delta()
  end

  @doc "Apply a parsed session payload to the channel store."
  @spec handle(Payload.t(), opts()) :: {:ok, Receipt.t()} | {:error, Errors.t()}
  def handle(%Payload{action: :open} = payload, opts), do: handle_open(payload, opts)
  def handle(%Payload{action: :top_up} = payload, opts), do: handle_top_up(payload, opts)
  def handle(%Payload{action: :voucher} = payload, opts), do: handle_voucher(payload, opts)
  def handle(%Payload{action: :close} = payload, opts), do: handle_close(payload, opts)

  defp handle_open(payload, opts) do
    with :ok <- ensure_channel_absent(payload, opts),
         :ok <- ensure_voucher_covers_request(payload, opts),
         :ok <- verify_source(Keyword.get(opts, :payer) || (payload.descriptor && payload.descriptor.payer), opts),
         :ok <- precheck_local_open(payload, opts),
         {:ok, sender} <- opening_sender(payload, opts),
         {:ok, verified} <- verify_open(payload, opts),
         :ok <- ensure_open_within_escrow(payload, verified),
         :ok <-
           ensure_covers_request(
             payload.cumulative_amount - verified.settled,
             verified.deposit - verified.settled,
             request_amount(opts)
           ),
         {:ok, identity_opts} <- apply_verified_identity(opts, verified),
         {:ok, identity} <- require_open_identity(payload, identity_opts),
         :ok <- verify_source(identity.payer, opts),
         :ok <- reverify_open_signature(payload, identity, opts) do
      update_channel(payload, put_tx_hash(opts, verified), fn
        :not_found ->
          with {:ok, channel} <- open_channel(payload, identity, verified, opts) do
            {:ok, remember_payer(channel, sender)}
          end

        %Channel{status: :closed} ->
          {:error, Errors.new(:channel_closed, "channel is closed")}

        %Channel{} ->
          {:error, Errors.new(:invalid_payload, "channel already exists")}
      end)
    end
  end

  defp opening_sender(payload, opts) do
    with {:ok, sender} <- SessionPayer.recover(payload.transaction, opts) do
      cond do
        is_nil(opts[:credential_source]) ->
          {:ok, sender}

        is_nil(sender) ->
          {:error, Errors.new(:credential_mismatch, "credential source is not authenticated by the opening transaction")}

        true ->
          with :ok <- verify_source(sender, opts), do: {:ok, sender}
      end
    end
  end

  # Channels opened without an authenticated sender cannot attest a payer.
  defp remember_payer(channel, sender) do
    if Address.equal?(sender, channel.payer),
      do: %{channel | verified_payer: channel.payer},
      else: channel
  end

  # A stored attestation that names another account attests nobody.
  defp attested_payer(%Channel{payer: payer, verified_payer: payer}), do: payer
  defp attested_payer(_channel), do: nil

  defp handle_top_up(payload, opts) do
    with {:ok, current} <- fetch_live_channel(payload, opts),
         :ok <- require_positive_top_up(payload),
         {:ok, verified} <- verify_top_up(payload, current, opts) do
      update_channel(payload, put_tx_hash(opts, verified), fn
        :not_found ->
          {:error, Errors.new(:channel_not_found, "channel not found")}

        %Channel{status: :closed} ->
          {:error, Errors.new(:channel_closed, "channel is closed")}

        %Channel{} = channel ->
          channel
          |> record_verified(now_ms(), opts)
          |> Channel.apply_verified_deposit(verified.deposit, verified.settled)
      end)
    end
  end

  defp fetch_live_channel(payload, opts), do: fetch_live_channel_id(payload.channel_id, opts)

  defp fetch_live_channel_id(channel_id, opts, allow_close_requested \\ false) do
    case Store.get(store(opts), channel_id) do
      {:ok, %Channel{status: :closed}} ->
        {:error, Errors.new(:channel_closed, "channel is closed")}

      {:ok, %Channel{closing: true}} ->
        {:error, store_error(:channel_closing)}

      {:ok, %Channel{close_requested: true}} when not allow_close_requested ->
        {:error, store_error(:channel_close_requested)}

      {:ok, %Channel{} = channel} ->
        bound_channel(channel, opts)

      :not_found ->
        {:error, Errors.new(:channel_not_found, "channel not found")}

      {:error, reason} ->
        {:error, store_error(reason)}
    end
  end

  defp bound_channel(channel, opts) do
    with :ok <- verify_binding(channel, opts), do: {:ok, channel}
  end

  defp verify_binding(channel, opts) do
    chain = Keyword.get(opts, :chain_id)
    escrow = Keyword.get(opts, :escrow_contract)

    cond do
      channel.chain_id != chain ->
        {:error, Errors.new(:credential_mismatch, "session chain does not match channel")}

      # A store can be shared by routes with different terms
      # (refs/mppx/src/tempo/session/server/CredentialVerification.ts:1194-1211).
      not same_party?(channel.recipient, opts[:recipient]) ->
        {:error, Errors.new(:credential_mismatch, "session recipient does not match channel")}

      not same_party?(channel.token, opts[:token]) ->
        {:error, Errors.new(:credential_mismatch, "session currency does not match channel")}

      xrpl_channel?(channel, escrow, chain, opts) ->
        :ok

      not Address.equal?(channel.escrow, escrow) or is_nil(chain) ->
        {:error, Errors.new(:credential_mismatch, "session escrow does not match channel")}

      true ->
        verify_source(channel.payer, opts)
    end
  end

  # A route may leave the recipient to the open descriptor; it then has none to compare.
  # XRPL channels hold classic addresses and `"XRP"`, which are not EVM addresses.
  defp same_party?(_stored, nil), do: true
  defp same_party?(stored, configured), do: stored == configured or Address.equal?(stored, configured)

  defp xrpl_channel?(%Channel{token: "XRP", escrow: nil}, nil, nil, opts), do: opts[:method_name] == "xrpl"
  defp xrpl_channel?(_channel, _escrow, _chain, _opts), do: false

  defp verify_source(payer, opts) do
    case Keyword.get(opts, :credential_source) do
      nil ->
        :ok

      source ->
        chain_id = Keyword.get(opts, :chain_id)

        with {:ok, %{chain_id: ^chain_id, address: address}} <- DID.parse_evm_did(source),
             true <- is_nil(payer) or Address.equal?(payer, address) do
          :ok
        else
          _ -> {:error, Errors.new(:credential_mismatch, "credential source does not match channel payer and chain")}
        end
    end
  end

  defp require_positive_top_up(%Payload{additional_deposit: amount}) when is_integer(amount) and amount > 0, do: :ok
  defp require_positive_top_up(_payload), do: {:error, store_error({:invalid_amount, :additional_deposit})}

  # The claimed additionalDeposit is never trusted: the deposit ceiling only
  # moves to the escrow total the configured verifier confirms on-chain.
  # The callback MUST confirm the calldata is an escrow `topUp` for this
  # channelId and additionalDeposit. Actions does not decode the transaction.
  defp verify_top_up(payload, channel, opts) do
    case Keyword.get(opts, :verify_top_up) do
      fun when is_function(fun, 3) ->
        payload |> fun.(channel, opts) |> escrow_state("topUp", payload.channel_id)

      _ ->
        {:error,
         Errors.new(
           :verification_failed,
           "topUp requires a configured funding verifier (verify_top_up) that confirms the escrow deposit on-chain"
         )}
    end
  end

  # The escrow is re-read before every voucher (mppx `handleVoucherCredential`
  # `forceRefresh`, mpp-rs `session_method/voucher.rs`): a pending close, a
  # finalized or withdrawn channel, or a failed read rejects the voucher.
  defp handle_voucher(payload, opts) do
    with :ok <- maybe_refresh_channel_state(payload, opts) do
      with_channel_signer(payload, opts, &accept_voucher/3)
    end
  end

  defp maybe_refresh_channel_state(payload, opts) do
    if opts[:verify_channel_state] == :already_verified or accept_stored_state?(payload, opts) do
      :ok
    else
      with {:ok, _channel} <- refresh_channel_state(payload.channel_id, opts), do: :ok
    end
  end

  # refs/mppx/src/tempo/session/server/CredentialVerification.ts:830-848
  # `canUseStoredChannelState`. The store update that accepts the voucher checks
  # the deposit and any recorded close again.
  defp accept_stored_state?(payload, opts) do
    max_age = voucher_state_max_age(opts)

    with true <- max_age > 0,
         true <- is_function(opts[:verify_channel_state], 2),
         {:ok, %Channel{onchain_verified_at: verified_at} = channel} when is_integer(verified_at) <-
           fetch_live_channel(payload, opts),
         age = now_ms() - verified_at,
         true <- age <= max_age and payload.cumulative_amount <= channel.deposit do
      if age > @background_read_after_ms, do: refresh_in_background(channel.channel_id, opts)
      true
    else
      _ -> false
    end
  end

  # refs/mppx/src/tempo/session/server/CredentialVerification.ts:1468
  # `recordOnChainReadInBackground`
  defp refresh_in_background(channel_id, opts) do
    {:ok, _pid} =
      Task.start(fn ->
        with {:error, %Errors{detail: detail}} <- refresh_channel_state(channel_id, opts) do
          Logger.warning("MPP.Session.Actions: background channel-state read rejected channel #{channel_id}: #{detail}")
        end
      end)

    :ok
  end

  defp voucher_state_max_age(opts) do
    case Keyword.get(opts, :voucher_state_max_age_ms) do
      max_age when is_integer(max_age) and max_age > 0 -> max_age
      _disabled -> 0
    end
  end

  defp now_ms, do: System.system_time(:millisecond)

  @doc """
  Re-read a stored channel's live on-chain state through the configured
  `verify_channel_state` callback and fold it into the store.

  Returns the refreshed channel, or an error when the channel is unknown,
  closed, closing, has a pending on-chain close, is finalized or unfunded on
  chain, or the read fails. A detected close is recorded on the channel
  (`close_requested`) in the same atomic store update, so later vouchers and
  metered spends are rejected without another read.
  """
  @spec verify_channel_state(String.t(), Session.t()) :: {:ok, Channel.t()} | {:error, Errors.t()}
  def verify_channel_state(channel_id, %Session{} = session) when is_binary(channel_id) do
    case Channel.normalize_id(channel_id) do
      {:ok, id} -> refresh_channel_state(id, opts_from_session(session))
      {:error, _reason} -> {:error, Errors.new(:invalid_payload, "invalid session channelId")}
    end
  end

  defp refresh_channel_state(channel_id, opts) do
    with {:ok, current} <- fetch_live_channel_id(channel_id, opts),
         read_at = now_ms(),
         {:ok, state} <- read_channel_state(current, opts),
         {:ok, channel} <- store_update_id(channel_id, opts, &apply_verified_state(&1, state, read_at, opts)) do
      if channel.close_requested,
        do: {:error, channel_state_error(state)},
        else: {:ok, channel}
    end
  end

  @doc false
  @spec read_channel_state(Channel.t(), opts()) :: {:ok, map()} | {:error, Errors.t()}
  def read_channel_state(channel, opts) do
    case Keyword.get(opts, :verify_channel_state) do
      fun when is_function(fun, 2) ->
        channel |> fun.(opts) |> live_state(channel.channel_id)

      _ ->
        {:error,
         Errors.new(
           :verification_failed,
           "session requires a configured channel-state verifier (verify_channel_state) that reads the escrow on-chain"
         )}
    end
  end

  # Same result shape as the funding verifiers; every key is required.
  defp live_state({:ok, %{deposit: _, settled: _, close_requested: _, finalized: _} = state} = result, channel_id) do
    if well_formed_escrow?(state), do: {:ok, state}, else: channel_state_failure(result, channel_id)
  end

  defp live_state({:error, %Errors{}} = error, _channel_id), do: error
  defp live_state(other, channel_id), do: channel_state_failure(other, channel_id)

  defp channel_state_failure(result, channel_id),
    do: internal_failure("verify_channel_state returned an unrecognized result", channel_id, result)

  defp apply_verified_state(current, state, read_at, opts) do
    with {:ok, %Channel{close_requested: false} = channel} <- apply_channel_state(current, state),
         do: {:ok, record_verified(channel, read_at, opts)}
  end

  defp record_verified(channel, at, opts) do
    if voucher_state_max_age(opts) > 0,
      do: %{channel | onchain_verified_at: max(at, channel.onchain_verified_at || at)},
      else: channel
  end

  defp apply_channel_state(:not_found, _state), do: {:error, Errors.new(:channel_not_found, "channel not found")}

  defp apply_channel_state(%Channel{status: :active, closing: false, close_requested: false} = channel, state)
       when state.finalized or state.close_requested, do: {:ok, Channel.mark_close_requested(channel)}

  defp apply_channel_state(%Channel{}, %{deposit: 0}),
    do: {:error, Errors.new(:channel_not_found, "channel not funded on-chain")}

  defp apply_channel_state(%Channel{} = channel, state),
    do: Channel.apply_onchain_state(channel, state.deposit, state.settled)

  defp channel_state_error(%{finalized: true}), do: Errors.new(:channel_closed, "channel is finalized on-chain")
  defp channel_state_error(_state), do: store_error(:channel_close_requested)

  # A close finalizes the channel only after the escrow settled it on-chain:
  # the configured `settle_close` callback submits the close and returns the
  # mined transaction hash. Methods that redeem closed channels themselves
  # (XRPL `redeem/2`) pass `settle_close: :caller`.
  defp handle_close(payload, opts) do
    case Keyword.get(opts, :settle_close) do
      :caller ->
        with {:ok, closed} <- update_authorized_close(payload, opts, &close_channel/3) do
          {:ok, receipt(closed, Keyword.put(opts, :action, :close))}
        end

      fun when is_function(fun, 3) ->
        settle_and_close(payload, fun, opts)

      _ ->
        {:error,
         Errors.new(
           :verification_failed,
           "close requires a configured settlement callback (settle_close) that closes the channel on-chain"
         )}
    end
  end

  # The channel is reserved (`closing`) atomically before settlement, so no
  # voucher, spend, top-up or competing close can move it while the escrow
  # close is in flight (mpp-rs `mark_pending_close`, mppx CredentialVerification).
  defp settle_and_close(payload, settle, opts) do
    with {:ok, reserved} <- update_authorized_close(payload, opts, &reserve_close/3),
         {:ok, closing} <- reserved |> Channel.clear_closing() |> close_channel(payload, opts),
         {:ok, tx_hash} <- settle_reserved(payload, settle.(payload, closing, opts), opts) do
      finalize_close(payload, tx_hash, opts)
    else
      {:error, {:invalid_transition, _status, _to} = reason} -> {:error, store_error(reason)}
      {:error, {:invalid_amount, _field} = reason} -> {:error, store_error(reason)}
      other -> other
    end
  end

  defp update_authorized_close(payload, opts, apply_close) do
    with {:ok, channel} <- fetch_live_channel_id(payload.channel_id, opts, true),
         :ok <- verify_channel_signer(channel, payload, opts),
         :ok <- verify_close_authorization(channel, payload, channel_signer(channel, opts), opts) do
      store_update(payload, opts, &apply_authorized_close(&1, channel, payload, opts, apply_close))
    end
  end

  defp apply_authorized_close(%Channel{status: :closed}, _expected, _payload, _opts, _apply_close) do
    {:error, Errors.new(:channel_closed, "channel is closed")}
  end

  defp apply_authorized_close(%Channel{} = current, expected, payload, opts, apply_close) do
    if close_authorities(current) == close_authorities(expected) do
      apply_close.(current, payload, opts)
    else
      {:error, Errors.new(:credential_mismatch, "channel authorities changed")}
    end
  end

  defp apply_authorized_close(:not_found, _expected, _payload, _opts, _apply_close) do
    {:error, Errors.new(:channel_not_found, "channel not found")}
  end

  defp close_authorities(channel),
    do: {channel.payer, channel.authorized_signer, channel.opening_commitment, channel.chain_id, channel.escrow}

  defp reserve_close(channel, payload, opts) do
    with {:ok, _closed} <- channel |> Channel.clear_closing() |> close_channel(payload, opts) do
      Channel.mark_closing(channel)
    end
  end

  # Only a definitive `{:error, %MPP.Errors{}}` releases the reservation. Any
  # other result leaves the close outcome unknown, so the channel stays pending
  # close (no further spending) until the operator reconciles it.
  defp settle_reserved(payload, {:error, %Errors{}} = failed, opts) do
    _released =
      Store.update(store(opts), payload.channel_id, fn
        %Channel{closing: true} = channel -> {:ok, Channel.clear_closing(channel)}
        %Channel{} = channel -> {:ok, channel}
        :not_found -> {:error, :channel_not_found}
      end)

    failed
  end

  defp settle_reserved(payload, {:ok, %{tx_hash: "0x" <> hex}}, _opts) when byte_size(hex) == 64 do
    if MPP.Hex.hex_string?(hex),
      do: {:ok, "0x" <> String.downcase(hex)},
      else: unknown_settlement(payload, {:ok, %{tx_hash: "0x" <> hex}})
  end

  defp settle_reserved(payload, result, _opts), do: unknown_settlement(payload, result)

  defp unknown_settlement(payload, result) do
    internal_failure(
      "settle_close returned an unrecognized result; channel left pending close",
      payload.channel_id,
      result
    )
  end

  defp finalize_close(payload, tx_hash, opts) do
    update_channel(payload, opts, fn
      %Channel{status: :active, closing: true} = channel ->
        with {:ok, closed} <- channel |> Channel.clear_closing() |> close_channel(payload, opts) do
          {:ok, put_close_tx_hash(closed, tx_hash)}
        end

      # MPP.Session.CloseSupervisor saw this close on-chain before the callback returned.
      %Channel{status: :closed} = closed ->
        {:ok, put_close_tx_hash(closed, tx_hash)}

      _other ->
        {:error, Errors.new(:verification_failed, "channel is no longer pending close")}
    end)
  end

  defp put_close_tx_hash(%Channel{proof: proof} = channel, tx_hash) when is_map(proof),
    do: %{channel | proof: Map.put(proof, :tx_hash, tx_hash)}

  defp put_close_tx_hash(channel, _tx_hash), do: channel

  # Voucher and close signatures are checked against the signer recorded on
  # the channel at open, never against a signer named by the credential. The
  # check runs inside the atomic update so it sees the same channel it mutates.
  defp with_channel_signer(payload, opts, apply_fun) do
    update_channel(payload, opts, fn
      :not_found ->
        {:error, Errors.new(:channel_not_found, "channel not found")}

      %Channel{status: :closed} ->
        {:error, Errors.new(:channel_closed, "channel is closed")}

      %Channel{} = channel ->
        with :ok <- verify_channel_signer(channel, payload, opts) do
          apply_fun.(channel, payload, opts)
        end
    end)
  end

  defp verify_channel_signer(channel, payload, opts) do
    signer = channel_signer(channel, opts)

    with :ok <- ensure_same_descriptor(payload, signer, opts),
         :ok <- allow_voucher_signature(channel) do
      maybe_verify_signature(payload, signer, Keyword.put(opts, :opening_commitment, channel.opening_commitment))
    end
  end

  defp verify_close_authorization(%Channel{token: "XRP", escrow: nil}, _payload, _signer, _opts), do: :ok

  defp verify_close_authorization(_channel, %Payload{close_signature: nil}, _signer, _opts),
    do: {:error, Errors.new(:invalid_signature, "close requires a close authorization signature (closeSignature)")}

  defp verify_close_authorization(channel, %Payload{} = payload, signer, opts) do
    with {:ok, authorization} <-
           Voucher.new(
             channel_id: payload.channel_id,
             cumulative_amount: payload.cumulative_amount,
             signature: payload.close_signature
           ),
         {:ok, recovered} <- Voucher.recover_close_authorizer(authorization, channel.escrow, channel.chain_id) do
      cond do
        Address.equal?(recovered, signer) -> allow_voucher_signature(channel)
        Address.equal?(recovered, channel.payer) -> verify_payer_commitment(channel.payer, opts)
        true -> invalid_close_signature()
      end
    else
      {:error, _reason} -> invalid_close_signature()
    end
  end

  defp verify_payer_commitment(payer, opts) do
    case AccountConfig.get_config_commitment(payer, Keyword.put(opts, :block, "latest")) do
      {:ok, <<0::256>>} -> :ok
      {:ok, _configured} -> invalid_close_signature()
      {:error, _reason} -> {:error, Errors.new(:verification_failed, "could not verify payer account commitment")}
    end
  end

  defp invalid_close_signature, do: {:error, Errors.new(:invalid_signature, "invalid close authorization signature")}

  defp channel_signer(%Channel{authorized_signer: signer, payer: payer}, _opts) when is_binary(signer),
    do: resolve_signer(signer, payer)

  defp channel_signer(%Channel{payer: payer}, opts), do: resolve_signer(Keyword.get(opts, :authorized_signer), payer)

  defp ensure_same_descriptor(%Payload{descriptor: nil}, _signer, _opts), do: :ok

  defp ensure_same_descriptor(%Payload{descriptor: descriptor} = payload, signer, opts) do
    with :ok <- ensure_descriptor_binds_channel(payload, opts) do
      if same_address?(descriptor_signer(descriptor), signer) do
        :ok
      else
        {:error, Errors.new(:signer_mismatch, "descriptor signer does not match the channel")}
      end
    end
  end

  # Already-settled funds were paid from accepted vouchers, so they start as
  # spent rather than as spendable balance.
  defp open_channel(payload, identity, verified, opts) do
    with {:ok, channel} <-
           Channel.new(
             channel_id: payload.channel_id,
             chain_id: Keyword.get(opts, :chain_id),
             escrow: Keyword.get(opts, :escrow_contract),
             opening_commitment: Map.get(verified, :opening_commitment),
             payer: identity.payer,
             recipient: identity.recipient,
             token: identity.token,
             authorized_signer: identity.authorized_signer,
             deposit: verified.deposit,
             settled: verified.settled,
             spent: verified.settled,
             cumulative_amount: payload.cumulative_amount,
             proof: settlement_proof(payload, opts)
           ),
         :ok <- verify_binding(channel, opts),
         :ok <- allow_voucher_signature(channel),
         {:ok, channel} <- Channel.activate(channel) do
      now = now_ms()
      maybe_spend(record_verified(%{channel | created_at: now}, now, opts), request_amount(opts))
    end
  end

  defp allow_voucher_signature(%Channel{token: "XRP", escrow: nil}), do: :ok
  defp allow_voucher_signature(%Channel{opening_commitment: <<0::256>>}), do: :ok

  defp allow_voucher_signature(%Channel{opening_commitment: nil}),
    do: {:error, Errors.new(:verification_failed, "channel opening commitment is required")}

  defp allow_voucher_signature(_channel),
    do: {:error, Errors.new(:invalid_signature, "opening commitment does not authorize a primitive voucher signature")}

  defp accept_voucher(channel, payload, opts) do
    delta = payload.cumulative_amount - channel.cumulative_amount
    min_delta = min_voucher_delta(opts)

    cond do
      payload.cumulative_amount < channel.settled ->
        {:error, Errors.new(:verification_failed, "voucher cumulativeAmount is below on-chain settled amount")}

      payload.cumulative_amount == channel.cumulative_amount ->
        {:error, Errors.new(:delta_too_small, "voucher must increase the accepted cumulative amount")}

      payload.cumulative_amount < channel.cumulative_amount ->
        {:error, Errors.new(:invalid_payload, "voucher cumulativeAmount is not monotonic")}

      delta < min_delta ->
        {:error, Errors.new(:delta_too_small, "voucher delta #{delta} below minimum #{min_delta}")}

      true ->
        proof = settlement_proof(payload, opts)
        retain = [retain_superseded: opts[:retain_vouchers]]

        with {:ok, channel} <- Channel.apply_voucher(channel, payload.cumulative_amount, proof, retain) do
          maybe_spend(channel, request_amount(opts))
        end
    end
  end

  defp close_channel(channel, payload, opts) do
    proof = settlement_proof(payload, opts)

    # `< settled` is checked before `< spent`, and the below-spent detail
    # carries no amount, so a rejected close does not report the channel's
    # spent value (refs/mpp-rs src/protocol/methods/tempo/session_method/close.rs
    # validate_close_amount). A close at exactly `settled` passes the settled
    # bound and still faces the spent bound.
    cond do
      payload.cumulative_amount < channel.settled ->
        {:error, Errors.new(:verification_failed, "close voucher amount is below settled")}

      payload.cumulative_amount < channel.spent ->
        {:error, Errors.new(:verification_failed, "close voucher amount is below spent")}

      payload.cumulative_amount > channel.deposit ->
        {:error, Errors.new(:amount_exceeds_deposit, "close voucher amount exceeds deposit")}

      payload.cumulative_amount > channel.cumulative_amount ->
        with {:ok, channel} <- Channel.apply_voucher(channel, payload.cumulative_amount, proof) do
          Channel.close(channel)
        end

      true ->
        Channel.close(channel)
    end
  end

  # The highest accepted voucher signature is retained so the channel can be
  # settled on-chain. XRPL claims also carry the ledger PublicKey.
  defp settlement_proof(%Payload{signature: signature, cumulative_amount: amount}, opts)
       when is_binary(signature) and signature != "" do
    case Keyword.get(opts, :proof) do
      %{public_key: key} when is_binary(key) and key != "" ->
        Channel.new_proof(amount, signature, key)

      _ ->
        Channel.new_proof(amount, signature, nil)
    end
  end

  defp settlement_proof(_payload, _opts), do: nil

  defp maybe_spend(channel, 0), do: {:ok, channel}
  defp maybe_spend(channel, amount), do: Channel.apply_spend(channel, amount)

  defp update_channel(%Payload{} = payload, opts, fun) do
    opts = Keyword.put(opts, :action, payload.action)

    with {:ok, channel} <- store_update(payload, opts, fun), do: {:ok, receipt(channel, opts)}
  end

  defp store_update(%Payload{} = payload, opts, fun), do: store_update_id(payload.channel_id, opts, fun)

  defp store_update_id(channel_id, opts, fun) do
    update = fn
      %Channel{} = channel -> apply_channel_update(channel, opts, fun)
      :not_found -> normalize_update(fun.(:not_found))
    end

    case Store.update(store(opts), channel_id, update) do
      {:ok, channel} -> {:ok, channel}
      {:error, reason} -> {:error, reason |> store_error() |> put_funding_link(reason, channel_id, opts)}
    end
  end

  defp apply_channel_update(channel, opts, fun) do
    if opts[:action] == :open do
      normalize_update(fun.(channel))
    else
      with :ok <- verify_binding(channel, opts), do: normalize_update(fun.(channel))
    end
  end

  defp put_funding_link(error, :insufficient_balance, channel_id, opts) do
    case Store.get(store(opts), channel_id) do
      {:ok, channel} -> ChannelErrors.put_funding_link(error, channel)
      _unreadable -> error
    end
  end

  defp put_funding_link(error, _reason, _channel_id, _opts), do: error

  defp store_error(%Errors{} = error), do: error

  defp store_error(reason) when reason in [:channel_closing, :channel_close_requested], do: ChannelErrors.closing(reason)

  defp store_error(:deposit_below_cumulative),
    do: Errors.new(:insufficient_balance, "on-chain deposit is below the accepted cumulative amount")

  defp store_error(:insufficient_balance), do: Errors.new(:insufficient_balance, "insufficient channel balance")
  defp store_error(:amount_exceeds_deposit), do: Errors.new(:amount_exceeds_deposit, "amount exceeds channel deposit")

  defp store_error(:deposit_not_increased),
    do: Errors.new(:verification_failed, "channel deposit did not increase after topUp")

  defp store_error({:invalid_transition, status, _to}) do
    Errors.new(:invalid_payload, "invalid channel transition from #{status}")
  end

  defp store_error({:invalid_amount, field}), do: Errors.new(:invalid_payload, "invalid #{field}")
  defp store_error(_reason), do: Shared.internal_payment_error()

  defp normalize_update({:ok, %Channel{}} = ok), do: ok
  defp normalize_update({:error, _reason} = error), do: error
  defp normalize_update(other), do: {:error, {:invalid_update_result, other}}

  defp ensure_channel_absent(payload, opts) do
    case Store.get(store(opts), payload.channel_id) do
      :not_found -> :ok
      {:ok, %Channel{status: :closed}} -> {:error, Errors.new(:channel_closed, "channel is closed")}
      {:ok, %Channel{}} -> {:error, Errors.new(:invalid_payload, "channel already exists")}
      {:error, reason} -> {:error, store_error(reason)}
    end
  end

  # The channel ceiling is the escrow deposit the configured verifier confirms
  # on-chain; no configured or suggested deposit is trusted in its place.
  defp verify_open(payload, opts) do
    case Keyword.get(opts, :verify_open) do
      fun when is_function(fun, 2) ->
        payload |> fun.(opts) |> escrow_state("open", payload.channel_id)

      _ ->
        {:error,
         Errors.new(
           :verification_failed,
           "open requires a configured funding verifier (verify_open) that confirms the escrow deposit on-chain"
         )}
    end
  end

  # Normalizes a funding verifier result into the confirmed escrow state,
  # rejecting unfunded, closing, and finalized channels.
  # Every state key is required: an omitted flag must not read as "open".
  defp escrow_state(
         {:ok, %{deposit: _, settled: _, close_requested: _, finalized: _} = state} = result,
         action,
         channel_id
       ) do
    if well_formed_escrow?(state), do: escrow_status(state), else: escrow_failure(result, action, channel_id)
  end

  defp escrow_state({:error, %Errors{} = error}, _action, _channel_id), do: {:error, error}
  defp escrow_state(other, action, channel_id), do: escrow_failure(other, action, channel_id)

  defp escrow_failure(result, action, channel_id),
    do: internal_failure("#{action} funding verifier returned an unrecognized result", channel_id, result)

  # Operator callback results stay server-side: the client gets the fixed
  # internal-payment-error detail, the log gets the term.
  defp internal_failure(message, channel_id, result) do
    Logger.error("MPP.Session.Actions: #{message} (channel_id: #{channel_id}): #{inspect(result)}")
    {:error, Shared.internal_payment_error()}
  end

  defp well_formed_escrow?(%{deposit: deposit, settled: settled} = state) do
    is_integer(deposit) and is_integer(settled) and settled >= 0 and settled <= deposit and
      is_boolean(state.close_requested) and
      is_boolean(state.finalized)
  end

  defp escrow_status(%{finalized: true}), do: {:error, Errors.new(:channel_closed, "channel is finalized on-chain")}

  defp escrow_status(%{close_requested: true}),
    do: {:error, Errors.new(:channel_closed, "channel has a pending close request")}

  defp escrow_status(%{deposit: 0}), do: {:error, Errors.new(:channel_not_found, "channel not funded on-chain")}
  defp escrow_status(state), do: {:ok, state}

  defp ensure_open_within_escrow(payload, %{deposit: deposit, settled: settled}) do
    cond do
      payload.cumulative_amount > deposit ->
        {:error, Errors.new(:amount_exceeds_deposit, "voucher amount exceeds open deposit")}

      payload.cumulative_amount < settled ->
        {:error, Errors.new(:verification_failed, "voucher cumulativeAmount is below on-chain settled amount")}

      true ->
        :ok
    end
  end

  defp apply_verified_identity(opts, verified) do
    with {:ok, opts} <- put_verified(opts, :payer, Map.get(verified, :payer)) do
      {:ok, Keyword.put(opts, :verified_signer, Map.get(verified, :authorized_signer))}
    end
  end

  defp put_verified(opts, _key, nil), do: {:ok, opts}

  defp put_verified(opts, key, value) do
    case Keyword.get(opts, key) do
      nil ->
        {:ok, Keyword.put(opts, key, value)}

      configured ->
        if same_address?(configured, value) do
          {:ok, Keyword.put(opts, key, value)}
        else
          {:error, Errors.new(:invalid_payload, "verified channel #{key} does not match server configuration")}
        end
    end
  end

  # Server configuration is authoritative for recipient and token. A
  # descriptor is only honored once it hashes to the channelId under the
  # server's escrow and chain, and it must agree with configured identity.
  defp fetch_open_identity(%Payload{descriptor: nil} = payload, opts) do
    payer = Keyword.get(opts, :payer)

    signer =
      resolve_signer(Keyword.get(opts, :verified_signer), payer) ||
        resolve_signer(Keyword.get(opts, :authorized_signer), payer) || payer

    build_open_identity(payload, payer, Keyword.get(opts, :recipient), Keyword.get(opts, :token), signer)
  end

  defp fetch_open_identity(%Payload{descriptor: descriptor} = payload, opts) do
    with :ok <- ensure_descriptor_binds_channel(payload, opts),
         {:ok, payer} <- configured_or_descriptor(opts, :payer, descriptor.payer),
         {:ok, recipient} <- configured_or_descriptor(opts, :recipient, descriptor.payee),
         {:ok, token} <- configured_or_descriptor(opts, :token, descriptor.token),
         :ok <- ensure_verified_signer(opts, payer, descriptor_signer(descriptor)) do
      build_open_identity(payload, payer, recipient, token, descriptor_signer(descriptor))
    end
  end

  defp ensure_verified_signer(opts, payer, signer) do
    case resolve_signer(Keyword.get(opts, :verified_signer), payer) do
      nil ->
        :ok

      verified ->
        if same_address?(verified, signer),
          do: :ok,
          else: {:error, Errors.new(:signer_mismatch, "descriptor signer does not match the verified channel")}
    end
  end

  defp build_open_identity(payload, payer, recipient, token, signer) do
    cond do
      not (is_binary(payer) and is_binary(recipient) and is_binary(token)) ->
        {:error, :identity_incomplete}

      is_binary(payload.authorized_signer) and
          not same_address?(resolve_signer(payload.authorized_signer, payer), signer) ->
        {:error, Errors.new(:signer_mismatch, "authorizedSigner does not match the channel signer")}

      true ->
        {:ok, %{payer: payer, recipient: recipient, token: token, authorized_signer: signer}}
    end
  end

  defp configured_or_descriptor(opts, key, descriptor_value) do
    case Keyword.get(opts, key) do
      nil ->
        {:ok, descriptor_value}

      configured ->
        if same_address?(configured, descriptor_value) do
          {:ok, configured}
        else
          {:error, Errors.new(:invalid_payload, "channel descriptor #{key} does not match server configuration")}
        end
    end
  end

  defp ensure_descriptor_binds_channel(%Payload{descriptor: descriptor, channel_id: channel_id}, opts) do
    params =
      Map.merge(descriptor, %{
        escrow_contract: Keyword.get(opts, :escrow_contract),
        chain_id: Keyword.get(opts, :chain_id)
      })

    case Channel.compute_id(params) do
      {:ok, ^channel_id} ->
        :ok

      {:ok, _other} ->
        {:error, Errors.new(:invalid_payload, "channel descriptor does not match channelId")}

      {:error, _reason} ->
        {:error,
         Errors.new(
           :invalid_payload,
           "channel descriptor cannot be verified: escrow_contract and chain_id must be configured"
         )}
    end
  end

  # TIP-1034: a zero authorizedSigner delegates signing to the payer, whether it
  # comes from a descriptor, the funding verifier, or server configuration.
  defp descriptor_signer(%{authorized_signer: signer, payer: payer}), do: resolve_signer(signer, payer)

  defp resolve_signer(nil, _payer), do: nil

  defp resolve_signer(signer, payer) do
    if Address.zero?(signer), do: payer, else: signer
  end

  defp same_address?(a, b) when is_binary(a) and is_binary(b), do: a == b or Address.equal?(a, b)
  defp same_address?(_a, _b), do: false

  # A missing payer can still arrive from verify_open. Definitive local
  # identity failures, and a signature that does not recover to a signer
  # already known locally, are rejected before that callback broadcasts.
  defp precheck_local_open(payload, opts) do
    case fetch_open_identity(payload, opts) do
      {:ok, identity} ->
        maybe_verify_signature(payload, identity.authorized_signer, opts)

      {:error, :identity_incomplete} ->
        case local_open_signer(payload, opts) do
          signer when is_binary(signer) -> maybe_verify_signature(payload, signer, opts)
          _signer -> :ok
        end

      {:error, %Errors{}} = error ->
        error
    end
  end

  # The signer `fetch_open_identity/2` would use once the payer arrives.
  # `verified_signer` is not known until after `verify_open`.
  defp local_open_signer(%Payload{descriptor: nil}, opts) do
    resolve_signer(Keyword.get(opts, :authorized_signer), Keyword.get(opts, :payer))
  end

  defp local_open_signer(%Payload{descriptor: descriptor}, _opts), do: descriptor_signer(descriptor)

  defp require_open_identity(payload, opts) do
    case fetch_open_identity(payload, opts) do
      {:error, :identity_incomplete} ->
        {:error, Errors.new(:invalid_payload, "payer, recipient, and token required to open a channel")}

      other ->
        other
    end
  end

  # Checked once against the local signer. Run again only when the escrow names another.
  defp reverify_open_signature(payload, identity, opts) do
    case fetch_open_identity(payload, opts) do
      {:ok, local} ->
        if same_address?(local.authorized_signer, identity.authorized_signer) do
          :ok
        else
          maybe_verify_signature(payload, identity.authorized_signer, opts)
        end

      _other ->
        maybe_verify_signature(payload, identity.authorized_signer, opts)
    end
  end

  defp ensure_voucher_covers_request(%Payload{cumulative_amount: cumulative}, opts) do
    request = request_amount(opts)

    if request > 0 and cumulative < request do
      {:error, Errors.new(:verification_failed, "voucher amount is less than request amount")}
    else
      :ok
    end
  end

  defp ensure_covers_request(_cumulative, _deposit, 0), do: :ok

  defp ensure_covers_request(cumulative, deposit, request_amount) do
    cond do
      deposit < request_amount ->
        {:error, Errors.new(:verification_failed, "open deposit is less than request amount")}

      cumulative < request_amount ->
        {:error, Errors.new(:verification_failed, "voucher amount is less than request amount")}

      true ->
        :ok
    end
  end

  # Custom verifiers receive the channel's resolved signer as :authorized_signer.
  defp maybe_verify_signature(payload, signer, opts) do
    case Keyword.get(opts, :verify_signature, :default) do
      :already_verified -> :ok
      fun when is_function(fun, 2) -> fun.(payload, Keyword.put(opts, :authorized_signer, signer))
      :default -> verify_presented_signature(payload, signer, opts)
    end
  end

  defp verify_presented_signature(%Payload{signature: nil}, _signer, _opts), do: :ok

  defp verify_presented_signature(%Payload{} = payload, signer, opts) do
    escrow = Keyword.get(opts, :escrow_contract)
    chain_id = Keyword.get(opts, :chain_id)

    # Fail closed: a presented signature must be verifiable. Missing EIP-712
    # domain config (escrow_contract / chain_id / authorized_signer) is a
    # caller configuration error, never a reason to skip verification.
    if is_nil(escrow) or is_nil(chain_id) or is_nil(signer) do
      {:error,
       Errors.new(
         :invalid_signature,
         "voucher signature cannot be verified: escrow_contract, chain_id, and authorized_signer must all be configured"
       )}
    else
      verify_voucher_signature(payload, escrow, chain_id, signer)
    end
  end

  defp verify_voucher_signature(payload, escrow, chain_id, signer) do
    case Voucher.new(
           channel_id: payload.channel_id,
           cumulative_amount: payload.cumulative_amount,
           signature: payload.signature
         ) do
      {:ok, voucher} ->
        case Voucher.verify_signature(voucher, escrow, chain_id, signer) do
          :ok ->
            :ok

          {:error, :signature_mismatch} ->
            {:error, Errors.new(:invalid_signature, "invalid voucher signature")}

          {:error, :invalid_expected_signer} ->
            {:error, Errors.new(:signer_mismatch, "recovered signer is not authorized")}

          {:error, _reason} ->
            {:error, Errors.new(:invalid_signature, "invalid voucher signature")}
        end

      {:error, _reason} ->
        {:error, Errors.new(:invalid_signature, "invalid voucher signature")}
    end
  end

  # Wire fields follow mpp-rs `SessionReceipt::to_base_receipt` and mppx
  # `SessionReceipt`. `reference` stays the channel id; `txHash` is separate.
  defp receipt(%Channel{} = channel, opts) do
    Receipt.new(
      method: Keyword.get(opts, :method_name, "session"),
      reference: channel.channel_id,
      extensions:
        %{
          "action" => Channel.action_to_wire(Keyword.fetch!(opts, :action)),
          "intent" => "session",
          "channelId" => channel.channel_id,
          "acceptedCumulative" => Integer.to_string(channel.cumulative_amount),
          "spent" => Integer.to_string(channel.spent),
          "units" => channel.units
        }
        |> maybe_put_extension("challengeId", optional_binary(Keyword.get(opts, :challenge_id)))
        |> maybe_put_extension("txHash", receipt_tx_hash(channel, opts))
    )
  end

  defp receipt_tx_hash(%Channel{proof: %{tx_hash: hash}}, _opts) when is_binary(hash) and hash != "", do: hash
  defp receipt_tx_hash(_channel, opts), do: optional_binary(Keyword.get(opts, :tx_hash))

  defp put_tx_hash(opts, %{tx_hash: hash}) when is_binary(hash) and hash != "", do: Keyword.put(opts, :tx_hash, hash)
  defp put_tx_hash(opts, _verified), do: opts

  defp optional_binary(value) when is_binary(value) and value != "", do: value
  defp optional_binary(_value), do: nil

  defp maybe_put_extension(map, _key, nil), do: map
  defp maybe_put_extension(map, key, value), do: Map.put(map, key, value)

  defp opts_from_session(%Session{} = session) do
    details = session.method_details || %{}

    [
      store: Map.get(details, "session_store"),
      credential_source: Map.get(details, "credential_source"),
      rpc_url: Map.get(details, "rpc_url"),
      req_options: Map.get(details, "req_options") || [],
      payer: Map.get(details, "payer"),
      recipient: Map.get(details, "recipient", session.recipient),
      token: Map.get(details, "token", session.currency),
      escrow_contract: Map.get(details, "escrowContract") || Map.get(details, "escrow_contract"),
      chain_id: Map.get(details, "chainId") || Map.get(details, "chain_id"),
      authorized_signer: Map.get(details, "authorizedSigner") || Map.get(details, "authorized_signer"),
      min_voucher_delta: Map.get(details, "minVoucherDelta") || Map.get(details, "min_voucher_delta", 1),
      request_amount: Map.get(details, "request_amount", session.amount),
      method_name: Map.get(details, "method", "session"),
      challenge_id: optional_binary(Map.get(details, "challenge_id") || Map.get(details, "challengeId")),
      verify_open: Map.get(details, "verify_open"),
      verify_top_up: Map.get(details, "verify_top_up"),
      verify_channel_state: Map.get(details, "verify_channel_state"),
      voucher_state_max_age_ms: Map.get(details, "voucher_state_max_age_ms", 0),
      retain_vouchers: Map.get(details, "retain_vouchers", false),
      settle_close: Map.get(details, "settle_close")
    ]
  end

  # Every entry point resolves its store here, so a caller of `dispatch/2` or
  # `handle/2` that passes no `:store` meets the same multi-instance check.
  defp store(opts) do
    case Keyword.get(opts, :store) do
      nil -> Store.for_method(nil, Keyword.get(opts, :method_name) || "session")
      store -> store
    end
  end

  defp min_voucher_delta(opts) do
    case parse_amount(Keyword.get(opts, :min_voucher_delta, 1)) do
      {:ok, delta} -> delta
      :error -> 1
    end
  end

  defp request_amount(opts) do
    case parse_amount(Keyword.get(opts, :request_amount, 0)) do
      {:ok, amount} -> amount
      :error -> 0
    end
  end

  defp parse_amount(nil), do: :error
  defp parse_amount(amount) when is_integer(amount) and amount >= 0, do: {:ok, amount}

  defp parse_amount(amount) when is_binary(amount) do
    if Regex.match?(~r/\A[0-9]+\z/, amount), do: {:ok, String.to_integer(amount)}, else: :error
  end

  defp parse_amount(_amount), do: :error

  defp payload_error(:invalid_action), do: Errors.new(:invalid_payload, "invalid session credential action")
  defp payload_error(:invalid_payload), do: Errors.new(:invalid_payload, "invalid session credential payload")

  defp payload_error(:invalid_transaction_type),
    do: Errors.new(:invalid_payload, "invalid session credential transaction type")

  defp payload_error(:invalid_descriptor), do: Errors.new(:invalid_payload, "invalid session credential descriptor")

  defp payload_error(:invalid_settlement_route),
    do: Errors.new(:invalid_payload, "invalid session credential settlementRoute")

  defp payload_error({:invalid_channel_id, _value}),
    do: Errors.new(:invalid_payload, "invalid session credential channelId")

  defp payload_error({:invalid_hex, field}), do: Errors.new(:invalid_payload, "invalid session credential #{field}")
  defp payload_error({:invalid_amount, field}), do: Errors.new(:invalid_payload, "invalid session credential #{field}")
  defp payload_error({:invalid_address, field}), do: Errors.new(:invalid_payload, "invalid session credential #{field}")
  defp payload_error({:invalid_hash, field}), do: Errors.new(:invalid_payload, "invalid session credential #{field}")
end
