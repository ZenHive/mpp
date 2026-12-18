# MPP Roadmap

**Vision:** First Elixir implementation of the Machine Payments Protocol — HTTP 402 payment middleware that turns any Phoenix API into an agent-billable service. No accounts, no API keys. Payment is authentication.

**Completed work:** See [CHANGELOG.md](CHANGELOG.md) for finished tasks.

**Spec:** [tempoxyz/mpp-specs](https://github.com/tempoxyz/mpp-specs) | **Reference impl:** [tempoxyz/mpp-rs](https://github.com/tempoxyz/mpp-rs)

---

> **Philosophy reminder:** This is a library, not an app. Explicit credentials, no global config, no ENV fallback. Per-route pricing via Plug opts. Stateless HMAC-bound challenges.

<!-- FOCUS:BEGIN -->
**Focus phase:** 12 — Client SDK (12 of 13 done · 0 in progress)

**Last shipped:** Task 207 — x402: Tempo facilitator nonce-v1 recipient binding and facilitator resource handling, Task 208 — MPP.Challenge.same_payment?/2 for approve-then-refetch client flows on 2026-12-11

**Up next:** Task 158 — Standardize Stripe PaymentIntent analytics metadata [D:2/B:4/U:3 → Eff:1.75] 🚀
<!-- FOCUS:END -->

---

## Phase 1: Core Protocol ✅

> 8 tasks complete (v0.1.0). Challenge, Credential, Receipt, Headers, Errors, Charge intent, Method behaviour, Plug middleware.

<!-- TASKS:BEGIN phase=1 -->
| Task | Status | Notes |
|------|--------|-------|
| Task 1 | ✅ | 🎁 **core-protocol** · Challenge module [D:4/B:10/U:10 → Eff:2.5?] 🎯 |
| Task 2 | ✅ | 🎁 **core-protocol** · Credential module [D:3/B:9/U:9 → Eff:3.0?] 🎯 |
| Task 3 | ✅ | 🎁 **core-protocol** · Receipt module [D:2/B:8/U:8 → Eff:4.0?] 🎯 |
| Task 4 | ✅ | 🎁 **core-protocol** · Headers module [D:3/B:9/U:9 → Eff:3.0?] 🎯 |
| Task 5 | ✅ | 🎁 **core-protocol** · Errors module [D:2/B:7/U:7 → Eff:3.5?] 🎯 |
| Task 6 | ✅ | 🎁 **core-protocol** · ChargeRequest intent schema [D:2/B:8/U:8 → Eff:4.0?] 🎯 |
| Task 7 | ✅ | 🎁 **core-protocol** · Method behaviour [D:3/B:10/U:10 → Eff:3.33?] 🎯 |
| Task 8 | ✅ | 🎁 **core-protocol** · Plug middleware [D:5/B:10/U:10 → Eff:2.0?] 🎯 |
| Task 55 | ✅ | 🎁 **core-protocol** · Hash credential type audit + spec backfill [D:2/B:7/U:8 → Eff:3.75?] 🎯 |
| Task 103 | ✅ | 🎁 **core-protocol** · 🔒 Attach Payment-Receipt and Cache-Control: private at send time, only on successful responses, merged with the app's own directives [D:3/B:8/U:8 → Eff:2.67?] 🎯 |
| Task 105 | ✅ | 🎁 **core-protocol** · Support the `header` challenge parameter and the Payment-Authorization credential header [D:6/B:8/U:8 → Eff:1.33?] 📋 |
| Task 125 | ✅ | 🎁 **core-protocol** · Align stale Payment header cleanup with credential scheme parsing [D:3/B:4/U:4 → Eff:1.33?] 📋 |
| Task 138 | ✅ | 🎁 **testnet-funding** · Replace the per-file Tempo, Solana and XRPL funding helpers in integration tests with faucet_ex [D:3/B:5/U:7 → Eff:2.0?] 🎯 |
| Task 144 | ✅ | 🎁 **core-protocol** · Map internal and RPC failures to internal-payment-error and align problem types with the spec (mpp-rs #496/#430, #514) [D:4/B:7/U:6 → Eff:1.62?] 🚀 |
| Task 145 | ✅ | 🎁 **core-protocol** · Challenge header wire-format parity: ASCII-only escaping, Latin-1 client decoding, empty auth-params, header field, legacy opaque (mpp-rs #450/#489/#505/#453/#490, #447) [D:5/B:6/U:5 → Eff:1.1?] 📋 |
| Task 146 | ✅ | 🎁 **core-protocol** · Tighten Accept-Payment qvalue and protocol-amount grammar (mpp-rs #488, #485) [D:3/B:4/U:4 → Eff:1.33?] 📋 |
| Task 151 `[P]` | ✅ | 🎁 **core-protocol** · Map remaining method infrastructure failures to internal-payment-error [D:5/B:7/U:6 → Eff:1.3?] 📋 |
| Task 152 `[P]` | ✅ | 🎁 **core-protocol** · Map the remaining store and redeem failures to internal-payment-error [D:3/B:6/U:5 → Eff:1.83?] 🚀 |
| Task 154 `[P]` | ✅ | 🎁 **core-protocol** · Map Tempo subscription infrastructure failures to internal-payment-error [D:3/B:6/U:5 → Eff:1.83?] 🚀 |
| Task 155 `[P]` | ✅ | 🎁 **core-protocol** · Make the opt-in and Tempo chain mutants fail on their security assertions [D:3/B:5/U:3 → Eff:1.33?] 📋 |
| Task 156 `[P]` | ✅ | 🎁 **core-protocol** · Answer replayed credentials with invalid-challenge and stop the client from paying again [D:3/B:6/U:5 → Eff:1.83?] 🚀 |
| Task 157 `[P]` | ✅ | 🎁 **core-protocol** · Expose the verified payer on payment success [D:2/B:5/U:3 → Eff:2.0?] 🎯 |
| Task 158 `[P]` | ⬜ | 🎁 **stripe** · Standardize Stripe PaymentIntent analytics metadata [D:2/B:4/U:3 → Eff:1.75?] 🚀 |
| Task 159 `[P]` | ✅ | 🎁 **client-sdk** · Tempo client provider: spending caps, expiry rounding and MACH gas token [D:4/B:6/U:4 → Eff:1.25?] 📋 |
| Task 160 `[P]` | ✅ | 🎁 **core-protocol** · Raise the credential token cap to the reference SDKs' 64 KiB [D:1/B:4/U:4 → Eff:4.0?] 🎯 |
| Task 161 `[P]` | ⬜ | 🎁 **tempo** · Accept sponsored Tempo swaps that acquire only the shortfall [D:2/B:4/U:3 → Eff:1.75?] 🚀 |
| Task 162 | ✅ | 🎁 **tempo** · Recover confirmed Tempo charges after ambiguous broadcast errors [D:4/B:6/U:4 → Eff:1.25?] 📋 |
| Task 163 `[P]` | ⛔ | 🎁 **mcp** · MCP client pays the next supported challenge when the preferred one fails [D:2/B:3/U:2 → Eff:1.25?] 📋 |
| Task 164 | ✅ | 🎁 **core-protocol** · Randomize challenge issuance and optionally bind challenges to routes [D:4/B:7/U:8 → Eff:1.88?] 🚀 |
| Task 165 | ⬜ | 🎁 **solana** · Implement the solana/subscription intent [D:7/B:4/U:2 → Eff:0.43?] ⚠️ |
| Task 166 | 🔶 | 🎁 **evm** · Track the EIP-3009 challenge nonce framing divergence between mppx and the EVM spec [D:2/B:3/U:2 → Eff:1.25?] 📋 ⛔ waits on draft-evm-charge changing its EIP-3009 nonce derivation (tempoxyz/mpp-specs) |
| Task 167 | ⬜ | 🎁 **session** · Session server accounting features from mppx [D:6/B:3/U:1 → Eff:0.33?] ⚠️ |
| Task 168 `[P]` | ✅ | 🎁 **client-sdk** · Harden Tempo client proof signing (see private advisory GHSA-f382-x4g8-jg9q) [D:4/B:8/U:9 → Eff:2.12?] 🎯 |
| Task 169 | ✅ | 🎁 **session** · Harden session voucher and metering acceptance (see private advisory GHSA-fqv7-fp33-2mxq) [D:6/B:8/U:9 → Eff:1.42?] 📋 |
| Task 170 | ✅ | 🎁 **session** · Harden cooperative session close authorization (see private advisory GHSA-2grw-xqfc-q2x9) [D:5/B:7/U:8 → Eff:1.5?] 🚀 |
| Task 171 `[P]` | ✅ | 🎁 **transport-ws** · Harden WebSocket client payment retry (see private advisory GHSA-4rf9-cqhr-4924) [D:3/B:7/U:8 → Eff:2.5?] 🎯 |
| Task 172 `[P]` | ✅ | 🎁 **utilities** · Accept RFC 9530 digest forms in BodyDigest.verify [D:2/B:5/U:4 → Eff:2.25?] 🎯 |
| Task 173 `[P]` | ✅ | 🎁 **client-sdk** · Honor a caller-set Accept-Payment header in MPP.Client.Req challenge selection [D:3/B:4/U:3 → Eff:1.17?] 📋 |
| Task 174 `[P]` | ✅ | 🎁 **core-protocol** · Accept custom challenge intent values on the client parser [D:2/B:3/U:2 → Eff:1.25?] 📋 |
| Task 175 `[P]` | ✅ | 🎁 **tempo** · Give hosted fee-payer requests their own Req options with redirects disabled [D:2/B:3/U:3 → Eff:1.5?] 🚀 |
| Task 176 `[P]` | ✅ | 🎁 **tempo** · Add the reference keychain-V2 proof signature as a cross-implementation vector [D:1/B:3/U:2 → Eff:2.5?] 🎯 |
| Task 177 | ✅ | 🎁 **tempo** · Simulate sponsored Tempo transactions with the fee payer signature [D:4/B:6/U:5 → Eff:1.38?] 📋 |
| Task 178 | ✅ | 🎁 **client-sdk** · Report an unknown payment outcome when the paid retry fails without a verdict [D:4/B:6/U:5 → Eff:1.38?] 📋 |
| Task 179 | ✅ | 🎁 **tempo** · Refuse the default in-node replay store on a multi-instance runtime (mppx #1249) [D:4/B:7/U:6 → Eff:1.62?] 🚀 |
| Task 180 | ✅ | 🎁 **client-sdk** · Carry the MACH funding link in insufficient-balance problems (mppx #1265, mpp-rs #712) [D:4/B:5/U:4 → Eff:1.12?] 📋 |
| Task 181 `[P]` | ⬜ | 🎁 **tempo** · Accept Tempo Zone payments on the charge method [D:8/B:5/U:3 → Eff:0.5] ⚠️ |
| Task 182 `[P]` | ⬜ | 🎁 **session** · Accept TIP-1166 configurable account vouchers on Tempo sessions [D:7/B:4/U:3 → Eff:0.5] ⚠️ |
| Task 183 `[P]` | ⬜ | 🎁 **evm** · x402 facilitator: read GET /supported and the facilitator-published payTo [D:3/B:3/U:2 → Eff:0.83] ⚠️ |
| Task 184 `[P]` | ✅ | 🎁 **core-protocol** · Read and write Payment challenge headers by the core grammar [D:5/B:6/U:5 → Eff:1.1] 📋 |
| Task 185 `[P]` | ✅ | 🎁 **core-protocol** · Core-spec request checks: one Payment credential, body digest binding, secret length at the library API [D:4/B:5/U:4 → Eff:1.12] 📋 |
| Task 186 | ✅ | 🎁 **tempo** · Tempo charge memo rules from the charge draft: memo-less pull, methodDetails.memo on the client, inclusion check before broadcast [D:5/B:4/U:3 → Eff:0.7] ⚠️ |
| Task 187 `[P]` | ✅ | 🎁 **client-sdk** · Client payment limits and budgets on the payment transports [D:5/B:6/U:4 → Eff:1.0] 📋 |
| Task 188 `[P]` | ✅ | 🎁 **transport-ws** · Bound the wait for a receipt in the WebSocket client state machine [D:3/B:4/U:3 → Eff:1.17] 📋 |
| Task 189 | ⬜ | 🎁 **evm** · x402 exact on Solana, with a solana/charge offer beside it [D:6/B:3/U:2 → Eff:0.42] ⚠️ |
| Task 190 | ⬜ | 🎁 **additional-methods** · Implement the nearintents/session intent [D:8/B:3/U:2 → Eff:0.31] ⚠️ |
| Task 191 | ⬜ | 🎁 **core-protocol** · Check the on-chain receipt before reporting a failed Tempo simulation as retryable [D:4/B:5/U:4 → Eff:1.12] 📋 |
| Task 192 | ⬜ | 🎁 **core-protocol** · 🐛 Emit the receipt telemetry event only for an accepted payment, with the receipt's own fields [D:3/B:5/U:4 → Eff:1.5] 🚀 |
| Task 193 | ⬜ | 🎁 **core-protocol** · Hand the protected handler one accepted-payment value with the payment's authoritative terms [D:4/B:6/U:5 → Eff:1.38] 📋 |
| Task 194 | ⬜ | 🎁 **core-protocol** · Optional payment sink called synchronously wherever a payment is accepted [D:6/B:6/U:4 → Eff:0.83] ⚠️ |
| Task 195 | ⬜ | 🎁 **tempo** · Tie Tempo charge settlement to the signed transaction's own hash and to a challenge [D:4/B:3/U:2 → Eff:0.62] ⚠️ |
| Task 197 | ✅ | 🎁 **core-protocol** · Port the three private hardening items from the 2026-12-09 upstream sweep [D:5/B:8/U:7 → Eff:1.5] 🚀 |
| Task 199 | ✅ | 🎁 **core-protocol** · Per-request body digest route option [D:6/B:7/U:6 → Eff:1.08] 📋 |
| Task 200 | ✅ | 🎁 **core-protocol** · Verify challenges with several secret keys for key rotation [D:4/B:7/U:6 → Eff:1.62] 🚀 |
| Task 201 | ✅ | 🎁 **core-protocol** · Opt-in HTTPS-only mode for servers and clients [D:3/B:6/U:5 → Eff:1.83] 🚀 |
| Task 202 | ✅ | 🎁 **core-protocol** · Match reference strictness for null credential fields and challenge parsing [D:2/B:4/U:4 → Eff:2.0] 🎯 |
| Task 203 | ✅ | 🎁 **core-protocol** · Answer 404/410 without settling when the resource is gone after a credential [D:3/B:5/U:4 → Eff:1.5] 🚀 |
| Task 209 | ✅ | 🎁 **core-protocol** · Port the private hardening items from the 2026-12-11 upstream sweep [D:6/B:7/U:6 → Eff:1.08] 📋 |
| Task 213 | ✅ | 🎁 **core-protocol** · Port the private hardening item from the 2026-12-12 upstream sweep [D:3/B:6/U:6 → Eff:2.0] 🎯 |
| Task 214 | ✅ | 🎁 **core-protocol** · Tempo fee tokens: allow OUSD by default for sponsors and fall back when the payer cannot cover gas in the charge currency [D:4/B:5/U:5 → Eff:1.25] 📋 |
| Task 215 | ⬜ | 🎁 **core-protocol** · Follow-up hardening from Tasks 157 and 159 reviews (Tempo client edge cases, session payer field, Moderato chain-pin test) [D:3/B:3/U:2 → Eff:0.83] ⚠️ |
| Task 216 `[P]` | ⬜ | 🎁 **core-protocol** · Explain payment offers and recovery in HTTP 402 Problem Details (hint) [D:3/B:4/U:4 → Eff:1.33] 📋 |
| Task 217 `[P]` | ⬜ | 🎁 **core-protocol** · Report per-challenge decline reasons when no offered challenge is payable [D:3/B:4/U:3 → Eff:1.17] 📋 |
<!-- TASKS:END -->

---

## Phase 2: Stripe Payment Method ✅

> 2 tasks complete (v0.1.0). Stripe SPT verification + integration tests against Stripe test API.

<!-- TASKS:BEGIN phase=2 -->
> 6 tasks. See [CHANGELOG.md](CHANGELOG.md#phase-2-stripe-payment-method).
<!-- TASKS:END -->

---

## Phase 3: Descripex + Local Discovery ✅

> 2 tasks complete (v0.2.0). `api()` annotations on all public functions, `MPP.describe/0-2`, and `mix mpp.manifest` for local discovery/manifest generation.

<!-- TASKS:BEGIN phase=3 -->
| Task | Status | Notes |
|------|--------|-------|
| Task 11 | ✅ | 🎁 **descripex** · Descripex annotations [D:3/B:7/U:8 → Eff:2.5?] 🎯 |
| Task 12 | ✅ | 🎁 **descripex** · mix mpp.manifest [D:2/B:6/U:7 → Eff:3.25?] 🎯 |
| Task 42 `[P]` | ✅ | 🎁 **discovery** · OpenAPI discovery document generation [D:4/B:8/U:8 → Eff:2.0?] 🎯 |
| Task 87 `[P]` | ✅ | 🎁 **discovery** · Allow unpaid routes in MPP.Discovery.OpenApi [D:2/B:5/U:3 → Eff:2.0?] 🎯 |
| Task 100 | ✅ | 🎁 **discovery** · Accept parameters on MPP.Discovery.OpenApi routes [D:4/B:6/U:4 → Eff:1.25?] 📋 |
<!-- TASKS:END -->

---

## Phase 4: Tempo Payment Method ✅

> 8 tasks complete (v0.2.0). Hash + transaction credential paths, fee payer co-signing, optimistic broadcast, dedup store, ConCacheStore, integration tests against Moderato testnet, ox/tempo cross-validation.

<!-- TASKS:BEGIN phase=4 -->
> 9 tasks. See [CHANGELOG.md](CHANGELOG.md#phase-4-tempo-payment-method).
<!-- TASKS:END -->

---

## Phase 5: EVM Payment Method ✅

<!-- TASKS:BEGIN phase=5 -->
| Task | Status | Notes |
|------|--------|-------|
| Task 14 | ✅ | 🎁 **evm** · Generic EVM method [D:6/B:7/U:6 → Eff:1.08?] 📋 |
| Task 38 | ✅ | 🎁 **evm** · EVM credentialTypes backfill [D:3/B:7/U:8 → Eff:2.5?] 🎯 |
| Task 85 `[P]` | ✅ | 🎁 **evm** · Require chainId in EVM challenge configuration [D:3/B:7/U:8 → Eff:2.5?] 🎯 |
| Task 134 | ✅ | 🎁 **evm** · Support custom EIP-3009 settlement with a live payment-and-distribution batch example [D:6/B:7/U:6 → Eff:1.08?] 📋 |
<!-- TASKS:END -->

---

## Phase 6: Multi-Method Challenges ✅

> 1 task complete (v0.2.0). Multiple payment methods per endpoint with per-method pricing and credential routing.

<!-- TASKS:BEGIN phase=6 -->
> 2 tasks. See [CHANGELOG.md](CHANGELOG.md#phase-6-multi-method-challenges).
<!-- TASKS:END -->

---

## Phase 7: Hex Publish ✅

> v0.1.0 published to Hex (2026-03-25). v0.2.0 published (2026-03-28). v0.3.0 published (2026-04-03). v0.4.0 published (2026-04-18) — Phase 9 utilities (BodyDigest, Amount, JCS, Verifier, multi-challenge), Phase 10 session error types, Phase 11 MCP types, Phase 12 PaymentProvider behaviour.

<!-- TASKS:BEGIN phase=7 -->
> 2 tasks. See [CHANGELOG.md](CHANGELOG.md#phase-7-hex-publish).
<!-- TASKS:END -->

---

## Phase 8: Developer Experience

<!-- TASKS:BEGIN phase=8 -->
> 4 tasks. See [CHANGELOG.md](CHANGELOG.md#phase-8-developer-experience).
<!-- TASKS:END -->

---

## Phase 9: Protocol Utilities

> Cross-SDK gap analysis (2026-04-04) identified missing protocol features in mppx and mpp-rs that our library lacks. These are small, independent modules — all `[P]` parallelizable.

<!-- TASKS:BEGIN phase=9 -->
> 45 tasks. See [CHANGELOG.md](CHANGELOG.md#phase-9-protocol-utilities).
<!-- TASKS:END -->

---

## Phase 10: Session Support

> The session intent is the second major intent type (alongside charge). It enables streaming/metered payments via payment channels — clients open a channel with a deposit, present signed vouchers for ongoing access, and either party can close. Both mppx and mpp-rs have full session support.

<!-- TASKS:BEGIN phase=10 -->
| Task | Status | Notes |
|------|--------|-------|
| Task 28 | ✅ | 🎁 **session** · Session error types [D:2/B:5/U:7 → Eff:3.0?] 🎯 |
| Task 29 | ✅ | 🎁 **session** · Session intent schema [D:4/B:7/U:8 → Eff:1.88?] 🚀 |
| Task 41 | ✅ | 🎁 **session** · Tempo SessionReceipt [D:2/B:5/U:6 → Eff:2.75?] 🎯 |
| Task 30 | ✅ | 🎁 **session** · Channel state and voucher types [D:5/B:9/U:8 → Eff:1.7?] 🚀 |
| Task 31 | ✅ | 🎁 **session** · Session credential actions [D:5/B:9/U:8 → Eff:1.7?] 🚀 |
| Task 50 | ✅ | 🎁 **session** · Tempo subscriptions [D:6/B:9/U:8 → Eff:1.42?] 📋 |
| Task 90 `[P]` | ✅ | 🎁 **session** · Stripe subscription method on the shared subscription intent [D:6/B:8/U:5 → Eff:1.08?] 📋 |
| Task 91 `[P]` | ✅ | 🎁 **session** · Release Tempo subscription activation claims after failed settlement [D:6/B:8/U:7 → Eff:1.25?] 📋 |
| Task 111 | ✅ | 🎁 **session** · 🔒 Every accepted session voucher must add funds — align voucher acceptance with mpp-rs #415 [D:3/B:9/U:8 → Eff:2.83?] 🎯 |
| Task 112 | ✅ | 🎁 **session** · 🔒 Bind Tempo subscription key authorizations to the issuing challenge and accept the ox witness / admin / account tuple fields (mppx #882) [D:5/B:8/U:8 → Eff:1.6?] 🚀 |
| Task 113 | ✅ | 🎁 **tempo** · Isolate ConCache invalid-update assertions from expiry timing [D:2/B:3/U:3 → Eff:1.5?] 🚀 |
| Task 148 | ✅ | 🎁 **session** · Session parity: receipt fields, pre-broadcast open validation, and a property suite for channel invariants (mpp-rs #495, #494, #550) [D:4/B:5/U:5 → Eff:1.25?] 📋 |
| Task 212 | ✅ | 🎁 **client-sdk** · MPP.Client.Req: return the 402 unpaid when the request body cannot be sent again [D:3/B:5/U:5 → Eff:1.67] 🚀 |
<!-- TASKS:END -->

---

## Phase 11: MCP Transport

> MCP (Model Context Protocol) support enables payments over JSON-RPC — critical for AI agent economy. Independent of sessions, can be built in parallel with Phase 10. Types alone are not enough here; both reference SDKs also expose concrete server/client MCP integration points.

<!-- TASKS:BEGIN phase=11 -->
> 6 tasks. See [CHANGELOG.md](CHANGELOG.md#phase-11-mcp-transport).
<!-- TASKS:END -->

---

## Phase 12: Client SDK

> Currently we're server-only — `MPP.Plug` lets you charge for endpoints, but there's no way to make MPP-authenticated requests as a client. This phase adds the client-side SDK foundation plus built-in providers so the package is usable out of the box. mppx has `Mppx.create()` + `Fetch.from()` + built-in methods, mpp-rs has `PaymentProvider` + `PaymentExt` plus concrete providers.

<!-- TASKS:BEGIN phase=12 -->
| Task | Status | Notes |
|------|--------|-------|
| Task 33a | ✅ | 🎁 **client-sdk** · Client PaymentProvider behaviour [D:3/B:8/U:9 → Eff:2.83?] 🎯 |
| Task 33b | ✅ | 🎁 **client-sdk** · HTTP client transport [D:3/B:7/U:8 → Eff:2.5?] 🎯 |
| Task 33c | ✅ | 🎁 **client-sdk** · 🚀 **v0_13** · Payment-aware Req plugin [D:5/B:10/U:10 → Eff:2.0?] 🎯 |
| Task 33d | ✅ | 🎁 **client-sdk** · 🚀 **v0_13** · MCP client transport [D:5/B:9/U:9 → Eff:1.8?] 🚀 |
| Task 33e | ✅ | 🎁 **client-sdk** · 🚀 **v0_13** · Built-in charge providers [D:6/B:10/U:10 → Eff:1.67?] 🚀 |
| Task 47 | ⛔ | 🎁 **client-sdk** · Client challenge ordering hook [D:2/B:4/U:5 → Eff:2.25?] 🎯 |
| Task 81 | ✅ | 🎁 **client-sdk** · Add x402 v2 exact interoperability [D:9/B:9/U:9 → Eff:1.0?] 📋 |
| Task 89 `[P]` | ✅ | 🎁 **client-sdk** · Tempo client provider: machine-token charge construction [D:6/B:8/U:6 → Eff:1.17?] 📋 |
| Task 108 | ✅ | 🎁 **client-sdk** · Enforce a client-side recipient allowlist in the built-in Tempo provider (primary and split recipients) [D:3/B:6/U:6 → Eff:2.0?] 🎯 |
| Task 140 | ✅ | 🎁 **client-sdk** · Drop the x402 client resource-URL match so query-string and redirected offers stay payable (mppx #908 parity) [D:2/B:4/U:4 → Eff:2.0?] 🎯 |
| Task 150 | ✅ | 🎁 **client-sdk** · Client Tempo charge guards: cap caller-supplied valid_before at challenge expiry and honour supportedModes (mpp-rs #470, #455) [D:3/B:4/U:3 → Eff:1.17?] 📋 |
| Task 207 | ✅ | 🎁 **client-sdk** · x402: Tempo facilitator nonce-v1 recipient binding and facilitator resource handling [D:5/B:5/U:4 → Eff:0.9] ⚠️ |
| Task 208 | ✅ | 🎁 **client-sdk** · MPP.Challenge.same_payment?/2 for approve-then-refetch client flows [D:2/B:3/U:3 → Eff:1.5] 🚀 |
<!-- TASKS:END -->

---

## Phase 13: Lightning Payment Method

> Lightning has two specs: charge (one-time BOLT11 invoice) and session (prepaid streaming with deposit/topUp/close). Verification is simple: SHA256(preimage) == payment_hash. Neither mppx nor mpp-rs implement Lightning — we'd be first movers. Lightning session (Task 20) depends on session infrastructure from Phase 10.
>
> Specs: `refs/mpp-specs/specs/methods/lightning/draft-lightning-charge-00.md`, `draft-lightning-session-00.md`

<!-- TASKS:BEGIN phase=13 -->
| Task | Status | Notes |
|------|--------|-------|
| Task 19 | 🔶 | 🎁 **lightning** · Lightning charge method [D:8/B:7/U:8 → Eff:0.94?] ⚠️ ⛔ No Lightning regtest node (LND/CLN) exists on the harness host or anywhere reachable; the live-integration ACs cannot run. Unblock: provision a regtest node on ex63-eth (or Polar) and export its RPC endpoint + macaroon/rune into ~/.secrets there, then restart harness.service. |
| Task 20 | 🔶 | 🎁 **lightning** · Lightning session method [D:9/B:8/U:7 → Eff:0.83?] ⚠️ ⛔ No Lightning regtest node (LND/CLN) exists on the harness host or anywhere reachable; the live-integration ACs cannot run. Unblock: provision a regtest node on ex63-eth (or Polar) and export its RPC endpoint + macaroon/rune into ~/.secrets there, then restart harness.service. |
| Task 82 | ✅ | 🎁 **utilities** · 🔒 Mutation-grade payment credential and wire-security suite [D:6/B:10/U:9 → Eff:1.58?] 🚀 |
| Task 93 | ✅ | 🎁 **utilities** · Run the payment-security mutation campaign on a nightly cadence [D:4/B:7/U:6 → Eff:1.62?] 🚀 |
| Task 94 | ✅ | 🎁 **tempo** · Keep Tempo subscription renewal claims after ambiguous broadcast [D:4/B:8/U:7 → Eff:1.88?] 🚀 |
| Task 95 | ✅ | 🎁 **utilities** · Extend the payment-security mutant set to EIP-3009 authorization checks [D:3/B:7/U:5 → Eff:2.0?] 🎯 |
| Task 96 | ✅ | 🎁 **stripe** · Stripe subscription durable state, renewal, and cancellation [D:7/B:8/U:5 → Eff:0.93?] ⚠️ |
| Task 137 | ✅ | 🎁 **tempo** · Retire the static Tempo memo option in favour of mandatory challenge-bound attribution (mppx #904 / mpp-rs #421 parity) [D:3/B:5/U:5 → Eff:1.67?] 🚀 |
| Task 139 | ✅ | 🎁 **tempo** · Recognize the MACH machine-token deployment alongside machineUSD in Tempo charge routes (mppx #902 parity) [D:4/B:6/U:6 → Eff:1.5?] 🚀 |
| Task 196 | ✅ | 🎁 **discovery** · Accept custom intents in x-payment-info discovery offers [D:2/B:4/U:4 → Eff:2.0] 🎯 |
<!-- TASKS:END -->

---

## Phase 14: Solana Payment Method

> Solana supports two modes: pull (client signs tx, server broadcasts — default) and push (client broadcasts, sends confirmed signature). Supports native SOL and SPL tokens, fee payer option, and payment splits (up to 8 recipients). Similar pattern to Tempo's on-chain verification. Neither mppx nor mpp-rs implement Solana.
>
> Spec: `refs/mpp-specs/specs/methods/solana/draft-solana-charge-00.md`

<!-- TASKS:BEGIN phase=14 -->
| Task | Status | Notes |
|------|--------|-------|
| Task 21 | ✅ | 🎁 **solana** · Solana charge method [D:6/B:9/U:9 → Eff:1.5?] 🚀 |
| Task 88 `[P]` | ✅ | 🎁 **additional-methods** · Solana confidential transfer profile [D:8/B:7/U:6 → Eff:0.81?] ⚠️ |
<!-- TASKS:END -->

---

## Phase 15: Card Payment Method

> Card is the most complex method — uses JWE-encrypted network tokens with RSA-OAEP-256 + AES-256-GCM. Requires "Client Enabler" (token provisioning) and "Server Enabler" (decryption + processing) intermediaries. Least aligned with machine-to-machine payments. Neither mppx nor mpp-rs implement Card. Defer until ecosystem demand.
>
> Spec: `refs/mpp-specs/specs/methods/card/draft-card-charge-00.md`

<!-- TASKS:BEGIN phase=15 -->
| Task | Status | Notes |
|------|--------|-------|
| Task 22 | 🔶 | 🎁 **card** · Card charge method [D:8/B:7/U:6 → Eff:0.81?] ⚠️ ⛔ No conforming MPP card Server Enabler test environment is known or accessible (2026-09-16 review checked mpp-specs and the SDKs: none named). Unblock: name a provider with a sandbox, add its credentials to ~/.secrets on the harness host, restart harness.service. |
<!-- TASKS:END -->

---

## Phase 16: Additional Payment Methods

> Methods with spec support but limited ecosystem pull. Deferred until demand or partnership surfaces.

<!-- TASKS:BEGIN phase=16 -->
| Task | Status | Notes |
|------|--------|-------|
| Task 36 | ✅ | 🎁 **additional-methods** · Stellar charge method [D:8/B:7/U:7 → Eff:0.88?] ⚠️ |
| Task 39 | ✅ | 🎁 **additional-methods** · EVM Permit2 credential path [D:8/B:8/U:8 → Eff:1.0?] 📋 |
| Task 40 | ✅ | 🎁 **additional-methods** · EVM EIP-3009 authorization credential [D:6/B:10/U:10 → Eff:1.67?] 🚀 |
| Task 51 | 🔶 | 🎁 **additional-methods** · Hedera charge method [D:8/B:7/U:7 → Eff:0.88?] ⚠️ ⛔ No Hedera testnet account: portal.hedera.com signup is an operator step. Unblock: create the account, export HEDERA_TESTNET_ACCOUNT_ID + HEDERA_TESTNET_PRIVATE_KEY in ~/.secrets on the harness host, restart harness.service. |
| Task 79 | ✅ | 🎁 **additional-methods** · Near Intents charge method [D:7/B:8/U:8 → Eff:1.14?] 📋 |
| Task 80 | ✅ | 🎁 **additional-methods** · USDC charge method: EVM and Solana direct profiles [D:7/B:8/U:8 → Eff:1.14?] 📋 |
| Task 86 | ✅ | 🎁 **additional-methods** · EVM signed-transaction credential path [D:6/B:7/U:7 → Eff:1.17?] 📋 |
| Task 109 | ✅ | 🎁 **additional-methods** · XRPL charge method [D:7/B:6/U:6 → Eff:0.86?] ⚠️ |
| Task 110 | ✅ | 🎁 **additional-methods** · XRPL session method [D:8/B:5/U:5 → Eff:0.62?] ⚠️ |
| Task 122 | ⬜ | 🎁 **additional-methods** · USDC charge method: Stacks USDCx profile [D:8/B:6/U:6 → Eff:0.75?] ⚠️ |
| Task 123 | 🔶 | 🎁 **additional-methods** · USDC charge method: Circle Gateway Transfer profile [D:8/B:7/U:7 → Eff:0.88?] ⚠️ ⛔ No Circle sandbox API key: Circle developer signup is an operator step. Unblock: export CIRCLE_SANDBOX_API_KEY in ~/.secrets on the harness host, restart harness.service. Also depends on Task 80. |
| Task 126 | ✅ | 🎁 **additional-methods** · Bring the Stellar method modules to the 95% critical-tier coverage floor [D:4/B:6/U:6 → Eff:1.5?] 🚀 |
| Task 127 | ✅ | 🎁 **additional-methods** · Gate per-module coverage for the payment-method tier so an aggregate pass cannot hide a low module [D:5/B:7/U:6 → Eff:1.3?] 📋 |
| Task 128 | ✅ | 🎁 **additional-methods** · 🔒 Reject an EVM type=transaction credential the challenge did not offer [D:2/B:5/U:5 → Eff:2.5?] 🎯 |
| Task 129 | ⛔ | 🎁 **additional-methods** · Fail the gate when a lib/ module is missing from the CLAUDE.md module map [D:4/B:6/U:5 → Eff:1.38?] 📋 |
| Task 130 | ✅ | 🎁 **additional-methods** · Settle whether the dispatch-injected Cursor rule is tracked, so delivery commits stop deleting it [D:3/B:4/U:4 → Eff:1.33?] 📋 |
| Task 131 | ⛔ | 🎁 **additional-methods** · MPP.Methods.EVM.Split: atomic fee split through a splitter contract [D:7/B:8/U:7 → Eff:1.07?] 📋 |
| Task 132 | ✅ | 🎁 **additional-methods** · Bump locked mint to 1.10.1 [D:2/B:6/U:7 → Eff:3.25?] 🎯 |
| Task 135 | ✅ | 🎁 **additional-methods** · Include x402 settlement and signing in critical coverage enforcement [D:3/B:5/U:4 → Eff:1.5?] 🚀 |
| Task 136 | ⛔ | 🎁 **additional-methods** · Make full QA freshness checks executable in isolated worktrees [D:3/B:4/U:4 → Eff:1.33?] 📋 |
| Task 141 | ✅ | 🎁 **additional-methods** · Refresh payment-security mutation evidence after integrated source changes [D:3/B:5/U:5 → Eff:1.67?] 🚀 |
| Task 142 | ✅ | 🎁 **additional-methods** · Document shipped x402, USDC and critical-coverage changes in release notes [D:1/B:2/U:3 → Eff:2.5?] 🎯 |
| Task 143 | ✅ | 🎁 **additional-methods** · Adjudicate the pending private security inbox reports [D:5/B:5/U:5 → Eff:1.0?] 📋 |
<!-- TASKS:END -->

---

## Deferred

Items identified in cross-SDK gap analysis but not worth phasing yet:

- **SSE support** — Server-Sent Events for streaming payments (`payment-receipt` + `payment-need-voucher` events). **Canonical session transport in mpp-rs and mppx** (not optional). Blocked on Tasks 30-31; escalate priority when Phase 10 work begins. [D:4/B:6/U:6 → Eff:1.5]
- **Store backends** — Redis adapter, file store. ConCache + behaviour is sufficient for now. [D:3/B:3/U:3 → Eff:1.0]
- **HTML/UI** — Browser payment helper UI and hosted-form config (mostly mppx-specific). Not relevant for library. [D:5/B:3/U:2 → Eff:0.5]

## Separate Package: mpp_proxy

Proxy/gateway functionality scoped out to a standalone `mpp_proxy` hex package (not part of this library). Both mppx and mpp-rs ship proxy as core modules — but the proxy is a **product** (payment gateway), not a library feature. Separate package keeps `mpp` focused on protocol correctness while `mpp_proxy` targets the "wrap any API → monetize it" use case. See `mpp_proxy` repo for roadmap once created.

---

## References

| Resource | What |
|----------|------|
| [ZenHive/mpp](https://github.com/ZenHive/mpp) | This repo — Elixir MPP implementation |
| [MPP Spec](https://github.com/tempoxyz/mpp-specs) | IETF draft — core protocol, intents, methods |
| [mpp-rs](https://github.com/tempoxyz/mpp-rs) | Rust reference implementation (Tower/Axum) |
| [x402 Docs](https://docs.x402.org) | Coinbase-backed on-chain payment protocol |
| [Stripe MPP Blog](https://stripe.com/blog/machine-payments-protocol) | Stripe's agent commerce vision |
| api_cache Phase 7 | First consumer — Tasks 47-51 |
