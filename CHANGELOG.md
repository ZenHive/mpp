# Changelog

All notable changes to this project will be documented in this file.

Per-task history (acceptance criteria, scoring, decision notes) lives in `roadmap/tasks.toml` — query with `rmap show <id>` or read `roadmap/data.json`. This file is curated release notes only.

---

## [Unreleased]

### Added

- **Accepted-payment context (`MPP.PaymentSuccessContext`) across server transports** (mppx, mpp-rs). `MPP.Plug` and `MPP.X402.Plug` assign `conn.assigns.mpp_payment`, and 2-arity `MPP.Mcp`, `MPP.Transports.JsonRpc`, and `MPP.Transports.WebSocket` handlers receive `%MPP.PaymentSuccessContext{}` carrying the receipt, parsed credential, authoritative server-side public intent (never merged `method_config` secrets or client echoes), method module, realm, transport, verified `payer`, and (on x402) matched payment requirements and facilitator settlement response. Existing `conn.assigns.mpp_receipt`, `conn.assigns.mpp_payer`, `conn.assigns.x402_settlement`, and 1-arity transport handlers remain unchanged.
- **Opt-in session server accounting and close supervision** (mppx #1062 / #1063 / #1064 / #1070 / #1076). Adds `MPP.Session.Accounting` (idempotent `charge/4` and `credit/4` with zero-amount unit tracking), `MPP.Session.Settlement` (bounded settlement within cumulative spend and opt-in `"retain_vouchers"` proof history), `MPP.Session.CloseSupervisor` (`supervise_closes/2` with block-timestamp close grace and scheduled open-channel settlement), opt-in `"voucher_state_max_age_ms"` cached escrow-state acceptance across `open`/`topUp`/`voucher`, and opt-in `"reusable_challenges"` session verification in `MPP.Verifier` with stored-channel recipient/currency binding.
- **HTTP 402 Problem Details `hint` and `challengeId`** (mppx #1505, mpp-rs #872). `MPP.Errors` adds `put_hint/2` and `put_challenge_id/2` (serialized on 402 responses only), and `MPP.Plug` attaches a human-readable `hint` summarizing offered methods/amounts, recovery guidance, and the expected credential header (`Authorization` vs `Payment-Authorization`) plus the first advertised `challengeId`.
- **x402 facilitator `GET /supported`, `payTo` lookup, per-endpoint headers, and pre-offer check** (mppx #1318 / #1323 / #1534). `MPP.X402.Facilitator` adds `supported/1`, `pay_to/3`, and strict per-endpoint `:headers` (`:verify`, `:settle`, `:supported`, overriding shared `req_options[:auth]` when supplying `authorization`). `MPP.X402.Plug` performs a cached, 5-second fail-open `GET /supported` pre-offer check and withholds only `PAYMENT-REQUIRED` (preserving native `WWW-Authenticate` offers) when the facilitator explicitly omits `{scheme: "exact", x402Version: 2, network}`.

### Changed

- **Tempo charge settlement bound to computed transaction hash and hash challenge context** (mppx). `MPP.Methods.Tempo.Broadcast.send_sync/4` and `send_async/4` reject any RPC broadcast answer whose hash differs from the signed transaction's locally computed hash (preserving broadcast/sponsor records on the computed hash without claiming the mismatched hash), and direct `MPP.Methods.Tempo.verify/2` calls on `type="hash"` credentials now require non-empty `"challenge_id"` and `"realm"` alongside `"challenge_nonce" => true` before any RPC call.
- **Tempo on-chain receipt check on rejected unsponsored simulations** (mppx, mpp-rs). When pre-broadcast simulation rejects an unsponsored Tempo transaction credential and the dedup store holds no mark for its canonical hash, `MPP.Methods.Tempo` checks the on-chain receipt before reporting a retryable failure and answers `402 invalid-challenge` (without poisoning the hash dedup store) when already included, or settles directly from the fetched receipt on its own recorded broadcast.
- **`[:mpp, :receipt]` telemetry fires only for accepted payments.** On the HTTP Plug, MCP, JSON-RPC and WebSocket transports the event now follows the single-use replay claim instead of verification alone, so a verified credential that loses the claim, or whose dedup store fails, no longer emits it. `[:mpp, :verify, :ok]` is unchanged, and a direct `MPP.Verifier.verify/2` call still emits the receipt event on success.
- **`[:mpp, :receipt]` metadata carries the receipt's own fields**: `:extensions`, `:external_id`, `:subscription_id` and `:funding_currency`, each only when present. Session receipts expose `"action"`, `"acceptedCumulative"`, `"spent"`, `"units"` and `"txHash"` under `:extensions`. Non-string receipt fields, nested extension values and extension keys that name a proof, signature, payload, secret, token, credential or authorization are left out.
- **Client per-challenge decline reasons** (mppx #1584, mpp-rs #878). `MPP.Client.PaymentProvider` adds an optional `rejection_reason/2` callback, and `MPP.Client.SelectionPolicy`, `MPP.Client.Req`, and `MPP.Client.MCP` report sanitized, 512-codepoint-bounded per-challenge decline reasons (with `Available:` providers when no method matches). `MPP.Client.MCP.call/3` now returns `{:error, {:no_supported_challenge, message}}` instead of `{:error, :no_supported_challenge}` when no offered challenge is payable.
- **Stripe PaymentIntent analytics metadata** (mppx, mpp-rs #615/#617). `MPP.Methods.Stripe` now sends `machine_payment`, `mpp_sdk` (`mpp-elixir/<version>`), and `mpp_intent` (plus `mpp_challenge_id` when present), dropping `mpp_version`, `mpp_is_mpp`, and `mpp_server_id`.
- **Tempo sponsored partial-shortfall swaps** (mppx #1031, mpp-rs #566). `MPP.Methods.Tempo` accepts sponsored swap legs with `0 < amountOut <= amount` while still requiring the transfer leg to pay the full charge amount.
- **Tempo client gas token for MACH-funded charges** (mppx #1549 / #1551, mpp-rs #857 / #858). When no default fee token covers the estimated gas budget, `MPP.Client.Providers.Tempo` pays gas in the one with the largest balance instead of the first funded one. pathUSD is the fallback only when its own balance could not be read or nothing is funded; a pathUSD balance read as zero gives way to the first token whose balance could not be read.
- **Tempo client charge checks** (mppx #1035). `MPP.Client.Providers.Tempo` checks the chain pin before the currency allowlist, recipient allowlist and spending caps, so a challenge failing several of them reports `:chain_id_mismatch`. An integer `:max_atomic_amount`, or a `:max_amount` that converts to 2^256 base units or more, is `{:error, {:invalid_config, key}}`, as string `:max_atomic_amount` values already were. An unsponsored charge whose challenge expires while the payment is simulated and built returns `{:error, :payment_expired}`.
- **`MPP.Session.Channel` has a `verified_payer` field.** The payer authenticated at open is no longer stored as `:verified_payer` inside `proof`, so it is kept when a channel has no settlement proof or a custom store persists a fixed proof schema. Custom stores that map channel fields to columns need to persist the new field. `Channel.upgrade/1` moves the value for channels stored by 0.29.0 when it equals the channel's `payer`.

### Fixed

- `MPP.Client.Providers.Tempo` returns `{:error, {:invalid_config, key}}` instead of raising `ArgumentError` when the pre-signing simulation is given a `:nonce_key` or `:valid_before` that is not a non-negative integer.

### Upgrade notes

- **Rolling deploys from 0.28.x or earlier with a shared Tempo store.** Since 0.29.0 `MPP.Methods.Tempo.PaymentReplay` saves a settled charge's recovery record as a `{receipt, payer}` tuple where earlier releases saved the bare receipt. New nodes read both formats. A node still on an earlier release does not recognize the tuple, so a client that resends an already settled credential to it does not recover its receipt until that node is upgraded.

## [0.29.0] — 2026-12-19

### Breaking

- **EVM `type="hash"` presenter-identity binding is now on by default.** `MPP.Methods.EVM` enforces `"require_presenter_binding"` (`true` when omitted) on both ERC-20 and native ETH hash credentials, requiring a matching `did:pkh:eip155:<chain_id>:<address>` credential `source` and an EIP-712 `presenterSignature` (MPP domain v3 `{account, challengeId, realm}`) verified against the transfer sender (`Transfer.from` / `tx.from` & `receipt.from`) before RPC settlement or dedup store commit. Challenges offering `"hash"` advertise `"presenterBinding" => true` in `methodDetails`. Existing unbound hash callers and smart-contract / ERC-1271 wallets can opt out explicitly with `"require_presenter_binding" => false` in `method_config` (a supplied `presenterSignature` is still verified when opted out) or use `type="authorization"` / `type="permit2"`.

### Changed

- **Stripe charge idempotency and ambiguous-outcome hardening** (mppx #1493 / #1571, mpp-rs #869 / #890). `MPP.Methods.Stripe` disables Req auto-redirects (`redirect: false`) and decodes response JSON explicitly (`decode_body: false`) so HTTP `409`, case-insensitive `Idempotent-Replayed: true` headers on non-5xx responses, and Stripe JSON `idempotency_error` / `idempotency_key_in_use` responses map to `402 invalid-challenge`. Only definitive not-charged `card_error` / `invalid_request_error` responses and terminal non-charge `PaymentIntent` statuses (`canceled`, `requires_confirmation`, `requires_payment_method`) return `402 verification-failed` with fixed payer-safe details (never echoing raw `error.message` or `decline_code`, and excluding `metadata[...]` params from token-rejected mapping). Ambiguous outcomes (`processing`, `requires_capture`, unknown/non-string statuses, 3xx, unreadable/double-encoded bodies, `api_error`, `rate_limit_error`, `authentication_error`) map to `500 internal-payment-error`.
- **HTTP & MCP client payment-safety hardening** (mppx #1500, `b926fe9d`). `MPP.Client.Req` halts with `MPP.Client.PaymentOutcomeUnknownError` (keeping reserved spend committed) when any HTTP 402 response carrying a `Payment-Receipt` header — valid or malformed — answers a caller-attached or client-paid charge credential. Both `MPP.Client.Req` and `MPP.Client.MCP` recognize `https://paymentauth.org/problems/payment-expired` explicitly and latch a `resend_only` state after a client-sent credential receives `payment-expired`, resending only the exact prior credential unchanged when the exact same challenge is re-offered and halting without paying again otherwise.
- **WebSocket retry push-credential latch** (mpp-rs #873). `MPP.Client.Transport.WebSocket.Retry` tracks settled push credentials (`type="hash"` or `"zone"`) via `{:credential_sent, credential}` and latches `{:fatal, :payment_outcome_unknown}` if a replacement `:challenge` arrives before `:data` or `:need_voucher` progress.
- **Strict HTTP Payment header and receipt grammar** (mppx #1495 / #1566 / #1579, mpp-rs #845 / #855 / #874). `MPP.Headers`, `MPP.Headers.SchemeSplitter`, and `MPP.Receipt` enforce OWS-only trimming, `1*SP` scheme separators across `WWW-Authenticate`, `Authorization`, and `Payment-Receipt`, C0/DEL rejection (raw and escaped) in quoted strings, `1*LOWERALPHA` method validation in `MPP.Receipt.from_map/1`, and `challenge.request` validation in `format_challenge/1`, while keeping defensive stripping of stale `Payment` authorization entries and fail-closed duplicate-credential detection.
- **x402 Plug facilitator error sanitization** (mppx #1518). `MPP.X402.Plug` drops facilitator `invalidMessage` / `errorMessage` from client-visible 402 Problem Details and accepts `invalidReason` / `errorReason` only when non-empty, single-line (no `\r`/`\n`), and at most 128 bytes.
- **Session close `settled` bound and opaque `spent` detail** (mpp-rs #837). `MPP.Session.Actions` validates `cumulative_amount < channel.settled` before `< channel.spent` (preserving cooperative closes at `== settled`) and returns a fixed detail string omitting internal `channel.spent`.

## [0.28.1] — 2026-12-14

### Changed

- **Tempo default fee tokens lead with OUSD** (mppx #1491). `MPP.Methods.Tempo.FeePayerPolicy.default_allowed_fee_tokens/1` now returns `[OUSD, chain default currency, pathUSD]` (deduplicated) so hosted fee payers paying gas in OUSD are accepted by default, while explicit `fee_payer_allowed_fee_tokens` overrides continue unchanged. When `:fee_token` is unset, `MPP.Client.Providers.Tempo` pays gas in the charge currency when the payer balance covers `amount + 50_000` base units, otherwise falls back to the first default fee token whose balance covers `50_000` (keeping the charge currency if a balance read fails).
- **Hardened HTTP and MCP client payment retry handling** so initial payment-required responses on caller-attached credentials follow the reference client's final-response rules.

## [0.28.0] — 2026-12-11

### Added

- `MPP.Plug` accepts an optional `:resource_check` callback on credential retries.
  Return `:ok` to proceed, `:not_found` for 404, or `:gone` for 410. Both native
  and x402 payments halt for a missing resource without a challenge, replay
  mark or settlement (MPP core `req-core-101`).
- **Opt-in HTTPS-only mode: `require_https: true`** (mppx #1412, mpp-rs #784). Off by default, and set only as an option: this library reads no `MPP_REQUIRE_HTTPS` environment variable, an application that wants that switch passes `require_https: System.get_env("MPP_REQUIRE_HTTPS") in ["1", "true"]`. Rules are in the new `MPP.HTTPS`. Loopback hosts stay allowed: `localhost`, `127.0.0.0/8` and `::1`, not `localhost.`, `*.localhost` or `::ffff:127.0.0.1`.
  - **Server:** `MPP.Plug` and `MPP.Transports.JsonRpc.Plug` answer a request that did not arrive over HTTPS with `400` (`bad-request` problem, detail `Payment requires HTTPS`, no challenge) before a credential or an x402 payment is read. The first `X-Forwarded-Proto` value decides when the header is present; without it the request passes with an `https` scheme or a loopback host. Behind a TLS-terminating proxy, have it set `X-Forwarded-Proto`. `MPP.Mcp.call/3` and `MPP.Transports.JsonRpc.call/3` see no request; their host checks with `MPP.HTTPS.allows_request?/1`.
  - **Clients:** nothing is paid for a plain `http:` or `ws:` URL outside loopback, and the refusal comes before a challenge is selected, so no provider is asked for a credential. `MPP.Client.Req.attach/2` returns `{:error, %MPP.Client.Req.Error{reason: {:https_required, origin}}}` for such a 402 (also for a loopback URL when the request sets a proxy in `:connect_options` or inline `:finch` options); the unpaid first request is sent as before. `MPP.Client.MCP.new/1` takes the option together with `:url`, the endpoint its `send_fun` sends to (or `:local` for stdio and in-process transports), and `call/4` returns `{:error, {:https_required, origin}}`. For WebSockets, `MPP.Client.Transport.WebSocket.check_url/1` checks the socket URL, and `MPP.Client.Transport.WebSocket.Retry.new/1` with `require_https: true` and `:url` starts latched with `:https_required` for a refused URL, so `:pay_started` is fatal.
- **`:secret_key` accepts a list of keys for rotation** (mppx #1411, mpp-rs #783). Pass `[current | previous]` to `MPP.Plug`, `MPP.Mcp`, `MPP.Transports.JsonRpc`, `MPP.Transports.WebSocket` or `MPP.Verifier`: challenges are issued with the first key and accepted under any listed key, so a challenge issued before a rotation, including one already paid for, still verifies. Every listed key must be a binary of at least 32 bytes and the list must not be empty, or init raises `ArgumentError`. `MPP.Challenge.create/2`, `verify/2`, `verify_server_binding/3` and `validate_secret_key!/1` take the same shape; verification runs a constant-time comparison for every key and does not stop at the first match. A single binary key behaves as before.
- **Per-request body digest binding (`digest: true`)** across `MPP.Plug`, `MPP.Verifier`, `MPP.Mcp`, `MPP.Transports.JsonRpc`, and `MPP.X402`. Passing `digest: true` computes each challenge's SHA-256 digest from the incoming request body (via `MPP.BodyReader.fetch_digest/1`) instead of requiring a static digest; bodiless requests omit the digest.
- **`MPP.Challenge.same_payment?/2`** compares two challenges for economic payment equivalence across refreshes, supporting approve-then-refetch client flows.
- **Tempo late `type="hash"` grace window and lost-response recovery.** `MPP.Methods.Tempo` accepts `"credential_grace_ms"` (up to 5 minutes) to settle a hash credential whose transfer confirmed before challenge expiry, and `MPP.Plug` recovers settled Tempo charge receipts on matching retries.
- **Tempo zero-amount proofs from pre-authorized access keys** (`TIP-1165`) and **x402 Tempo `nonce-v1` recipient binding** plus facilitator resource handling.
- **Optional per-value TTL on `MPP.Tempo.Store.put/3`**, `livemode` in Stripe charge metadata and held SPT support in `MPP.Client.Providers.Stripe` (synced to Stripe API `2026-03-04.preview`).

### Changed

- **`MPP.BodyDigest.compute/1` emits RFC 9530 byte-sequence digests (`sha-256=:<base64>:`)** and `MPP.Verifier` compares digests normalized so challenges issued in either form verify across upgrades.
- **`MPP.Client.Req` skips paying requests with non-replayable bodies** (e.g. streams or enumerables) before creating a credential, and skips unpayable offers when selecting among multiple challenges. `MPP.Client.Spend` documents that gas costs are excluded from spending limits.
- **`MPP.Methods.Stripe` checks `Idempotent-Replayed` before inspecting PaymentIntent status**, and strictness for null credential fields, challenge/receipt headers, and Tempo validation rules now matches `mppx` and `mpp-rs`.
- **Hardened client paid-retry handling, session source/chain/escrow binding, Tempo configurable-account commitment verification, and Tempo charge memo and broadcast checks.**

## [0.27.0] — 2026-12-09

### Changed

- **A challenge may carry any non-empty UTF-8 intent without `|`** (mpp-rs #670, mppx `intent: z.string()`). `MPP.Headers.parse_challenge/1` and `parse_challenges/1` keep a challenge advertising a custom intent such as `"payment plan"` instead of dropping it; `format_challenge/1` escapes quotes and backslashes in it and still refuses CR or LF. A route still accepts only the intent it is configured for.
- **A caller-set `Accept-Payment` header chooses the challenge in `MPP.Client.Req`** (mpp-rs `client/flow.rs`, mppx `client/internal/Fetch.ts`). The header was sent but selection used only the `attach/2` config. It now ranks the offers and excludes those it matches only with `q=0`, in place of `:accept_payment` and an `:accept_payment` or `:server_order` `:selection`; a `:selection` function orders the offers the header left. An empty or malformed caller header is not paid: `{:error, %MPP.Client.Req.Error{reason: :invalid_accept_payment}}`, as mpp-rs refuses to pay (mppx falls back to the config). The header read is the one handed to the adapter after all request steps; a response step that changes it does not affect selection. When no such header is known, because a request step after the plugin's replaced the adapter, the 402 is not paid: `{:error, %MPP.Client.Req.Error{reason: :unrecorded_accept_payment}}`. An unparseable header refuses payment whichever side set it, and `attach/2` raises `ArgumentError` for `:accept_payment` entries that do not format to a header `MPP.AcceptPayment.parse/1` reads back (invalid tokens, over 16 KiB). `MPP.Client.MCP` is unchanged: it carries no caller HTTP headers.
- **`MPP.Client.Req` never pays an offer its own injected `Accept-Payment` header leaves out.** Under `selection: :server_order` or a `:selection` function, an offer that `:accept_payment` does not list, or lists with `q=0`, was still paid; it is now excluded before the selection orders the rest. Requests that send no `Accept-Payment` header select as before.
- **A `MPP.Client.SelectionPolicy` function selects only from the challenges it was given.** A challenge it returns that was not in its input (unsupported, or excluded by `Accept-Payment`) is dropped; it could be paid. Applies to `MPP.Client.Req` and `MPP.Client.MCP`.
- **Hosted Tempo fee-payer requests have their own Req options and never follow redirects** (mpp-rs #664). `MPP.Methods.Tempo` sends requests to `"fee_payer_url"` with the new method_config key `"fee_payer_req_options"` (a keyword list, validated at init); the chain RPC `"req_options"` no longer reach the fee payer, and fee-payer options never reach the RPC. Hosted fee-payer requests always post the fill request to `"fee_payer_url"`, never follow a redirect and are never retried, whatever these options or the application-wide `Req.default_options/1` say (`:url`, `:method`, `:params`, the body options, `:redirect` / `:follow_redirects`, `:retry` and `:http_errors` are ignored, and the configured URL's query string is sent unchanged; credentials reach the fee payer only from `"fee_payer_req_options"` `:auth` or the `"fee_payer_url"` userinfo, never from a default `:auth` or default URL), so a redirecting fee payer fails the payment with an internal payment error; an option, step or adapter that raises or exits, or a malformed fill response, also fails it and releases the transaction and its sponsor reservation. An operator who put fee-payer auth headers in `"req_options"` must move them to `"fee_payer_req_options"`.
- Development lockfile updates: `cowlib` 2.23.0, `finch` 0.25.0, `gun` 2.9.0, `varint` 1.7.0 and `yaml_elixir` 2.13.0 (a `mix_audit` dependency; fixes advisory EEF-CVE-2026-140436 in the dev/test toolchain). Version requirements in `mix.exs` are unchanged, so a consumer's resolution is not affected.

---

## [0.26.0] — 2026-11-27

### Changed

- **Tempo charges follow the charge draft's memo rules** (mpp-specs #403, mppx #1273). A `type="transaction"` payment may be a plain `transfer` or carry a memo that is not in attribution format; it was rejected. An attribution memo for another realm or challenge is rejected before anything is signed or sent, and a receipt in which any matching transfer carries one is not accepted, even beside a bound transfer. A `type="hash"` payment still needs this challenge's attribution memo.
- **A Tempo transaction that is already included is not settled a second way.** Before sending a `type="transaction"` credential, `MPP.Methods.Tempo` looks up the transaction hash: an included transaction is rejected as `invalid-challenge` ("Transaction hash already used"), and a failed lookup stops the payment before the send. A client that broadcast its own bound transaction pays with `type="hash"`. The server's own send whose outcome stayed open is recorded in the store under `mpp:charge:broadcast:<hash>` and a retry under the same challenge settles it, including a recorded hosted fee-payer fill; the same transaction presented for another challenge while that record exists is rejected as used, a definitive rejection of the send ends the record (if the store cannot remove it, the reservation stays held so the record never settles the transaction), an unreadable record is an internal error rather than a used hash, and a caller of `verify/2` without a `challenge_id` gets no such record; a node answer of "already known" for a transaction this server did not record settles only when the transfer carries this challenge's memo or the server co-signed it as fee payer. Each `type="transaction"` charge makes one more `eth_getTransactionReceipt` call.
- **`MPP.Client.Providers.Tempo` sends the memo a challenge sets.** `methodDetails.memo` (32 bytes, `0x` hex) is used as the transfer memo, on the machine-token route too; any other value is `{:error, :invalid_memo}`. Without it the provider sends the attribution memo as before. `MPP.Methods.Tempo` never sets `methodDetails.memo`.
- **A paid request that ends without a verdict is `MPP.Client.PaymentOutcomeUnknownError`** (mppx #1043). `MPP.Client.Req` returns `{:error, %MPP.Client.PaymentOutcomeUnknownError{}}` when the request that carried the credential is answered 5xx or fails without a response; it returned the 5xx response or the transport error, and Req's `:retry` could resend the credential. `:retry` is now off for that request. `MPP.Client.MCP.call/4` returns the same error when the send that carried the credential raises, exits, throws or returns something other than a plain response map; it raised or returned `:malformed_envelope`. The error carries the challenge, the credential, the transaction hash when the provider can derive it, and the response or the cause. Neither client pays again. mppx hands the caller the 5xx response and reports the error to `payment.failed` observers.

### Added

- **Client spending limits** (mppx #1355). `MPP.Client.Req.attach/2` and `MPP.Client.MCP.new/1` take `:max_payment`, `:budget` and `:tokens`. `:max_payment` is money (`{"0.50", "USD"}`) or per-asset limits in atomic units; a selected challenge above it is refused before the approval hook runs and before any provider creates a credential. `:budget` is a running `MPP.Client.Budget`, a process that reserves each payment before the provider is asked and commits it once a credential exists or releases it when none was created, so concurrent payments cannot overspend. Money limits and money budgets take currency and decimals from `:tokens` only, never from the challenge. A refused payment is `{:error, %MPP.Client.PaymentLimitExceededError{}}` with `:limit` and `:reason`. While a limit or budget is set, only `charge` challenges are paid, and `MPP.Client.Providers.Tempo` pays a `machineTokenEnabled` charge as a plain transfer of the charge currency instead of through the MACH route and refuses a Tempo charge that names no `chainId`; an expired challenge is refused as `:challenge_expired`. A provider that moved funds without producing a credential returns `{:error, %MPP.Client.PaymentOutcomeUnknownError{}}` and the budget keeps counting it. `MPP.Client.Spend` exposes the same checks for callers that drive a transport themselves.
- `MPP.Errors` problem type `:payment_outcome_unknown` (`https://paymentauth.org/problems/payment-outcome-unknown`).
- Optional callback `c:MPP.Client.PaymentProvider.transaction_hash/2` and `MPP.Client.MultiProvider.transaction_hash/2`. `MPP.Client.Providers.Tempo` implements it for push credentials and for sender-signed transactions that no fee payer has to co-sign.

---

## [0.25.0] — 2026-11-26

### Changed

- **Challenge headers follow the core grammar** (mppx #1341 / #1349, mpp-rs #737 / #752 / #755). `MPP.Headers.parse_challenge/1` requires a comma between auth-params and a token or quoted-string value; an unquoted value that is empty or holds a character outside the RFC 9110 token set is `:invalid_auth_params`. Repeated commas and whitespace around `=` are accepted.
- **Method identifiers are lowercase letters a-z only** (core draft `1*LOWERALPHA`). `MPP.Challenge.valid_method_name?/1`, challenge and credential parsing and `MPP.Plug.init/1` reject names with digits, `:`, `_` or `-`. All built-in methods already conform; a custom `MPP.Method` with such a name must be renamed.
- **Quoted-pairs are read literally.** A backslash-u sequence in a challenge header is the text after the backslash, as both reference SDKs read it. `format_challenge/1` no longer writes that escape into a parameter the challenge id binds: a realm or other bound value outside HTAB and printable ASCII raises, and `MPP.Plug.init/1` rejects such a realm at boot. `description` keeps the escape; receivers show the escape text.
- **The client does not pay a legacy-escaped challenge.** A parsed challenge whose bound parameters carried a backslash-u escape is flagged (`legacy_unicode_escape`). `MPP.Client.SelectionPolicy` never selects it and `MPP.Client.MultiProvider.pay/3` refuses it, both with `:legacy_unicode_escape` (the selection error applies when the offers the preferences leave are all of that kind); `MPP.Client.Req` reports it as an error telling the operator to upgrade the server.
- `format_challenge/1` raises for a method that is not lowercase letters a-z. `MPP.Plug.init/1` also rejects a `:digest` or string `:opaque` outside HTAB and printable ASCII. `MPP.Mcp.init/1` and the JSON-RPC and WebSocket transports carry challenges as JSON and accept any realm.
- A challenge flagged this way is not payable (`MPP.Challenge.payable?/1`), is refused by the built-in Stripe and Tempo providers when called directly, and is not passed on by `MPP.Mcp.payment_required_error/1` or the WebSocket challenge frame.
- **Unknown auth-params are ignored**, as the core draft requires; a repeated parameter is still `:duplicate_param`.
- An explicit `header="Authorization"` or `header=""` on a received challenge, or echoed in a credential, is `:invalid_header`; only an absent `header` selects the default. A parameter name that is not a token is `:invalid_auth_params`.
- `MPP.Plug.init/1` and the transport `init/1` functions raise when `:realm` or `:digest` is not a string or `:opaque` is neither a string nor a map. `MPP.Client.PaymentProvider.pay/3` and the x402 exact provider refuse a legacy-escaped challenge.
- **A request carries one Payment credential** (mppx #1273, mpp-rs #718). `MPP.Plug` counts `Payment` credentials across every `Authorization` and `Payment-Authorization` line, including comma-joined values, and answers more than one with `400 bad-request` and no challenge, before a native or an x402 payment is looked at. It used to read the first `Authorization` line only and answer a credential in both fields with a 402. More than 32 credential field values, or more than 128 KiB of values of at most 64 KiB each, is also a 400; a value over 64 KiB carries no credential.
- **A route `:digest` binds the request body.** `MPP.Plug` compares the body's SHA-256 with the digest of the credential's challenge and answers a mismatch, or a body it cannot get complete, with `invalid-challenge` (an x402 payment: `verification-failed`). The digest used to be compared with the echoed value only. The body is read once and kept in `conn.private.raw_body`, for a native credential after its challenge is known to be this server's and unused; an x402 payment on such a route gets its body the same way. `MPP.Transports.JsonRpc.Plug` raises for `:digest`. An app that runs `Plug.Parsers` before the payment plug on such a route must give it `body_reader: {MPP.BodyReader, :read_body, []}`, and nothing before the payment plug may read the body any other way: a body without `Content-Length` that was partly read cannot be told from a complete one. `Plug.Parsers` does not use a body reader for multipart bodies, so a route with a digest cannot take a multipart body through it.
- **`MPP.Verifier.verify/2` needs the request body for a challenge with a digest**: `request_body: {:ok, raw_body}`, or `:none` from a transport without one. Leaving the option out fails such a credential with `invalid-challenge`. The MCP, JSON-RPC and WebSocket transports pass `:none`.
- **`MPP.BodyDigest.compute/1` writes padded Base64**, as mppx and mpp-rs do, so a digest computed here now ends in `=`. `verify/2` accepts `sha-256=<base64>` and the RFC 9530 form `sha-256=:<base64>:`, each with or without padding. A route whose `:digest` comes from `compute/1` advertises the new text after the upgrade, so a challenge issued before it is answered with a fresh one.
- **A credential may be up to 64 KiB.** `MPP.Headers.parse_credential/1` bounds the whole field value at 64 KiB in place of the 16 KiB bound on its token, so a credential echoing a challenge `request` at the 16 KiB limit is accepted.
- **`MPP.Challenge.create/2` and `MPP.Verifier.verify/2` raise for a secret key shorter than 32 bytes**, as `MPP.Plug.init/1` already did. The message no longer names the `:secret_key` option.

### Added

- **Receipt deadline in `MPP.Client.Transport.WebSocket.Retry`** (mpp-rs #756). Sending a payment credential now returns `{:arm_receipt_deadline, ms}` in place of `:continue`; `:data` or `:need_voucher` disarms the deadline, a receipt that does not acknowledge the pending payment (`{:receipt, receipt, challenge}` or `:unacknowledged_receipt`) keeps the payment pending and arms the deadline once more, and `:receipt_timeout` while it is armed latches `:receipt_timeout`. A receipt no longer clears the in-flight flag of provider work that is still running, a receipt body that is not an object latches `:malformed_frame`, and `:server_error` clears the pending credential. `receipt_deadline_armed?/1` and `acknowledges_payment?/2` are new. The timer is the caller's.
- `MPP.BodyReader`: `read_body/2` for `Plug.Parsers` `:body_reader`, and `fetch/1`.
- `MPP.Headers.select_payment_credential/3`, `MPP.Challenge.validate_secret_key!/1`, `MPP.Challenge.compute_id/2` (the id algorithm without the key-length check, for published test vectors), and the `:request_body` option of `MPP.Verifier.verify/2`.
- A bare scheme followed by a comma (`Basic, Digest ...`) and a scheme name with other token characters now end the Payment offer in a multi-scheme header.
- A challenge parameter written with whitespace before its `=` no longer splits the offer in a multi-challenge header.
- `Accept-Payment` method tokens may start with a digit, `:`, `_` or `-`, so one such entry no longer discards the whole header.
- `MPP.Receipt.decode/1` rejects a non-string `method` or `reference` with `:invalid_field_type`.

---

## [0.24.0] — 2026-11-25

### Added

- **Issuance nonce.** Challenges issued by `MPP.Plug` and the MCP, JSON-RPC and WebSocket transports carry a fresh `_mpp_nonce` (16 random bytes, base64url) inside their `opaque` JSON object, so two challenges for the same route never share an id. This is the wire shape of mppx (#1273) and mpp-rs (#718); the HMAC input layout is unchanged. A route whose `:opaque` is not a JSON object is issued as configured, without a nonce. `MPP.Challenge.create/2` takes `nonce: true` for callers that issue challenges themselves.
- `MPP.Plug` option `:scope` binds a route's challenges to a name such as `"GET /premium"`, carried as `_mppx_scope` in `opaque` (mppx `scope`). A credential is accepted only where a challenge with the same scope is issued. With `:x402` the scope is part of the x402 route binding as well.
- `MPP.Plug` option `:challenge_nonce` (default `true`).

### Changed

- **Tempo `type="hash"` and `type="proof"` credentials need a challenge with an issuance nonce** and are otherwise answered with `invalid-challenge` (mppx `tempo/server/Charge.ts`). Affected are routes that set `challenge_nonce: false`, routes whose `:opaque` is not a JSON object, callers of `MPP.Verifier.verify/2` that build challenges with `MPP.Challenge.create/2` without `nonce: true`, and challenges issued by an earlier release that are redeemed after the upgrade.
- **`MPP.Methods.Tempo.verify/2` called directly** accepts those two credential types only with `"challenge_nonce" => true` in `method_details`. `MPP.Verifier` sets the key from the verified challenge; a direct caller sets it for challenges it issued with a nonce.
- A challenge's `opaque` is compared to the route's as JSON instead of byte for byte, ignoring the members reserved for issued challenges (`_mpp_nonce`, `_mppx_nonce`, `_mppx_identity`, `_mppx_expiry_grace`). Numbers are compared strictly (`1` is not `1.0`). An `opaque` that is not base64url JSON, or that repeats a member name, is compared as text.
- **Rolling upgrades:** an instance on an earlier release rejects a credential whose challenge carries `_mpp_nonce`, because it compares `opaque` byte for byte. Routes that take neither Tempo `hash` nor `proof` credentials can deploy this release with `challenge_nonce: false` while such instances still verify credentials, then remove the option. Routes that take those credential types have no mixed-version setting: switch all instances serving them together.
- **A replayed credential is answered with problem type `invalid-challenge`** instead of `verification-failed`, still as 402 with a fresh challenge (JSON-RPC and MCP: `-32043`), as the core spec, mppx (#1273) and mpp-rs (#718) do. This covers a credential the replay store has seen, a Tempo transaction or proof credential presented again, a Tempo hash credential presented again for the challenge its transfer was counted toward, an EVM transaction hash or Solana signature that was already used, an x402 payment whose authorization nonce was already presented, a USDC transaction or merchant order that was already claimed, and a Stripe `Idempotent-Replayed` response for a PaymentIntent that succeeded. Telemetry and logs that filter on the problem type see the new value.
- A Tempo hash credential whose transfer was counted toward another challenge keeps `verification-failed` (draft-tempo-charge-00, Accepted-Transfer Record), as do on-chain nonce conflicts ("Authorization already used", "Permit2 nonce already used"). A replayed Stripe response for a PaymentIntent that did not succeed is read by its status.
- **`MPP.Client.Req` and `MPP.Client.MCP` treat `invalid-challenge` as final** when it answers a request that carried a credential, whether the client sent it or the caller attached it (`Authorization: Payment`, `Payment-Authorization`, `PAYMENT-SIGNATURE`, or the MCP credential `_meta` entry), and return that response instead of paying the fresh challenge: the payment behind the credential may already be settled. `MPP.Client.Transport.HTTP` and `MPP.Client.Transport.MCP` gain `invalid_challenge?/1` and `credential?/1`; `MPP.Mcp` gains `invalid_challenge?/1`.
- `MPP.Plug.init/1` and `MPP.Verifier.verify/2` raise when the route's `:opaque` sets one of the reserved members.
- `MPP.JCS.canonicalize/1` writes control characters without a short escape as lowercase `\u00xx` (RFC 8785, ECMAScript `JSON.stringify`); it wrote the hex digits in uppercase.

### Fixed

- `MPP.Receipt.decode/1` rejects an explicit `null` or non-string `externalId`, and an explicit `null` `subscriptionId` or `fundingCurrency`, with `{:error, :invalid_field_type}` instead of reading the member as absent (mpp-rs #703, mppx `Receipt.Schema`).
- Tempo subscription key authorizations signed with secp256k1 are rejected when the signature's `s` is above half the curve order, as P-256 and WebAuthn ones already were. Tempo does not accept such a signature, so the subscription could never be charged (mppx #1345).

## [0.23.0] — 2026-11-16

### Changed

- **The in-node default stores are refused on a multi-instance runtime.**
  `MPP.Tempo.ConCacheStore`, `MPP.Session.ETSStore` and
  `MPP.Subscription.ETSStore` keep their state in one node's memory. When a
  route falls back to one of them and the runtime looks multi-instance, the
  request now raises `ArgumentError` naming the route, the option and the
  signal, instead of accepting the payment against state the other instances
  cannot see. The signals: the node is connected to other visible nodes
  (`Node.list/0`), or one of `AWS_LAMBDA_FUNCTION_NAME`, `DYNO`,
  `FLY_APP_NAME`, `K_SERVICE`, `RAILWAY_ENVIRONMENT`, `RENDER` is set. The
  check runs when a payment is verified, on the node serving it; challenges
  are still issued and `MPP.Plug.init/1` is unaffected. It covers every
  method's `method_config "store"`, the plug-level `:store` (non-Tempo
  methods and x402), `:session_store` and `method_config "subscription_store"`.
  **Upgrading:** on such a runtime, configure a shared backend, or name the
  in-node store explicitly (`store: MPP.Tempo.ConCacheStore`,
  `"store" => MPP.Tempo.ConCacheStore`, `session_store: MPP.Session.ETSStore`,
  `"subscription_store" => MPP.Subscription.ETSStore`) to accept state scoped
  to one instance. A route that takes payments through both the plug-level
  store and a method store (EVM, Solana, …) names both. A single node with
  none of the variables set behaves as before, and so does `store: false`.
  Matches mppx #1249.

### Added

- **MACH shortfalls link the Tempo Wallet onramp.** On Tempo mainnet, a
  payment that fails because the payer holds too little MACH carries the page
  where the missing MACH can be bought:
  - `MPP.Methods.Tempo.MachineToken.funding_url/3` builds the link (payer
    address, amount rounded up to cents); `nil` on any other chain.
  - `MPP.Errors` has a `funding_url` field, set with `put_funding_url/2` and
    serialized as the `fundingUrl` problem member; the link is also appended
    to `detail`. Only links `funding_url/3` writes are accepted, only on
    `verification-failed` and `session/insufficient-balance`.
  - The Tempo charge method answers a MACH-route transaction that fails its
    pre-broadcast simulation with `insufficient MACH balance (requested X
    MACH, available Y MACH)` and the link when the payer's MACH balance is
    below the charge. A transaction that was already used is still answered
    as used.
  - A MACH session channel that cannot cover a request carries the link in its
    `insufficient-balance` problem.
  - `MPP.Client.Providers.Tempo.pay/2` reads the MACH balance before signing a
    `machineTokenEnabled` charge and returns
    `{:error, {:insufficient_balance, %{reason: _, funding_url: _, shortfall: _}}}`
    when it is short.

  Matches mppx #1265 and mpp-rs #712 / #713 / #714. The amount is written with
  two decimals (`12.00`), as mpp-rs does; mppx drops trailing zeros (`12`).

## [0.22.3] — 2026-11-07

### Changed

- **Tempo charges recover from an ambiguous broadcast.** When the send of a
  signed transaction times out, loses its connection, gets an HTTP 5xx, or
  the node answers that it already holds the transaction (`already known`,
  `ExpiringNonceReplay`, `expiring nonce transaction already included`, JSON-RPC
  code 4), the receipt is polled within the new `"confirmation_timeout_ms"`
  (default 30 s, polled every `"receipt_poll_interval_ms"`, default 1 s), and
  never past the transaction's `validBefore`. A confirmed receipt settles the
  charge after the usual receipt checks. Matches mppx and mpp-rs.
- **A failed settlement no longer consumes the credential.** Resending the
  same transaction credential after an unresolved or failed broadcast resends
  the same signed transaction and settles it by its receipt; a settled one is
  still rejected as already used. A hosted fee-payer retry resends the exact
  transaction filled the first time instead of asking for a new fill.
- **An unresolved broadcast names the transaction.** The
  `internal_payment_error` detail (logged, never sent to the client) carries
  the transaction hash and `validBefore`, for the confirming and the
  `wait_for_confirmation: false` path.
- **Every Tempo RPC call in a broadcast is bounded.** The send and each
  receipt lookup run under a whole-call deadline inside
  `"confirmation_timeout_ms"`, and the send is never retried by the transport.
- **Sponsor budget follows the transaction across retries.** An attempted
  send leaves its reservation pending on the sent hash; a resend of a hosted
  fill takes that reservation over instead of reserving again; a terminal
  receipt releases every reservation for its hash. A hosted retry whose
  recorded fill is already included settles by that receipt without a new
  sponsorship check.
- **The settled hash of a sponsored transaction is claimed strictly.** A
  failure to record it fails the request instead of passing it.

## [0.22.2] — 2026-11-07

### Fixed

- **Sponsored Tempo transactions are simulated with the fee payer's
  signature.** Tempo nodes v1.18 and later bill the fee payer recovered from
  `feePayerSignature` in `eth_call` and the sender when it is absent, so a
  sender holding none of the sponsor's fee token was rejected before
  broadcast. A fee-sponsored transaction now runs two `eth_call`
  simulations, matching mppx and mpp-rs: the sender's transaction at its own
  gas limit with zero fees and no fee token before the sponsor signs, then
  the co-signed transaction with its fee token and `feePayerSignature`. A
  failure in the second that is only the node's gas-limit error is accepted;
  reverts and fee-balance errors still reject. Both simulations carry every
  signed envelope field (`nonceKey`, `validBefore`, `validAfter`,
  `keyAuthorization`) and the sender signature's `keyType` / `keyData` /
  `keyId` hints, so the node charges the gas a P-256, WebAuthn or access-key
  sender pays. The subscription sponsorship simulation also carries
  `feePayerSignature` and the signed envelope fields.

## [0.22.1] — 2026-11-04

### Breaking

- **`MPP.Client.Req` does not pay a redirected non-GET/HEAD request.** When
  Req followed a redirect for a request whose method is not GET or HEAD
  (301/302/303/307/308, same URL included), a 402 answer is refused with
  `:redirected_request` before any payment instead of being paid. GET and
  HEAD redirects are unchanged; cross-origin redirects are still refused with
  `:cross_origin_redirect`.
- **x402 route digests fail closed on unbindable bodies.** A route with a
  `:digest` checks an explicitly empty body (`content-length: 0`, or a cached
  empty `conn.private.raw_body` on a request that has a body) against the
  digest, and rejects a body that was not cached in `conn.private.raw_body`
  with `body_digest_unavailable`. Hosts with digest routes must cache the raw
  body (for example with a `Plug.Parsers` `:body_reader`). An HTTP/2 request
  without a cached body is rejected unless it carries `content-length: 0`,
  because the absence of a body cannot be established from its headers. The adapter body fallback that
  `Plug.Test` connections previously hit is gone.

### Changed

- Single-use marks (the shared credential replay mark; the transaction
  hash, signature and challenge marks of the Tempo, EVM, Solana, Stellar,
  XRPL and USDC methods; Tempo proofs and subscription activation) are kept
  until the challenge expires plus 30 seconds, also when the endpoint's
  `expires_in` is longer than the store TTL. `MPP.Tempo.ConCacheStore`
  extends such a mark beyond its global TTL (never shortens it); a custom
  `MPP.Tempo.Store` receives the TTL through the new optional
  `c:MPP.Tempo.Store.check_and_mark_ttl/3` and otherwise keeps its own
  `check_and_mark/2` behaviour. New `MPP.Tempo.Store.check_and_mark/4` and
  `MPP.Methods.USDC.Replay.with_claims/4`.

## [0.22.0] — 2026-11-03

### Breaking

- **WebSocket inbound frames are size-bounded.** `MPP.Transports.WebSocket`
  rejects an inbound frame larger than `:max_incoming_message_bytes`
  (default 64 KiB) before decoding it. `handle_frame/2` then returns a
  `:close` of `{1009, "payment message is too large"}`, and the host must
  close the socket with that code. `decode_frame` returns
  `{:error, :message_too_large}` for an oversized frame.
- **The paid retry never follows redirects.** `MPP.Client.Req` returns a 3xx
  response to the request that carries the payment credential to the caller,
  same-origin included, instead of following it; the legacy
  `:follow_redirects` option is cleared on that request as well.
- **x402 routes require a route binding by default.** `MPP.Plug`'s `:x402`
  `:route_binding` defaults to `:required`: on a scoped route (one with
  `:digest` or `:opaque`) a payment without the route's `extensions.mppx`
  binding is rejected with `route_binding_required`. `:resource` keeps the
  previous resource-URL match. Every x402 challenge carries an
  `extensions.mppx` binding derived from the method, the route digest and
  the opaque value; the route `:digest` / `:opaque` now scope x402 payments,
  and nested and top-level values must agree (`ArgumentError` at init).
- **Internal payment errors render a fixed client detail.**
  `:internal_payment_error` problems carry "An internal payment error
  occurred." on every transport (HTTP problem details, MCP / JSON-RPC
  errors, WebSocket frames); the original detail is logged server-side.
  Several internal-failure paths (store errors, unexpected facilitator
  responses) now answer 500 instead of 402. Raw x402 facilitator errors are
  normalized to a 500 internal error.
- **Tempo fee sponsorship requires 15 seconds of remaining validity.** A
  sponsored transaction is co-signed and broadcast only when its
  `valid_before` leaves at least 15 seconds, re-checked with a fresh clock
  before co-signing and again right before send.
  `max_validity_window_seconds` must be at least 15, and `MPP.Plug` refuses
  at init a sponsored pull charge endpoint whose `expires_in` is under 15
  (the endpoint TTL, not a method-config `"expires_in"` override).
  `MPP.Client.Providers.Tempo` returns `:sponsored_challenge_expiring` /
  `:sponsored_validity_too_short` instead of producing such a transaction.

### Added

- Optional `MPP.Method.validate_challenge_ttl!/2` callback: `MPP.Plug` calls
  it at init with the endpoint's `:expires_in`, so a method can refuse a
  challenge lifetime it cannot accept. `MPP.Methods.Tempo` implements it.
- Tempo `"clock"` method-config key (server-only): a zero-arity function
  returning the current Unix time in milliseconds, used for the sponsored
  remaining-validity checks. It must advance with real time.

## [0.21.0] — 2026-10-31

### Breaking

- **`MPP.Client.Providers.Tempo` signs a Tempo proof only for the request's
  own realm.** A zero-amount proof credential, and the `presenterSignature` of
  a presenter-bound transaction, are produced only when the challenge realm is
  the request host (ASCII case-insensitive, port ignored) or the caller pinned
  that origin to that realm in `:trusted_tempo_proof_realms`. Without an
  origin, only bare trusted realms are accepted. `MPP.Client.Req` supplies the
  request URL; `MPP.Client.MCP` supplies none. Calling the provider directly
  now needs a `:request_url` in the context (`MPP.Client.MultiProvider.pay/3`
  takes one) or a trusted realm; otherwise it returns
  `{:error, {:untrusted_proof_realm, realm, origin}}`. Matches mppx
  `ProofRealm.ts` and mpp-rs `client/flow.rs`.
- **Session methods require a `verify_channel_state` callback.**
  `MPP.Session.Method` raises at `validate_config!/1` without the
  `"verify_channel_state"` method-config key (direct `MPP.Session.Actions`
  callers pass the `:verify_channel_state` option). Every
  `voucher` re-reads the escrow through it, uncached; a read error, a pending
  close request, a finalized or unfunded channel, or a deposit below the
  accepted cumulative amount stops acceptance, and a detected close request is
  recorded on the stored channel. A voucher below the settled amount is
  rejected. `MPP.Methods.XRPL.Session` verifies the channel itself for HTTP
  vouchers; WebSocket metering of an XRPL session needs the callback.
- **WebSocket metering re-verifies the channel before each deduction.**
  `MPP.Transports.WebSocket` reuses a successful channel-state read for at most
  five seconds (`"channel_state_ttl_ms"`, capped at 5000); a failed read, an
  on-chain close or an unfunded escrow stops delivery.
- **A session `close` credential on the EIP-712 voucher path
  (`MPP.Session.Method`) must carry `closeSignature`**: an EIP-712
  `CloseAuthorization(bytes32 channelId,uint96 cumulativeAmount)` signature
  under the voucher domain, by the channel payer or its stored authorized
  signer (`MPP.Session.Voucher.close_authorization_typed_data/3`,
  `verify_close_authorization/4`). A custom `verify_signature` callback must
  verify `close_signature` itself. `MPP.Methods.XRPL.Session` keeps its
  claim-based close.

- **The static Tempo `"memo"` option is removed.** Configuring it raises at
  `MPP.Plug.init/1`; every Tempo charge requires the challenge-bound
  attribution memo (mppx #904 / mpp-rs #421). `MPP.Client.Providers.Tempo`
  ignores a server-advertised `memo` and always sends the attribution memo.

### Added

- **Custom EIP-3009 settlement.** `MPP.Methods.EVM` accepts a server-only
  `"settle_authorization" => {callback/2, configuration}` option in place of an
  MPP settlement key. The callback runs only after every authorization check
  passes and returns the mined transaction hash; MPP still verifies the receipt
  and the transfer before issuing a payment receipt, and never falls back to
  direct submission after a callback error. See the README section and
  `examples/eip3009_push_split.exs`.
- **Multi-currency Tempo charges.** `MPP.Plug` accepts `:currencies` and
  offers one challenge per currency; a Tempo charge without a currency offers
  OUSD plus the chain's stablecoin (mainnet `4217`: USDC.e; Moderato `42431`:
  pathUSD). The
  credential is matched to its entry by method and request, so endpoint
  validation now rejects duplicate requests instead of duplicate method names.
- **Tempo receipts carry `fundingCurrency`**, the token the payer spent: the
  charge currency for a direct single-call payment, the machine token for a
  machine-token route. It is omitted when the route cannot be attributed
  (mppx `Charge.ts` parity).
- **Tempo machine-token routes recognize MACH alongside machineUSD.** With
  `"machine_token_enabled"`, the server accepts settlement from either
  canonical swapper and either exact `[approve, swapTo]` route (mppx #902).
  A machine-token address configured as the charge currency raises at
  `MPP.Plug.init/1`.

### Changed

- **`MPP.Client.Providers.Tempo` pays machine-token charges through MACH by
  default**, the route current mppx servers expect. Pass
  `machine_token_deployment: :machine_usd` for servers that accept only the
  machineUSD route, such as mpp-rs.
- **Infrastructure failures return `internal-payment-error` (HTTP 500, no
  challenge)** instead of `verification-failed` with a fresh 402, matching
  mpp-rs. This covers RPC broadcast and receipt fetch, dedup-store and sponsor
  budget errors, Stripe 5xx and transport errors, unclassified EVM node
  errors, credential replay-store errors, Stripe and Tempo subscription and
  NEAR Intents settlement-state store errors, Tempo subscription broadcast and
  settlement-lookup errors, and XRPL close-redeem transport errors.
  Because the server cannot tell whether a broadcast went through, the
  client is not invited to pay again. Reverts, used hashes or authorizations,
  and token rejections stay 402.
- **Pinned-field mismatches report `invalid-challenge`.** `credential_mismatch`
  is kept as an alias for that problem type.
- **Challenge validation is stricter**: `intent` must be a token, `opaque` must
  decode as base64url, `header` must be `Authorization` or
  `Payment-Authorization`, and `digest` must be a structured-field byte
  sequence or token.
- **Stripe `requires_action` returns `payment-action-required`.**
- **Session receipts follow mpp-rs `SessionReceipt`**: they carry `intent` and
  `challengeId`, and `txHash` when the action produced one. The close receipt's
  `reference` is the channel id again; the settlement transaction hash moved to
  `txHash`.
- **Session open rejects a voucher below the request, or signed by the wrong
  known signer, before `verify_open` runs**, so an invalid open is never
  broadcast.

### Fixed

- **`MPP.Client.Transport.WebSocket` reconnects only before the first payment
  or voucher**, and pays at most `:max_payments` challenges per connection
  (default 3, as mpp-rs). A connection dropped after a payment is fatal:
  `:dropped_awaiting_receipt` while a credential awaits its receipt,
  `:dropped_after_payment` otherwise. A payment past the limit is fatal with
  `:payment_limit`.
- **Settled session funds no longer consume accepted credit.** When the
  channel state or a top-up reports a settled amount, the channel's spent
  balance is raised to the settled total only when it exceeds the accepted
  cumulative amount, and is otherwise unchanged (mpp-rs
  `session_method/stream.rs`).

### Dependencies

- onchain 0.17.0, ed25519 1.5.2, cowlib 2.21.0, gun 2.7.0, req, quickbeam,
  ex_ast, sobelow 0.18.1, bandit 1.14.1 (dev), tidewave 0.9.2 (dev),
  faucet_ex 0.2.1 (test).

## [0.20.1] — 2026-10-02

### Fixed

- **Session channels persisted by an earlier release can be closed.**
  `MPP.Session.Store` passes every channel it reads through the new
  `MPP.Session.Channel.upgrade/1`, so a `%Channel{}` term stored by v0.19
  (without the `closing` field) gains the field's default instead of failing
  the close reservation. 0.20.0 was tagged but not published to Hex; upgrade
  from 0.19.x straight to 0.20.1.

## [0.20.0] — 2026-10-02

### Changed

- **Breaking: session methods built on `MPP.Session.Method` require a
  `settle_close` callback.** `close` calls it with the validated close voucher;
  it must close the channel on-chain and return `{:ok, %{tx_hash: ...}}`. The
  channel is reserved (`closing`) before the callback runs, so no voucher,
  spend, top-up or competing close can move it while the close is in flight; it
  is marked closed only after the callback succeeds, and the receipt reference
  is the close transaction hash. `{:error, %MPP.Errors{}}` releases the
  reservation; any other result keeps it for reconciliation. The highest
  accepted voucher signature is kept on the channel. `validate_config!/1`
  raises without the callback.
- **Session vouchers require low-s signatures**, matching what the escrow
  settles.
- **Tempo hash credentials are canonicalized** to the lowercase `0x` form before
  dedup, receipt lookup and the receipt reference.
- **Breaking: `MPP.Plug.init/1` (and the MCP / JSON-RPC / WebSocket transports)
  rejects a `secret_key` shorter than 32 bytes.** Generate one with
  `openssl rand -base64 32`.
- **Tempo transaction credentials bind `source` to the transaction sender** on
  every credential, before any co-sign or broadcast.
- **Sponsored Tempo `[approve, swapExactAmountOut, transfer]` prefixes are bound
  to the charge:** approve target and amount must match the swap's `tokenIn` and
  `maxAmountIn`, and the swap must buy exactly the charge amount of the charge
  currency.
- **Fee-payer pre-broadcast simulation falls back to an `eth_call` of the final
  envelope** (signed gas limit, nonce, fees, fee token) when the node lacks
  `eth_simulateV1`, and rejects any failure instead of skipping the check.

- **Requires onchain `~> 0.16`, onchain_tempo `~> 0.13` and onchain_solana `~> 0.1`;
  `cartouche` and `curvy` are gone from the dependency tree.** secp256k1 runs on
  `ex_secp256k1` (RustCrypto k256). Signatures are `%Onchain.Signature{}`, Solana
  RPC/codec/Base58 come from `Onchain.Solana.*`. XRPL claims verify and sign DER on
  `ex_secp256k1` directly and now reject non-canonical DER encodings. Packed
  Ethereum signatures and wire formats are unchanged.
- **Tempo transactions are read through onchain_tempo's typed decoder.** Fee-payer
  policy, hosted fee-payer fill, subscription building and canonicalization use the
  named `%Onchain.Tempo.Transaction{}` fields; the sender signature is normalized to
  low-s and re-serialized by onchain_tempo. Envelopes the decoder rejects —
  unsigned, wrong field count, a list in a scalar slot, non-canonical integers
  (leading zeros), malformed authorization-list or key-authorization entries — now
  fail at decode, before the policy, the reserve key or any RPC.
- **EVM receipts and transactions are decoded strictly** (`%Onchain.Receipt{}`,
  `%Onchain.Transaction.Info{}`). A receipt missing fields a node always returns
  (e.g. `blockNumber`) fails verification instead of being accepted.

### Fixed

- **`WWW-Authenticate` challenges match the reference SDKs on the wire:** quoted
  values escape to ASCII only, the client decodes Latin-1 header bytes, empty
  auth-params are accepted, a `header` auth-param other than
  `Payment-Authorization` is dropped, and credentials from older clients that
  echo `opaque` as a flat object verify against the encoded challenge.
- **Accept-Payment q-values and protocol amounts use the strict grammar**
  (whole-string digits, at most three q-value decimals); equivalent zero
  amounts are handled the same way by the Tempo client and server.
- **WebSocket session metering honours the minimum voucher delta** in
  `needVoucher` and acknowledges every accepted voucher.
- **The Tempo client provider caps a caller-supplied `valid_before` at the
  challenge expiry** and only uses modes the challenge lists in
  `supportedModes`.

## [0.19.1] — 2026-09-29

### Fixed

- **Tempo subscription P-256 key authorizations.** `MPP.Methods.Tempo.KeyAuthorization`
  now reads the P-256 `preHash` flag as Tempo does: `0` verifies the signature over
  the authorization digest, nonzero over `SHA256(digest)`. Before, standard
  (unhashed) P-256 root signatures were rejected and pre-hashed ones always failed.
  P-256 and WebAuthn root signatures with a high `s` are rejected, as on-chain.

## [0.19.0] — 2026-09-25

**Security (five coordinated fixes, each disclosed with this release).** Solana push credentials (`type="signature"`) are no longer accepted by default and, when enabled with `"push" => "challenge_memo"`, must carry a memo derived from the issuing challenge; every Solana receipt path claims its transaction signature exactly once (`GHSA-6xg7-3f46-g3g5`). Stripe subscription activation is single-use per payment method and plan across challenges, with durable activation claims reconciled against Stripe state (`GHSA-2g9q-rg79-676x`). The generic session layer raises a channel's deposit only from server-verified escrow state on top-up (`GHSA-25v8-3q3q-3m7j`) and on open (`GHSA-9c4m-cr2r-c3px`), and verifies vouchers only against the signer established when the channel opened (`GHSA-c33f-jwgj-rw53`).

### Breaking

- **Solana push is opt-in.** `MPP.Methods.Solana` rejects `type="signature"`
  credentials unless `method_config["push"]` is `"challenge_memo"` (the
  challenge advertises `"pushBinding" => "challengeMemo"` and the payment must
  carry `MPP.Methods.Solana.push_memo/1` of the challenge id) or `"unbound"`.
  Any other value raises at init. Under `"challenge_memo"`, pull memos may not
  use the reserved `mpp-push:` prefix, and a split memo or `externalId` with that
  prefix is rejected when the challenge is built.
- **Session methods must verify funding.** `open` and `topUp` require
  server-only funding verifiers, passed as the `:verify_open` / `:verify_top_up`
  options or the `"verify_open"` / `"verify_top_up"` method-config keys;
  `MPP.Session.Method` refuses to initialize without `verify_open`, and a
  `topUp` without `verify_top_up` fails closed. Both verifiers return
  `{:ok, %{deposit: d, settled: s, close_requested: bool, finalized: bool}}`
  (all four keys required; `verify_open` may add `payer` and
  `authorized_signer`). A missing or malformed result fails closed; a finalized,
  closing or unfunded channel is rejected. A top-up must strictly raise the
  verified deposit.
- **Session signer.** A client-supplied `authorizedSigner` or descriptor no
  longer overrides the signer bound at open; a zero-address signer resolves to
  the payer everywhere.
- **Stripe subscriptions.** One live subscription per payment method and plan.
  Activation writes carry extra metadata keys (`mpp_activation_claim`,
  `mpp_activation_generation`) and bounded, non-retried request timeouts. An
  activation whose outcome cannot be established stays blocked; operators use
  the new `inspect_activation/2` and `resolve_activation/3`.

### Added

- x402 v2 exact interoperability (Task 81): `MPP.X402` parses `PAYMENT-REQUIRED`
  offers into synthetic challenges, `MPP.Client.Providers.X402Exact` signs
  EIP-3009 `PAYMENT-SIGNATURE` credentials with x402 nonce rules, and
  `MPP.Plug` `:x402` verifies and settles them through a configurable
  facilitator next to native Payment-auth on the same endpoint
  (`docs/x402-interoperability.md`).
- `MPP.Methods.USDC` — direct Circle USDC charge method (`draft-usdc-charge-00`)
  with the EVM EIP-3009 profile (`"profile" => "evm"`, any configured
  `chain_id`) and the Solana legacy-SPL profile (`"profile" => "solana"`,
  `mainnet` or `devnet`, optional server fee payer). The nested profile object
  is the advertised `methodDetails`; server config stays out of the challenge.
  A Solana payment may create the advertised recipient's associated token
  account.
- `MPP.Methods.EVM.Authorization.settle/3` accepts `:expected_nonce` to replace
  the native `challengeHash` nonce for callers with their own nonce rule.
- `MPP.Methods.Stripe.Subscription.inspect_activation/2` and
  `resolve_activation/3` — operator view and adopt/release for activations
  whose outcome could not be established automatically.
- Payment-security mutant `evm-transaction-opt-in-bypassed`: the campaign now
  proves the `type="transaction"` opt-in gate in `MPP.Methods.EVM.Transaction`
  is test-covered.

### Changed

- Method identifiers now follow the reference-SDK grammar `[a-z][a-z0-9:_-]*`
  (mppx `Challenge.deserialize`, mpp-rs #428) instead of the stricter spec
  ABNF `1*LOWERALPHA`: `MPP.Challenge.valid_method_name?/1`, challenge /
  credential parsing and the `MPP.Plug.init/1` boot check accept digits,
  colons, underscores and hyphens after the leading lowercase letter (for
  example `x402`, `tempo-v2`). Names that do not start with a lowercase letter
  are still `:invalid_method`.
- The x402 client no longer compares an offer's `resource.url` with the
  request URL: `MPP.X402.challenges_from_header/1` takes only the header, and
  `MPP.Client.Transport.HTTP.get_challenges/2` ignores its URL argument, so
  offers behind query strings, redirects, proxies or port rewriting stay
  payable (mppx #908). `MPP.X402.Plug` still rejects a credential whose echoed
  resource does not match the server-bound URL.
- Locked `mint` bumped to 1.10.1 (CVE-2026-82672 / GHSA-rj5m-69wp-cxq9;
  transitive via `req`/`finch`).
- `mix mpp.cover.critical` replaces `mix mpp.cover.methods` in `mix precommit`.
  The per-module 95% floor now covers the whole money-critical tier
  (`lib/mpp/methods/`, `lib/mpp/session/`, `lib/mpp/x402/`, `lib/mpp/x402.ex`,
  headers, verifier, challenge, credential, replay, JCS, body digest), and the
  only exemption is a module
  with at most 10 relevant lines (behaviour-sized) instead of any module with
  at most two uncovered lines.

### Fixed

- `MPP.X402.Plug` hands the facilitator the server-configured requirements
  the echoed `accepted` matched — including `extra` — instead of the client's
  copy, and a route-bound credential must echo the advertised `:extensions`
  (schema and info, minus the client nonce salt) before its nonce is checked,
  matching mppx `facilitatorPayment` / `containsExtensions`.
- `MPP.Methods.Tempo.SignatureEnvelope` fails closed on a malformed secp256k1
  proof signature (out-of-range scalar or recovery id) with a verification
  error instead of raising inside request handling.
- `MPP.Methods.XRPL` lets a `type="transaction"` blob this server just
  broadcast take the full poll deadline to appear, as the session path already
  did; only caller-supplied hashes keep the bounded not-found budget.
- `MPP.Headers.parse_challenges/1` tolerates a trailing bare auth scheme
  (`…, Basic`) instead of rejecting the preceding `Payment` challenge,
  matching mppx.

## [0.18.0] — 2026-09-17

### Added

- Challenges support the `header` parameter and `Payment-Authorization`.
  With `requires_auth: true`, `MPP.Plug` requests payment credentials in the
  separate header so application authentication can keep `Authorization`.
  The HTTP client honors the advertised header, and the server rejects
  ambiguous credentials presented in both headers.
- `MPP.Methods.Stellar` — Stellar SEP-41 token charge verification
  (`draft-stellar-charge-00`). Pull credentials (`type="transaction"`) carry a
  base64 TransactionEnvelope XDR that the server submits; push credentials
  (`type="hash"`) name a confirmed transaction hash. `transfer` events are
  checked through Soroban RPC (`simulateTransaction` on pull, `getTransaction`
  on push). Sponsored fees are supported: with `"feePayer" => true` and a
  `"fee_payer_secret"` the client signs authorization entries against the
  all-zeros source account and the server rebuilds, signs and submits the
  envelope. Replay protection reuses `MPP.Tempo.Store` and is on by default.
  Adds `stellar_base` and `ed25519` dependencies — `stellar_sdk` is
  deliberately not used because it pulls an unpatched hackney (Task 36).
- `MPP.Methods.EVM.Transaction` — client-signed EIP-1559 transfers for the EVM
  method (`type="transaction"`, `draft-evm-charge-00` § Transaction Payload).
  The client signs a complete ERC-20 `transfer` and pays its own gas; the
  server validates chain ID, token, recipient, amount and the challenge expiry
  (a signed transfer carries none of its own), broadcasts via
  `eth_sendRawTransaction`, and still requires a matching `Transfer` log rather
  than receipt status alone. The broadcast hash must equal the keccak of the
  canonical raw bytes the server computed, so replay dedup cannot be split
  across two store keys. Enable with `"transaction" => true`; the flag gates
  acceptance *and* advertisement together, because EVM challenges always
  populate `credentialTypes` and the draft's MUST-accept default applies only
  when that list is omitted. Native ETH and split charges never advertise it
  and always reject it (Tasks 86, 128).
- `MPP.Methods.EVM.Permit2` — Permit2 witness credentials for the EVM method
  (`type="permit2"`). The client signs an off-chain, challenge-bound witness
  with `MPP.Methods.EVM.Permit2.sign/5`; the server submits and pays the gas.
  Enable with `"permit2" => true` plus a server-only `"private_key"`. Optional
  `"splits"` add ordered extra recipient/amount legs settled atomically with
  the primary transfer — a split charge advertises *only* Permit2, and an
  unsolicited hash or EIP-3009 authorization credential against a split config
  is rejected rather than settling the primary leg alone. Nonces are checked
  against the canonical Permit2 bitmap. See `docs/evm-permit2.md` (Task 39).
- Tempo zero-amount charge proofs accept P-256 access-key signatures, including
  keychain V1 (`0x03`) and V2 (`0x04`) envelopes. Verification enforces low-s,
  verifies the embedded public key, handles both digest signing and Tempo's
  SHA-256 prehash flag, and requires the recovered key to be active on-chain
  with a matching `getKey.signatureType`. WebAuthn proof envelopes are rejected
  explicitly with `unsupported proof signature type: WebAuthn` rather than
  failing as a generic recovery error — no Tempo Wallet-issued WebAuthn key was
  available to verify interoperability, and a synthetic authenticator is not
  accepted as evidence. See `docs/tempo-proof-key-types.md` (Task 107).
- `MPP.Discovery.OpenApi` routes accept `:parameters` (OpenAPI Parameter Objects
  with `in` of `query`, `path`, `header`, or `cookie`) and an optional
  `:response_schema` / `:response_media_type` for the `200` response. Path
  templates are checked against the declared `in: path` parameters in both
  directions — a `{placeholder}` without a parameter, or a path parameter that
  does not appear in the template, is an `ArgumentError` at generation time —
  and duplicate `name`+`in` pairs are rejected. Generated documents are
  validated against an independent OpenAPI 3.1 decoder in the test suite.

### Changed

- Keccak hashing uses `Cartouche.Hash` and its Rust-backed `ex_keccak` NIF,
  replacing direct `ex_sha3` calls. Supported platforms use precompiled
  binaries downloaded at build time; no Rust installation is needed. Offline
  builds need a cached binary; source builds require Rust/Cargo and Rustler.
  MPP's public API and payment wire formats are unchanged. See
  [native hashing dependency](README.md#native-hashing-dependency) for setup.
- MCP error codes follow `draft-payment-transport-mcp-00` § 10.1: malformed
  credentials and invalid payloads map to `-32602`, the new
  `:internal_payment_error` problem maps to `-32603`, `payment-required` and
  `sponsor-capacity-exhausted` stay on `-32042`, everything else is `-32043`.
  The mapping is one function, `MPP.Mcp.error_code/1`, shared by the MCP and
  bare JSON-RPC server adapters instead of being duplicated per transport.
- `MPP.Client.MCP.call/4` retries a `-32043` re-challenge that still carries
  challenges, so a server rotating its challenge mid-flight no longer fails the
  call. Payment attempts are bounded at **two** (the initial `-32042` plus one
  re-challenge) — a deliberate divergence from mppx `maxPaymentAttempts = 3` so
  a malicious server cannot drain a wallet through repeated re-challenges. The
  approval hook fires before every payment; a `-32043` without challenges is
  returned as-is.

### Fixed

- `MPP.Client.Transport.HTTP` strips a stale `Authorization` header using
  `MPP.Headers.parse_credential/1` instead of a `"Payment "` prefix match, so a
  credential written with different scheme casing or spacing is cleared before
  a retry rather than left to collide with the fresh one (Task 125).
- `MPP.Client.Providers.Tempo` honors `:expected_chain_id` on the subscription path too: a challenge advertising a different chain is refused before the wallet is asked to authorize an access key (mppx #888 parity sweep).
- The Solana confidential-fixture generator accepts the same `SOLANA_PRIVATE_KEY`
  formats as the integration tests (JSON, hex, base58), creates its secret
  files owner-only from the first byte, tops up the sender accounts on every
  `bundles` run instead of only at `setup`, and rewrites `~/.secrets`
  atomically. The tests' `SOLANA_CONFIDENTIAL_BUNDLE_CMD` hook now rejects a
  reply that omits either bundle export instead of silently keeping stale ones.
- The `MPP.Tempo.ConCacheStore` test suite no longer flakes under full-suite load: only the two expiry tests run on the 25 ms TTL; every other test uses a one-minute cache (Task 113).
- Hexdocs build without reference warnings: the README links to the XRPL guides on GitHub (the `docs/` tree is not part of the Hex package), and the two intentional references to `@moduledoc false` internals (CHANGELOG prose, the WebSocket session meter type) are exempted from ex_doc's hidden-reference warning.

## [0.17.1] — 2026-09-13

### Added

- `scripts/solana-confidential-fixtures.sh` regenerates every
  `SOLANA_CONFIDENTIAL_*` fixture the Token-2022 confidential-bundle
  integration tests need — the confidential-transfer mint, the recipient
  confidential account, two funded sender accounts, and both signed bundles
  (proof-context setup, `ConfidentialTransfer`, proof-context close). With it
  the confidential profile is verified end to end on live devnet: the bundle
  settles and `MPP.Methods.Solana.Confidential` decrypts the recipient's
  pending-balance delta down to the challenged amount, while a bundle crediting
  a different amount is rejected. A bundle dies with its blockhash, so the tests
  accept `SOLANA_CONFIDENTIAL_BUNDLE_CMD` to mint a fresh pair per test.

### Fixed

- XRPL session redemption serializes claims per Destination on one BEAM node,
  retries `tefPAST_SEQ` once with a fresh Sequence, and returns the recorded
  transaction hash when redeeming an already-settled channel. Waiting for the
  Destination lease is bounded (`redeem_lock_timeout_ms`, default 30 000 ms) and
  fails as `settlement_failed` instead of blocking; the lease covers only the
  Sequence read and submit, validation waits outside it (a `terQUEUED` submit
  keeps the lease through validation). `redeem/2` accepts only
  closed channels, and a validated claim whose ledger confirmation or hash
  persistence fails afterwards is logged at error level with the transaction
  hash and channel id for manual recovery. A malformed `redeem_lock_timeout_ms`
  is rejected before any submit.
- Solana pull-mode broadcasts send `preflightCommitment: confirmed`, matching
  the commitment used for the blockhash and the pre-broadcast simulation. The
  RPC default is `finalized`, so a transaction built on a confirmed blockhash
  failed preflight with "Blockhash not found" against live devnet.
- Tempo releases reserved dedup slots after definite pre-broadcast failures so
  the same signed transaction can be retried; ambiguous broadcast outcomes retain
  the reservation. Release is compare-and-delete on the attempt token written at
  reserve time, so a delayed release after TTL eviction cannot drop a later
  attempt's reservation or mark. Custom stores implement token-checked
  `delete/2` or the atomic `update/3` fallback; stores supporting neither retain
  the slot until TTL expiry. A store `delete/2` that returns an error, raises, or
  exits is logged at warning and the slot is retained; the caller's original
  problem response is preserved.

## [0.17.0] — 2026-09-12

**Security (one low-severity hardening, disclosed with this release).** The Tempo pre-broadcast dedup reserve key is now stable across every valid re-encoding of a signed transaction, closing the last re-encoding channel left after 0.16.2; the live Moderato node already rejected that encoding at broadcast, so no deployment was exploitable, and a mutation canary now pins the reserve-key derivation (`GHSA-65c4-v2vw-rr64`). Safe-by-default, no configuration change.

### Added

- `MPP.Methods.XRPL` charge method: XRP, issued-currency and MPT payments
  with transaction and hash credentials, per-challenge `InvoiceID` binding,
  validated `delivered_amount` matching, and transaction-age checks against
  the challenge's issuance time (draft-xrpl-charge-00).
- `MPP.Methods.XRPL.Session` session method over XRPL payment channels:
  open / voucher / close with locally verified channel claims, network-keyed
  session store entries, retained highest claims, and validated
  `PaymentChannelClaim` redemption on close (draft-xrpl-session-00).
  Configure `destination_secret` for redemption, or `defer_redemption` to
  settle the stored claim later with `redeem/2`. The claim signature is
  verified before any ledger RPC beyond the required PublicKey read.

### Changed

- `MPP.Plug` merges the endpoint's `:expires_in` into every `method_config`
  as `"expires_in"` unless the map sets one, so methods that reason about
  challenge age see the issuer's TTL.
- Tempo dedup reserve key is stable across every valid re-encoding of a
  signed transaction; the reserve is taken before any hosted fee-payer fill.

## [0.16.2] — 2026-09-11

**Security (four coordinated fixes, each disclosed with this release).** A session voucher that does not raise the channel's accepted cumulative amount is now rejected with `delta_too_small` instead of being served as an idempotent repeat, and the delta check runs inside the same atomic store update as the spend (`GHSA-8c63-r789-xrrf`, mpp-rs #415 parity). Tempo subscription key authorizations are bound to the issuing challenge: the ox `witness` field must be the 32-byte decoding of the challenge id, so a captured activation credential cannot be replayed under a fresh challenge, and admin- or account-bound authorizations are refused on the subscription path (`GHSA-p9fv-9w58-95x2`, mppx #882 parity). The Tempo pre-broadcast dedup reserve is keyed on the canonical re-encoding of the deserialized `0x76` transaction rather than the caller-supplied bytes, so one signed transaction maps to exactly one slot (`GHSA-8x7x-5j8g-8hcx`, mppx #818 parity). HTTP `Payment-Receipt` and `Cache-Control: private` are attached at send time, only on successful responses, merged with the application's own directives, so a paid response can no longer be marked shareable by a downstream plug (`GHSA-82qh-vrvm-gqvc`, mpp-rs #381/#399 parity). All four are safe-by-default and need no configuration change.

### Added

- WebSocket session metering with `needVoucher` requests, voucher retry state,
  and final session receipts.
- Stripe subscription lifecycle event processing via `process_event/2` and
  stale invoice closure via `void_stale_invoice/4`.
- Optional `:expected_recipients` allowlist for the built-in Tempo charge
  provider, covering both primary and split recipients.

### Changed

- HTTP payment receipts are attached at send time only for successful (2xx)
  responses; `Cache-Control: private` is merged with application directives.
- Session vouchers must increase the accepted cumulative amount; unchanged
  amounts return `delta_too_small`.
- Tempo subscription key authorizations are bound to the issuing challenge.
  The codec supports the ox witness, admin, and account tuple fields;
  subscription verification rejects admin and account-bound keys.
- Tempo transaction credentials are canonicalized (Electrum recovery id,
  canonical RLP integers) before the fee-payer policy, the dedup reserve, and
  any RPC; reserve and post-broadcast keys are the keccak256 of those bytes.
- Project checks run through `mix ci`; GitHub Actions workflows were removed.

## [0.16.1] — 2026-09-04

**Security (fee-payer envelope hardening — the sponsor policy now bounds every signed `0x76` field).** `MPP.Methods.Tempo.FeePayerPolicy` now rejects, before the server co-signs, a client-built sponsored transaction that carries a non-empty EIP-7702 authorization list (`aa_authorization_list`) or a key-authorization field. Both are persistent account-state changes a sponsored payment never needs, and both were outside the gas-economics, access-list, call-value, and calldata-canonicality bounds the policy already enforced. The policy also fails closed on an envelope whose field count is neither the plain nor the key-authorization shape. Subscription activation, where the server itself builds the transaction around a root-signed key authorization it has already verified, pins that exact authorization on the policy via the new `FeePayerPolicy.expect_key_authorization/2`; renewals and every charge-route sponsorship expect none. Safe-by-default: honest clients emit neither field, so existing `fee_payer: true` and `fee_payer_url` deployments are protected without config changes, and the rejection happens before any RPC, simulation, hosted fill, or broadcast. The payment-security mutant campaign gains two `sponsor-intrinsic-gas` mutants covering the new checks.

### Fixed

- `WWW-Authenticate` quoted auth-param values now escape and decode `\uXXXX`
  for non-Latin-1 characters, matching mppx (#813)
- `x-payment-info` with `offers` now ignores unknown sibling extension keys
  instead of rejecting the document (mppx #815)

## [0.16.0] — 2026-08-20

### Added

- `MPP.Mcp.capabilities/1` builds the MCP `initialize` payment-capability
  fragment (`experimental.payment.methods`) from transport config, including
  each configured method's intents and `credentialTypes`.

### Fixed

- Nested JSON-RPC/MCP receipt attachment no longer raises after marking a
  credential used when the handler returns a non-object JSON-RPC result
  (string, list, number, boolean, or nil). The receipt is attached at
  envelope `_meta` instead.

## [0.15.0] — 2026-08-19

### Added

- Durable Stripe subscription lifecycle: activations persist through
  `MPP.Subscription.Store` on a method-neutral record,
  `MPP.Methods.Stripe.Subscription.process_invoice/3` validates and durably
  records paid renewal cycle invoices on canonical billing periods (atomic
  event/invoice dedup — one payment per period under concurrent duplicate
  webhooks), and `cancel/2` schedules Stripe cancellation at the end of the
  last durably paid period.

### Changed

- Tempo subscription renewal settlement now keeps its per-period dedup claim
  after an ambiguous broadcast or transport error and releases it only on
  proven non-inclusion (build/simulate rejection or a confirmed on-chain
  revert), so a renewal retried after a broadcast timeout can no longer settle
  the same period twice.
- The payment-security mutation campaign runs nightly and through
  `workflow_dispatch` via `.github/workflows/mutation-security.yml`, while
  remaining outside `mix ci` / `mix precommit.full`. The mutant set now also
  covers the EIP-3009 authorization dispatch clause and signer matching in
  `MPP.Methods.EVM`.

## [0.14.0] — 2026-08-19

### Added

- EVM `type="authorization"` credentials — EIP-3009 `transferWithAuthorization`
  settlement for Circle USDC/EURC via `MPP.Methods.EVM.Authorization`. The client
  signs an off-chain EIP-712 message; the server submits it and pays gas. The
  EIP-3009 `nonce` is the Payment-auth `challengeHash`, binding the authorization
  to the challenge and rejecting replay on-chain. Enabled by a server-only
  `"private_key"` in `method_config`.
- Solana confidential transfer profile (`type="bundle"`): Token-2022 confidential
  `Transfer`/`TransferWithFee` verification with ZK proof-context setup and close
  in the credential bundle, amount confirmation by decrypting the recipient
  pending-balance delta, and `credentialTypes=["bundle"]` advertisement when
  `"confidential" => true`.
- OpenAPI 3.1.0 discovery document generation via `MPP.Discovery.OpenApi` and
  `mix mpp.openapi`, with `x-payment-info` extensions and 402 responses on
  payable operations, and `MPP.Discovery.PaymentInfo` for parsing/normalizing
  the extension.
- Shared recurring-subscription intents with Stripe Billing activation, Tempo
  access-key activation and renewal, and an application-started ETS subscription
  store with a behaviour for durable shared backends.
- Library-agnostic WebSocket server and client transports with typed MPP frames,
  bounded reconnect backoff, and protection against paying twice after an
  unacknowledged credential.
- A payment-security mutation campaign covering credential binding, replay,
  canonicalization, and on-chain authorization invariants.
- Tempo client-side construction of the canonical machine-token
  `[approve, swapTo]` charge route when the challenge advertises support.
- Bare JSON-RPC payment transport via `MPP.Transports.JsonRpc`, including a
  Plug server adapter and client transport with root-level `_meta` credentials
  and receipts.
- Session credential execution through `MPP.Session.Payload`,
  `MPP.Session.Actions`, and `MPP.Session.Method`, including `open`, `topUp`,
  `voucher`, and `close` channel actions. `MPP.Plug` and `MPP.Verifier` now
  accept session intents and route credentials through the configured session
  store.
- Built-in `MPP.Client.Providers.Tempo` and `MPP.Client.Providers.Stripe`
  charge providers. Tempo constructs chain-pinned, challenge-attributed TIP-20
  payments; Stripe creates Shared Payment Tokens through the configured API.
- `MPP.Methods.Solana` for native SOL and SPL-token charge verification in
  pull-transaction and push-signature modes, including optional fee-payer
  sponsorship, split payments, and replay deduplication.
- `MPP.Client.MCP` and `MPP.Client.Transport.MCP` — payment-aware MCP client:
  detect `-32042` / payment-required metadata, select a challenge, obtain
  approval, pay through `MPP.Client.MultiProvider`, and retry the original
  JSON-RPC request once with the credential in `params._meta`.
- `MPP.Session.Channel`, `MPP.Session.Voucher`, `MPP.Session.Store`, and
  `MPP.Session.ETSStore` — contract-backed channel identity, EIP-712 voucher
  verification, and an application-started ETS store for channel state.
- Tempo first-party machine-token (MPP Credits / machineUSD) charge payments.
  Set `"machine_token_enabled" => true` to advertise `machineTokenEnabled` and
  accept the canonical `[approve, swapTo]` settlement route on Tempo mainnet
  (`4217`) and Moderato (`42431`).
- `MPP.Receipt` preserves method-specific top-level fields (`extensions`) and
  optional `subscriptionId` through decode → encode (mpp-rs #383 / mppx
  `looseObject`).
- `MPP.Methods.NearIntents` for hash-only NEAR Intents charges via the 1Click
  Swap API and optional EVM origin RPC. `quote/1` mints a wet `EXACT_OUTPUT`
  quote; verification waits for destination `SUCCESS` and retires both the
  origin hash and the single-use deposit address.
- RFC 9457 problem types `:settlement_failed` (402), `:settlement_unavailable`
  (503), and `:settlement_timeout` (504) for terminal settlement, backend
  outage, and poll timeout.

### Changed

- Updated Req from 0.7.2 to 0.7.3 for its published security fix.
- `MPP.Discovery.OpenApi` accepts unpaid routes. Routes with `payment: nil` or
  no payment key emit a normal success response without `x-payment-info` or a
  `402` response, while payable operations retain both payment extensions.
- **EVM `"chain_id"` is required** in `method_config` and advertised as
  `chainId` in challenge `methodDetails`. `MPP.Plug.init/1` raises when it is
  missing or nil.
- EVM advertised `credentialTypes` is derived from `credential_types/0`
  (currently `["hash"]`).
- Typed credential payloads (`payload.type`) are gated against
  `Method.credential_types/0` before `method.verify/2`. `type="hash"` still
  requires a structural hash payload.
- WWW-Authenticate auth-param names are matched case-insensitively (RFC 9110
  §11.2 / mppx #788). `id=` and `ID=` collide as `:duplicate_param`.

### Fixed

- Tempo subscription activation releases its single-use claim after a confirmed
  reverted settlement, while ambiguous broadcasts and mismatched confirmed
  transfers remain claimed to prevent duplicate settlement.
- Stripe subscription activation rejects path-bearing resource IDs, cancels a
  created subscription when first-invoice verification fails, and rejects
  unsupported Billing state such as automatic tax.
- Session voucher verification rejects signatures whose EIP-712 domain is
  incomplete.
- A non-RFC-3339 `expires` value is rejected at challenge parse time
  (`{:error, :invalid_expires}`) instead of surviving until verifier expiry
  checks (mpp-rs #377).

## [0.13.0] — 2026-08-19

### Added

- `MPP.Tempo.Store.dedup_capable?/1` and `MPP.Tempo.Store.update_capable?/1` — the
  documented way to ask whether a configured store satisfies the dedup contract
  (`get/1`, `put/2`, `check_and_mark/2`) or the atomic `update/3` contract.

### Changed

- **`currency` is now preserved verbatim** instead of being lowercased.
  `MPP.Intents.Charge.new/1` and `MPP.Intents.Session.new/1` return the caller's
  string unchanged, so `"USD"` stays `"USD"` and a checksummed token address keeps
  its EIP-55 casing on the wire. Both reference SDKs round-trip the value
  unchanged, and an mppx client comparing `challenge.currency === "USD"` would
  otherwise fail against an Elixir server. Case-insensitive matching already lives
  at the comparison sites (`Onchain.Address.equal?/2`, the EVM native-currency
  check); `MPP.Methods.Stripe` now lowercases at the API boundary, where Stripe's
  contract requires it. Callers that relied on the normalized value should
  downcase explicitly.
- `MPP.Intents.Session` now type-checks its optional wire fields. `unit_type`,
  `recipient`, and `suggested_deposit` must be strings when present — mpp-rs types
  them `Option<String>`, so a non-string previously let us build a request the
  reference SDKs cannot parse. Non-strings return `{:error, :invalid_field_type}`.
- Refreshed the published on-chain stack through `onchain 0.12.1` and
  `onchain_tempo 0.9.1`, together with the latest compatible shared upstreams.
- Updated the development gates to QuickBEAM 0.11, Sobelow 0.15, and Tidewave
  0.9.0, and refreshed the JS reference SDKs to Ox 1.6.3, viem 2.55.18, and
  esbuild 0.28.2. Full test output is retained so CI reports failing test
  identities and can apply ExUnit JSON's configured retry behavior.

### Fixed

- Store validation no longer rejects a valid `MPP.Tempo.Store` module that has not
  been loaded yet. `MPP.Plug`, `MPP.Methods.Tempo`, and `MPP.Methods.EVM` now go
  through `MPP.Tempo.Store.dedup_capable?/1` and `update_capable?/1`, which load the
  module before checking its callbacks — a bare `function_exported?/3` answered
  `false` for a compiled-but-unloaded store, so init raised depending on whether
  anything had happened to call the store first.

## [0.12.0] — 2026-08-02

### Security — aggregate budgets for Tempo fee sponsorship

Tempo fee sponsorship now enforces configurable aggregate in-flight fee and
reservation ceilings across concurrent requests. Reservations are tracked
atomically through preparation, broadcast, and receipt confirmation, with
conservative expiry and optional bounded receipt reconciliation. Capacity
responses remain payable HTTP 402 / MCP payment-required responses and include
retry timing without exposing configured limits.

**Breaking:** Every Tempo configuration that enables local or hosted fee
sponsorship must now explicitly select an atomic `"store"` implementing
`MPP.Tempo.Store.update/3`. Configurations that relied on the app-started default
store now fail validation at initialization. Single-node deployments can select
`MPP.Tempo.ConCacheStore`; horizontally scaled deployments must select one shared
atomic backend for every node sponsoring the same wallet. Hosted sponsorship
must also provide a stable, non-empty `"sponsor_budget_id"` shared by every
endpoint for that wallet.

## [0.11.0] — 2026-07-31

### Changed — CI runs `mix ci`, and the security audit can no longer pass vacuously

`.github/workflows/ci.yml` invokes the `mix ci` (= `mix precommit.full`) alias
instead of a hand-maintained step list, so CI and local dev share one gate
definition. Three properties of that gate needed shoring up before the shared
definition was trustworthy:

- **`deps.audit` runs last.** mix_audit signals a finding with `System.stop(1)`,
  which is asynchronous — it returns, the alias proceeds, and the concurrent VM
  shutdown truncates the next step. Exit status was always non-zero, but the log
  showed an aborted dialyzer instead of the vulnerability report.
- **`deps.audit.gated` proves the mirror was populated.** `MixAudit.Repo` discards
  its clone/pull exit status, so a failed sync yields zero advisories and a
  passing report. The freshness prover catches that on the developer host but is
  a host script that skips on CI — precisely where a rate-limited clone would
  have produced a green "No vulnerabilities found." over nothing. The gate now
  also rejects a `MIX_AUDIT_ADVISORY_PATH` that diverges from `MixAudit.Repo`'s
  hardcoded path (the prover honours the variable; the audit does not), and fails
  if `cowboy` enters `mix.lock` while `.mix_audit_ignore` still ignores
  GHSA-w4f7-4cxr-rv3c — `--ignore-file` takes advisory IDs only, never a package
  scope, and that advisory is genuine for cowboy `< 2.16.0`.
- **`reach.check` is pinned to `--path lib`.** Reach auto-discovers roots via
  `*/lib` + `*/src` wildcards, which picks up gitignored sibling checkouts
  (`mpp-docs-fork/src`) that don't exist on a runner. With `smells: [strict: true]`
  now gating, an unpinned scope would have graded different file sets locally and
  in CI.

Host-script skips also print via `IO.puts` rather than `Mix.shell().info/1`,
which `dialyzer.json --quiet` had silenced for the remainder of the run, and the
"is this runnable" guard is an executable-bit check rather than `File.exists?/1`
(true for directories and non-executable files, which raised an opaque
`ErlangError :enoent`).

### Changed — `{:descripex, "~> 0.11"}` → `{:descripex, "~> 0.12.0"}`

descripex 0.12.0 changed `short_name` in `describe/1` output from an atom to a
string — a consumer-visible contract change shipped at a *minor* bump, which the
old two-segment `~> 0.11` (`>= 0.11.0 and < 1.0.0`) would have absorbed on any
fresh resolution. The requirement is now three-segment (`< 0.13.0`); a 0.x
package that breaks on minor earns the tighter form, and the cap gets raised
deliberately after reading its release notes.

mpp does not read `short_name` — nothing in `lib/` or `test/` references it, and
the full suite (1061 tests) is green against descripex 0.12.0 with no code
change. The break is in the *bound*, not the behaviour. This release was already
a minor for other reasons, so the narrowing costs no extra version step.

### Changed — self-caps removed; `styler` 1.11.0 → 1.12.2

`{:styler, "~> 1.11.0"}` and `{:ex_ast, "~> 0.12.0"}` were three-segment
self-caps blocking their own minor lines for no reason beyond how the bounds
were written. Both dev/test only, so no effect on the published package. styler
now resolves 1.12.2; ex_ast resolves 0.12.10 because `reach 2.8.2` declares
`ex_ast ~> 0.12.0`. That transitive requirement is a choice rather than a wall —
`override: true` gets past it, as cartouche does — but the override is
unmeasured here: ex_ast 0.13.0 changed pattern-matching semantics (map patterns
became subset matching) and reach's smell checks are built on those patterns, so
it could quietly report fewer findings. `req` resolves to 0.7.2.

styler 1.12 rewrote 19 lines of time arithmetic, `DateTime.add(dt, n, :second)`
→ `DateTime.shift(dt, second: n)` (normalised to `minute:`/`hour:` where the
literal allowed). These are **not** unconditionally equivalent — `shift/2` is
calendar-aware and re-resolves the time zone, so on a DST zone it can differ
from absolute-time addition. Every call site in `MPP.Expires` and `MPP.Plug`
starts from `DateTime.utc_now/0`, and UTC has no DST, so the rewrite is safe
here. Worth stating explicitly because the *tests* were rewritten the same way,
which means a green suite alone would not have proven it.

### Changed — dependency floors raised so the req 0.7 lift actually lands

- `{:onchain, "~> 0.10"}` → `{:onchain, "~> 0.11"}` and
  `{:onchain_tempo, "~> 0.7"}` → `{:onchain_tempo, "~> 0.8"}`. Those are the
  releases that carry `cartouche ~> 0.6`, which is what lifts cartouche's
  transitive `req < 0.7` cap. The previous two-segment bounds already
  *permitted* the new versions but did not *require* them — and a lockfile entry
  that still satisfies its bound is never re-resolved, so a consumer sitting on
  onchain 0.10.0 would have gone on resolving cartouche 0.5.x, and therefore
  req 0.6.x, through any number of `mix deps.get` runs. Raising the floors
  invalidates the stale entries so the upgrade happens without anyone having to
  know to run `mix deps.update`.
- `{:descripex, "~> 0.9"}` → `{:descripex, "~> 0.11"}`, matching what cartouche
  0.6 already forces.

Resolves to onchain 0.11.0, onchain_tempo 0.8.0, cartouche 0.6.0,
descripex 0.11.0, req 0.7.1. Compiles `--warnings-as-errors` clean; 1061 offline
tests pass (2 doctests, 13 properties).

**Session intent schema.** Added `MPP.Intents.Session` — pay-as-you-go / metered session request schema parallel to `MPP.Intents.Charge`, with `new/1` validation, camelCase `to_request/1` / `from_request/1` matching mpp-rs `SessionRequest` (`unitType`, `suggestedDeposit`, `methodDetails`; transient `decimals` / `external_id` stripped from wire — mpp-rs session has no `externalId`). `MPP.Method` callbacks now accept `MPP.Method.intent()` (`Charge.t() | Session.t()`).

**MCP server transport adapter (Task 32b).** `MPP.Mcp` is now a mountable server-side transport, not just constants and helpers: `MPP.Mcp.init/1` accepts the same endpoint options as `MPP.Plug`, and `MPP.Mcp.call/3` runs a JSON-RPC request through payment verification before invoking the handler — reading the credential from `params._meta["org.paymentauth/credential"]`, emitting `-32042` payment-required / `-32602` malformed-credential / `-32043` verification-failed errors with challenges and RFC 9457 problem details (mppx `mcpErrorCode` parity), and attaching the receipt (+ `challengeId`) to `result._meta` on success. Challenge generation is shared with `MPP.Plug`, so both transports emit byte-identical challenges from the same config.

**Credential replay dedup shared across transports (`MPP.Replay`).** The plug-level credential single-use dedup (key `mpp:credential:<challenge-id>:<payload-hash>`, Tempo carve-out, atomic `check_and_mark/2` only — GHSA-w8j7-7qc3-5f24) moved to an internal `MPP.Replay` module used by both `MPP.Plug` and the MCP transport, so a verified MCP credential cannot be replayed across JSON-RPC requests for store-backed methods.

**Stripe Connect settlement options (Task 52).** `MPP.Methods.Stripe` accepts an optional server-only `"connect"` map in `method_config` — destination charges (`transfer_data` destination/amount), direct charges (`stripe_account` → `Stripe-Account` header), application-fee splits (`application_fee_amount`), plus `on_behalf_of` and `transfer_group` — validated against the charge amount before PaymentIntent creation and never serialized into the public 402 challenge, matching mppx (`validateConnectSettlement` / `createWithSecretKey`).

**Audit hardening on the above (dual-reviewer pass).** Stripe PaymentIntent requests now pin `Stripe-Version: 2026-02-25.preview` (required for SPT private preview; mppx `stripePreviewVersion` parity) and reject a non-string Connect `transfer_group` cleanly instead of raising at request time. The MCP transport treats non-map JSON-RPC `params` (arrays, explicit null) as carrying no credential instead of crashing; its client helpers `payment_required?/1` and `extract_challenges/1` now also accept the full JSON-RPC response envelope (mppx `paymentRequiredData` parity); and a replayed MCP credential emits the same `[:mpp, :verify, :start]`/`:fail` telemetry as the HTTP path. `MPP.Replay` rejects a credential whose payload the JCS subset cannot canonicalize (e.g. floats) as `malformed-credential` instead of leaking a `FunctionClauseError` — also fixing the pre-existing crash on the HTTP path for store-backed methods.

## [0.10.0] - 2026-07-08

**Internal refactor — shared-helper de-duplication and `MPP.Headers` split (no runtime behavior change; the Accept-Payment API move below is the one breaking surface).** Extracted copy-pasted internal helpers into three small modules: `MPP.Hex` (`strip_0x/1`, `hex_string?/1`), `MPP.Methods.Shared` (`require_config/3`, `check_receipt_status/1`, `parse_charge_amount/1`), and `MPP.Codec` (`decode_base64_json/1`), removing the duplication across the payment-method and wire-format modules. The 900-line `MPP.Headers` was split: the `Accept-Payment` parse/format/rank algorithm moved to its own `MPP.AcceptPayment` module, and the byte-level multi-scheme boundary state machine moved to an internal `MPP.Headers.SchemeSplitter`, leaving `MPP.Headers` focused on the challenge/credential/receipt wire format.

**Breaking (moved API) — `Accept-Payment` functions relocated to `MPP.AcceptPayment`.** The four public functions moved out of `MPP.Headers` and were renamed to drop the now-redundant suffix: `MPP.Headers.parse_accept_payment/1` → `MPP.AcceptPayment.parse/1`, `apply_accept_payment_header/3` → `apply_header/3`, `format_accept_payment/1` → `format/1`, `rank_by_accept_payment/2,3` → `rank/2,3`. Behavior is identical; the progressive-discovery key moves from `MPP.describe(:headers)` to `MPP.describe(:accept_payment)`. Update any direct callers to the new module.

**Parse-time input validation for challenges (reference-SDK parity).** `MPP.Headers.parse_challenge/1` and the echoed-challenge decode paths (`MPP.Credential.decode/1`, `MPP.Mcp`) now validate challenge field shapes at parse time instead of deferring to a downstream mismatch, via a shared `MPP.Challenge.validate_fields/1`: `id` must be non-empty, `method` must match the spec ABNF `payment-method-id = 1*LOWERALPHA` (lowercase ASCII letters only — following mpp-rs; mppx's looser `[a-z0-9:_-]` regex diverges from the spec), `request` must base64url-decode to a JSON object, and `digest` (when present) must start with `sha-256=`. The header/credential paths return distinct error atoms (`:empty_id`, `:invalid_method`, `:invalid_request`, `:invalid_digest`); the MCP transport keeps its coarse `:invalid_challenge`. `MPP.Verifier` now reports a malformed (non-ISO-8601) `expires` as a `credential_mismatch` distinct from an actual `payment_expired`, and `MPP.JCS.canonicalize/1` raises `ArgumentError` on a non-string map key per its RFC 8785 contract. Raw wire bytes are never altered — validation only inspects shape, so HMAC binding is unaffected.

Tempo dedup stores now support per-store key prefixes for shared-cache tenancy. Pass `key_prefix: "tenant:"` in `{MPP.Tempo.ConCacheStore, opts}` to namespace backing keys while preserving the no-prefix default.

**Audit hardening on the above (dual-reviewer pass).** `MPP.Credential.decode/1` now also rejects a non-string optional field (`description`/`digest`/`expires`/`opaque` in the echoed challenge, or the top-level `source`) with `:invalid_optional_field` — previously such a credential decoded successfully and crashed the verifier downstream (HMAC input join / ISO-8601 parse) on attacker-supplied wire bytes; mppx (`z.optional(z.string())`) and mpp-rs (serde `Option<String>`) both reject these shapes at deserialization. `MPP.Mcp`'s JCS pre-check now rejects non-string map keys in a native `request` so they surface as `:invalid_challenge` instead of leaking the new `MPP.JCS.canonicalize/1` raise. `MPP.Plug.init/1` raises at boot when a configured `method_name/0` falls outside the spec ABNF `1*LOWERALPHA` — such a config would emit challenges that no compliant client (including this library's own parse paths) can parse.

## [0.9.0] - 2026-07-08

**Security (fee-payer intrinsic-gas hardening — closes an open item in the published gas-drain family).** `MPP.Methods.Tempo.FeePayerPolicy` now rejects two non-canonical shapes in the client-signed `0x76` envelope before the server co-signs, matching mppx #602 (`fix-fee-payer-intrinsic-gas`): (1) any call carrying a nonzero native `value`, and (2) non-canonical calldata for the recognized TIP-20 / stablecoin-DEX calls (`transfer`, `approve`, `transferWithMemo`, `swapExactAmountOut`) — trailing padding or non-canonical high-order bytes that raise the transaction's *intrinsic* gas (16 gas per byte, paid by the sponsor) without changing the decoded payment intent. Both are siblings of the already-published gas-draining advisories (GHSA-vv77-66rf-pm86, GHSA-vj8p-hp9x-gh47, GHSA-qpxh-ff8m-c62v) that the existing price/access-list ceilings did not cover, and which pre-broadcast `eth_simulateV1` cannot catch (padded calldata still executes successfully, it just costs more). Safe-by-default: honest clients emit canonical, zero-value calls, so existing `fee_payer: true` deployments are protected without config changes. Unrecognized selectors are left to the separate call-scope gate. mpp-rs does not implement this check (its fee-payer path uses a different inline-envelope architecture).

## [0.8.0] - 2026-07-08

**Security (presenter-identity binding — closes the GHSA-34g7-vx6g-82mq residual).** New opt-in Tempo `method_config` key `"require_presenter_binding"`: when `true`, `type="hash"` and `type="transaction"` credentials must carry a `"presenterSignature"` — an EIP-712 signature over the same `Proof` typed data the `type="proof"` path uses (MPP domain v3, `{account, challengeId, realm}`) — produced by the transfer sender's wallet or one of its authorized access keys. This closes the advisory's documented residual: dedup on the hash/transaction paths is keyed on the tx hash alone, so a third party who observed a settled transfer could race its hash against their own fresh challenge; with binding enabled the presenter must prove control of the sender address (hash path: the credential's `source` DID is required and must match the matched transfer's `from`; transaction path: the account is the sender recovered from the signed 0x76 transaction, and a `source`, when present, must agree). The requirement is advertised to clients as `"presenterBinding": true` in the 402 challenge's method details, and a supplied `presenterSignature` is verified even when the flag is off. Off by default for interoperability: neither mpp-rs nor mppx binds the presenter on the hash path (both default the expected sender to the receipt's `from` — mpp-rs `verify_hash`, mppx `Charge.ts` hash branch), so this is a deliberate hardening extension beyond the reference SDKs.

## [0.7.0] - 2026-07-08

**Security (Accept-Payment DoS cap — mpp-rs #299 parity).** `MPP.Headers.parse_accept_payment/1` and `apply_accept_payment_header/3` now ignore an `Accept-Payment` header larger than 16 KiB (`@max_token_len`) before splitting, extending the credential/receipt/challenge-request token cap to the fourth client-supplied parse surface. Oversized headers are treated as malformed (spec MAY-ignore): parsing returns `[]` and offer ranking is a no-op.

**Security (replay protection on by default — issue #7).** Dedup stores are now **on by default** across all three layers (`MPP.Plug` credential store, `MPP.Methods.Tempo`, `MPP.Methods.EVM`). When no `:store` / `"store"` is configured, the app-started `MPP.Tempo.ConCacheStore` is used automatically, so a fresh install rejects replays out of the box instead of silently allowing them — matching the reference SDKs (mpp-rs `store: Some(MemoryStore::new())` in `server/tempo.rs`; mppx `Store.from(store ?? Store.memory())` in `tempo/server/Charge.ts`). The `:mpp` application is now started (via `mod: {MPP.Application, []}` in `mix.exs`) to supervise that default store.

**Security (atomic dedup contract required — GHSA-w8j7-7qc3-5f24 residual).** A configured store MUST now implement the atomic `check_and_mark/2`; `check_and_mark/2` is a required `MPP.Tempo.Store` callback and a store lacking it is rejected at `Plug.init` / `validate_config!` with an `ArgumentError`. The previous non-atomic `get/1`+`put/2` fallback — which left a TOCTOU replay window for custom get/put-only stores — has been removed. The built-in `ConCacheStore` (atomic via ConCache row isolation) and both reference SDKs (mpp-rs `put_if_absent` fails closed on `AtomicUnsupported`; mppx atomic `update`) already meet this contract.

**Breaking changes (0.7.0):**
- Replay protection defaults to ON. Deployments that relied on the previous stateless (no-dedup) default must set `store: false` (Plug opt) / `"store" => false` (method_config) to explicitly opt out. `store: nil`/absent now means "use the default store," not "no dedup."
- Custom stores implementing only `get/1` + `put/2` are rejected at init — add an atomic `check_and_mark/2`, or use `store: false` to disable dedup.
- The `:mpp` application now starts a supervised process (the default `ConCacheStore`). A static Tempo `"memo"` combined with `store: false` is rejected (a static memo still requires single-use enforcement).

## [0.6.4] - 2026-07-07

**Security (Tempo static-memo hardening — GHSA-34g7-vx6g-82mq).** A static `"memo"` in the Tempo `method_config` now requires a dedup `"store"` to be configured — `MPP.Plug` raises `ArgumentError` at init otherwise. A static memo pins attribution independently of the per-challenge nonce, so the dedup store provides the single-use guarantee for that configuration, matching the reference Rust SDK's store-on-by-default backstop. Routes using the default per-challenge attribution (no static memo) are unaffected. Configure `MPP.Tempo.ConCacheStore` (or `{MPP.Tempo.ConCacheStore, opts}`) in your supervision tree, or omit the static memo.

## [0.6.3] - 2026-07-06

**Security (EVM payment-proof single-use — GHSA-vp5h-xh25-44wf).** `MPP.Methods.EVM` gains an optional `"store"` config (an `MPP.Tempo.Store` module, or `{MPP.Tempo.ConCacheStore, opts}`) that makes each on-chain transaction hash single-use, closing a payment-proof replay gap: the method previously matched a settled transfer only by `token`/`to`/`amount` with no single-use binding, and the generic `MPP.Plug` store keys on the per-402 `challenge.id`, so one settled transaction could satisfy repeated charges on a static-price route. The tx hash is now checked before on-chain verification and atomically committed (`check_and_mark/2`, with a non-atomic `put/2` fallback) after — keyed on the canonical (lowercased) hash rather than the challenge id, mirroring the Tempo `type="hash"` path. Store misconfiguration is rejected at init via `validate_config!`. Configure a store with a TTL ≥ your challenge expiry; residual per-challenge on-chain attribution is provided by the EIP-3009 authorization path (roadmap).

Dependency updates. Transitive: `plug 1.20.1 → 1.20.2`, `cowlib 2.17.1 → 2.18.0`, `hpax 1.0.3 → 1.0.4`, `makeup 1.2.1 → 1.2.2`; dev-only `ex_ast 0.12.5 → 0.12.7`.

## [0.6.2] - 2026-06-30

Protocol utilities. Added `MPP.Expires` for ISO 8601 challenge-expiration helpers and `MPP.DID.evm_did/2` for `did:pkh:eip155` credential-source identifiers.

Security. `MPP.Plug` now accepts an optional shared replay store for generic credential deduplication across non-Tempo methods, using the existing `MPP.Tempo.Store` interface and atomic `check_and_mark/2` when available.

**Security (Tempo + Stripe hardening — Task 46).** Tempo gains EIP-712 proof v3 credentials (`MPP.Methods.Tempo.Proof`, `type="proof"`) with wallet-bound signatures, optional store dedup, and zero-amount enforcement. Fee-payer co-signing now rejects fee tokens outside a per-chain allowlist (`FeePayerPolicy.default_allowed_fee_tokens/1`, overridable via `fee_payer_allowed_fee_tokens`). `MPP.DID.parse_evm_did/1` validates hash-credential `did:pkh` sources. `MPP.Methods.Tempo.SessionReceipt` adds optional `externalId` (PaymentWitness parity). Stripe rejects credential `externalId` values that disagree with the route request (mppx #537).

**Security (Tempo proof access keys — Task 69).** Zero-amount Tempo proof verification now accepts active delegated access-key signatures through the Tempo AccountKeychain path when the direct signer is not the root wallet, and rejects stale or revoked access keys.

**Security (Tempo hosted fee payer — Task 68).** Tempo charge verification can delegate fee-payer co-signing to a hosted `eth_fillTransaction` endpoint via `fee_payer_url`, matching mppx `fillHostedFeePayerTransaction`. Returned `feeToken` values are checked against the same sponsor allowlist as local co-signing before broadcast.

## [0.6.1] - 2026-06-29

**Security (Tempo hash-credential dedup).** The `type="hash"` credential path now commits its dedup mark through the store's atomic `check_and_mark/2` — the same primitive the `type="transaction"` path already uses — matching the reference SDKs (mpp-rs `Store::put_if_absent`, mppx atomic `markHashUsed`). The mark still happens only after successful on-chain verification, so a transient receipt-RPC failure does not burn a legitimate hash; stores that do not implement `check_and_mark/2` keep the documented best-effort fallback.

**Security hardening parity.** Verifier/Plug now issue expiring challenges by default, fail closed on missing/invalid expiration, require echoed `digest`/`opaque` values to match endpoint configuration, and MCP clients recognize payment-required result metadata via `org.paymentauth/payment-required`. Tempo validates declared payer source against the matched transfer sender and chain, verifies challenge-bound attribution metadata on unconfigured memo transfers, and provider/RPC/store failure details are sanitized before becoming public 402 responses. **Breaking:** credentials for newly-issued challenges must echo valid expiration data, and Tempo no-static-memo routes now require challenge-bound attribution metadata.

Development tooling. The dev baseline now pins Elixir `1.20.2-otp-29`, adds `ex_slop` and `reach` to `mix precommit.full`, refreshes the generated agent instructions, and includes MCP config for Cursor/Codex/Grok agents. Tempo's unsupported-`eth_simulateV1` degraded-mode log is now a warning so missing node support is visible during operations.

## [0.6.0] - 2026-06-24

**CI / security scaffolding.** The repo gains GitHub Actions CI — previously it had none. A base **CI** workflow gates every push/PR to `development`/`main` with the full check stack (format, `--warnings-as-errors` compile, Credo strict, Doctor, Sobelow, tests at a 95% coverage floor, Dialyzer), mirroring `mix precommit.full`; an **Integration** workflow runs the credential-gated `:integration` suite nightly (and on PR / manual dispatch), flunking loudly when secrets are absent rather than reporting a green 0-test run. A **Code Scanning** workflow uploads Sobelow findings to the Security tab as SARIF (CodeQL has no Elixir support), plus a Dependabot config (weekly Hex + Actions updates) and an expanded `SECURITY.md` scope. Elixir/OTP are pinned via `.tool-versions` so CI never drifts from local `mix format` output.

**Security (Tempo fee-payer gas draining).** When the server acts as fee payer it now validates the client-signed `0x76` envelope's gas economics **before** co-signing, closing two reported gas-draining vectors (GHSA-vv77-66rf-pm86, GHSA-qpxh-ff8m-c62v): unbounded `max_fee_per_gas`/`max_priority_fee_per_gas` and access-list padding. A new `MPP.Methods.Tempo.FeePayerPolicy` bounds `gas_limit`, `max_fee_per_gas`, `max_priority_fee_per_gas`, the `gas × max_fee_per_gas` total-fee budget, and rejects non-empty access lists. Cross-checking against the mppx and mpp-rs reference SDKs surfaced a further defense both enforce that we were missing — folded in here: the sponsored transaction must use the expiring nonce key and declare a `valid_before` that is in the future and within `max_validity_window_seconds` (default 15 min), so a client cannot hold a co-signed sponsorship broadcastable far into the future. All ceilings (gas economics + validity window) default to the reference-SDK values (per-chain; Moderato gets a higher priority-fee ceiling) and are overridable via `method_config["fee_payer_policy"]`. Safe-by-default — existing `fee_payer: true` deployments are protected without config changes. Complementing this static policy, the server now **pre-simulates the full co-signed sponsored transaction** via `eth_simulateV1` before broadcasting — on both the synchronous and optimistic paths: a transaction that would revert on-chain is rejected before the sponsor commits any gas, a node without `eth_simulateV1` (JSON-RPC -32601) degrades gracefully, and any other RPC error fails closed. This covers the residual class that static gas bounds cannot — a `gas_limit` set too low to complete execution. The `onchain_tempo` floor is raised to `~> 0.7` (lock 0.7.0) for the sender-recovery + `Onchain.Tempo.RPC.simulate/3` primitives `MPP.Methods.Tempo` calls directly; the reference SDKs name the method `tempo_simulateV1`, but Tempo deploys the AA-aware EVM-standard `eth_simulateV1` (both mainnet and Moderato return -32601 for the former).

Dependency updates. Runtime: `req ~> 0.5.17` → `~> 0.6.1` (cascades transitive `finch ~> 0.17` → `~> 0.21/0.22`; MPP uses only the stable `Req.request/2` + `Req.Response`/`Req.Request` surface, no code changes). Dev/test JS tooling moved as a set now that quickbeam relaxed its constraints: `quickbeam 0.10.5` → `0.10.15`, `oxc ~> 0.13.0` → `~> 0.15.1`, `npm ~> 0.6.1` → `~> 0.7.4`; `ex_unit_json ~> 0.4.3` → `~> 0.5.0`; dev-only `bandit ~> 1.11.1` → `~> 1.12.0`.

On-chain stack advanced to the onchain-0.10 line: `descripex ~> 0.7.0` → `~> 0.9`, `onchain ~> 0.7.0` → `~> 0.10`, `onchain_tempo ~> 0.2.2` → `~> 0.7` (the `onchain` bump is what moves `MPP.Methods.EVM` onto the `Onchain.RPC` surface). This required moving the whole ZenHive on-chain family together — descripex 0.8/0.9 add spec-derived JSON Schema and are additive, but descripex **0.9.1** was cut alongside to fix a `safe_convert` crash (it only rescued `ArgumentError`, so real-world specs like Cartouche's `%{required(non_neg_integer()) => <<_::256>>}` aborted the manifest/`describe` build with an uncaught `CaseClauseError`). The lock resolves the family at `descripex 0.11.0`, `cartouche 0.5.0`, `onchain 0.10.0`, `onchain_tempo 0.7.0` (cartouche 0.5 carries the `descripex ~> 0.11` floor). Compile clean under `--warnings-as-errors`; offline tests green against the full updated chain, integration suite green.

## [0.5.1] - 2026-06-09

Dependency updates. Bumped the onchain stack to the 0.7.0 line: `onchain ~> 0.5.4` → `~> 0.7.0`, `onchain_tempo ~> 0.2.1` → `~> 0.2.2`, `descripex ~> 0.6.0` → `~> 0.7.0`. onchain 0.7.0 cascades a major `decimal` `2.4.1` → `3.1.1` jump (transitive only — MPP has no direct `Decimal` use) and pulls `cartouche 0.2.2`. Dev-tool `doctor` advanced `~> 0.22` → `~> 0.23` (0.23 requires `decimal ~> 3.1`, unblocked by the jump). No library code changes — compile clean under `--warnings-as-errors`, 601 offline tests green.

## [0.5.0] - 2026-05-15

Tempo session-receipt support and a client-side HTTP transport. Tempo integration tests now use `Onchain.Tempo.Faucet` for per-test fresh wallets instead of hardcoded keys, removing nonce coupling and unblocking a future move to async tests. `MPP.Client.Transport` behaviour with an HTTP implementation lands as the client-side counterpart to server-side `MPP.Method`, exposing a `select_challenge/2` helper that Task 33c (Req plugin) and Task 33d (MCP) will reuse. Dependency floors tightened: `onchain ~> 0.5`, `onchain_tempo ~> 0.2`. A second cross-SDK gap pass added Tasks 36–42 (Stellar Charge, Accept-Payment, EVM `credentialTypes`/Permit2/EIP-3009, Tempo SessionReceipt, OpenAPI discovery) to the roadmap.

## [0.4.0] - 2026-04-18

The first cross-SDK gap pass with substance. `MPP.Verifier` extracts the verification pipeline (HMAC, realm, expiry, request match, method.verify) out of `MPP.Plug` into a transport-neutral module, so MCP and future transports share the same correctness gate. `MPP.JCS` implements the RFC 8785 subset MPP needs for cross-SDK HMAC interop. The MCP transport (`MPP.Mcp`) lands with -32042/-32043 error codes and the `org.paymentauth/credential` + `org.paymentauth/receipt` `_meta` keys. Client-side gets `MPP.Client.PaymentProvider` behaviour and `MultiProvider` first-match dispatch. Protocol utilities fill in: `MPP.Headers.parse_challenges/1` (multi-challenge `WWW-Authenticate` parsing), `MPP.BodyDigest`, `MPP.Amount` (parse_units / with_base_units / parse_dollar_amount). Eight new RFC 9457 session error types added under `paymentauth.org/problems/session/`. EVM integration tests against Sepolia validate real RPC round-trips for both ERC-20 and native-ETH paths.

**Breaking:** `MPP.Amount.parse_dollar_amount/2` now requires callers to supply `decimals` explicitly (previously a single-arg form inferred it from currency). Neither mppx nor mpp-rs maintain a currency-to-decimals table; implicit inference was a correctness risk.

**Scope decision:** proxy/gateway functionality scoped out to a separate `mpp_proxy` package. The `mpp` library focuses on protocol correctness; the BEAM-native payment gateway is a separate product surface.

Dependency bumps: quickbeam 0.8.1 → 0.10.0, oxc 0.5.4 → 0.7.2, ex_dna 1.2.2 → 1.3.0, credo back to hex `~> 1.7` (upstream shipped the Elixir 1.20-rc multi-line sigil fix).

## [0.3.0] - 2026-04-03

Generic EVM payment method and the `onchain_tempo` extraction. `MPP.Methods.EVM` verifies hash-only credentials on any EVM chain (Ethereum, Base, Polygon, Arbitrum, …) — ERC-20 transfers via Transfer event log parsing, native ETH via tx value/recipient matching. Tempo chain primitives moved out of MPP into the standalone `onchain_tempo` Hex package; MPP delegates chain ops and keeps only the payment-protocol surface (dedup store, eth_call simulation, RFC 9457 error wrapping). `mix mpp.demo` ships an interactive Bandit server on port 4402 with a toy `demo-token` method and a pre-computed valid credential in the startup banner — zero-friction first experience. Read-only live-protocol integration tests against `mpp.dev/api/ping/paid` validate parser compatibility with the reference server. `MPP.Tempo.Store` moduledoc gained deployment-topology guidance (`ConCacheStore` for single-node / sticky routing; shared backend otherwise, with `fly-replay` as a worked example).

## [0.2.0] - 2026-03-28

The Tempo payment method (`MPP.Methods.Tempo`) — on-chain TIP-20 transfer verification with both `type="hash"` (client-broadcast) and `type="transaction"` (server-broadcast) credential paths. `transferWithMemo(address,uint256,bytes32)` matching enforced when `methodDetails.memo` is configured. Server-side fee sponsorship via 0x78 domain signing with whitelisted call-scope validation matching mppx's four allowed selector patterns. Optimistic broadcast mode (`wait_for_confirmation: false`) simulates the payment call via `eth_call`, broadcasts asynchronously, and returns an optimistic receipt without waiting for inclusion. `MPP.Tempo.Store` behaviour adds pluggable replay protection with `get`/`put` + optional atomic `check_and_mark/2`; built-in `MPP.Tempo.ConCacheStore` provides ETS-backed TTL dedup. `MPP.Plug`'s `:methods` option enables multi-method 402 endpoints with per-method pricing. All public functions gain Descripex `api()` annotations with `MPP.describe/0-2` progressive discovery and `mix mpp.manifest` for JSON API contract export. Bug fixes covered the TransferWithMemo `memo` indexed-topic discovery (via real Moderato receipts), v-value normalization for ox/tempo SDK interop, hash-path dedup ordering to avoid burning hashes on transient RPC failures, and crash protection in post-broadcast store paths.

## [0.1.0] - 2026-03-25

First public release. Core protocol — HMAC-SHA256-bound Challenge, Credential, Receipt, Headers (WWW-Authenticate / Authorization / Payment-Receipt), and RFC 9457 problem types under `paymentauth.org/problems/`. `MPP.Methods.Stripe` verifies PaymentIntents via SPT with idempotency, analytics metadata, and `Req.Test` mockability. `MPP.Plug` mounts in any Phoenix or Plug router with per-route pricing and explicit credential configuration — no `Application.get_env`, no ENV fallback.
