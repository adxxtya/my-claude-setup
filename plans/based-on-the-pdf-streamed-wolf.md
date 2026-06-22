# Right Supplements — Full Platform Build Plan (from Proposal PDF)

> **For agentic workers (READ FIRST):** This is the single source of truth for building the
> Right Supplements platform described in `Right_Supplements_Platform_Development_Proposal.pdf`.
> Execute milestone-by-milestone, phase-by-phase, top to bottom. Each phase lists the exact
> Convex tables, function signatures, frontend files, third-party wiring, and acceptance criteria
> so you do **not** have to guess. Use `superpowers:executing-plans` or
> `superpowers:subagent-driven-development` to run it. Mark `- [ ]` items as you go.
>
> **IMPORTANT — make this durable for cloud agents:** During execution, copy this file to
> `docs/plans/right-supplements-full-build.md` in the repo and commit it, so every future cloud
> session has it in-tree. (The planner can only write to the `.claude/plans` path; the executor
> must do the in-repo copy in Milestone 1, Phase 0.)

---

## Context — why this plan exists

The repo today is **"Right Supplements"** (formerly MediSmart): an Expo (Android) React Native app
backed entirely by **Convex**, with a Node scraper service under `backend/`. It already ships a
meaningful slice of Milestone 1: auth, product search (OpenFDA), barcode scan (OpenFDA + Open Food
Facts), Gemini AI consult, scraped price catalog, basic orders, search analytics, supplement
regimens + local notifications, and a starter admin module.

The proposal scopes a **complete health + supplement ecosystem** delivered across **4 sequential
milestones (June 25 → July 30, 2026)**:

1. **M1 — Core product infrastructure** (mobile app + admin + backend): marketplace aggregation,
   barcode, native commerce w/ real payments, AI health intelligence, AI reminders, order tracking.
2. **M2 — Nutritionist ecosystem**: nutritionist app, in-app video/voice consults, prescriptions.
3. **M3 — Web platform**: Next.js storefront + full admin dashboard on the shared Convex backend, SEO.
4. **M4 — Retention & gamification**: streaks, badges, leaderboards, challenges, referrals, loyalty.

**Outcome:** three apps (user mobile, nutritionist mobile, admin web) + a public website, all on
one Convex backend, with payments, consults, AI, and retention live.

### Decisions locked (procurement-affecting)
- **Market:** India (INR) → Razorpay (payments), MSG91 (OTP SMS), Shiprocket (shipping).
- **Consults:** Embedded video/voice SDK → **Daily.co** (generous free tier).
- **Web + Admin:** **Next.js** (two apps) reusing the **same Convex** backend, deployed on Vercel.
- **Provider posture:** **Free-tier / cheapest first** — maximize free tiers, pay only where
  reliability is non-negotiable (payments, OTP).

---

## PROCUREMENT — third-party services to obtain (give these to the client now)

Get accounts/keys for these **before** the milestone that needs them. "Needed by" = earliest phase.
All keys go into **Convex env** (`npx convex env set NAME value`) unless marked client-public
(`EXPO_PUBLIC_*` / `NEXT_PUBLIC_*`). Never commit secrets.

| # | Service | Purpose | Free tier (India) | Needed by | Env var(s) |
|---|---------|---------|-------------------|-----------|------------|
| 1 | **Razorpay** | Card/UPI/wallet payments, refunds, webhooks | Test mode free; ~2% live | M1-P4 | `RAZORPAY_KEY_ID` (public), `RAZORPAY_KEY_SECRET`, `RAZORPAY_WEBHOOK_SECRET` |
| 2 | **MSG91** | Phone OTP (SMS) for India sign-in | Trial credits; cheap SMS | M1-P1 | `MSG91_AUTH_KEY`, `MSG91_OTP_TEMPLATE_ID`, `MSG91_SENDER_ID` |
| 3 | **Resend** | Transactional email (orders, invoices, shipping) | 3k emails/mo, 100/day free | M1-P6 | `RESEND_API_KEY`, `RESEND_FROM_EMAIL` |
| 4 | **Expo Push (EAS)** | Remote push notifications (reminders, order/consult) | Free | M1-P5 | uses Expo project; store `expoPushToken` per device in DB |
| 5 | **Daily.co** | In-app video/voice consults (rooms, recordings) | 10k participant-min/mo free | M2-P2 | `DAILY_API_KEY`, `DAILY_DOMAIN` |
| 6 | **Google Cloud Vision** *(or reuse Gemini vision)* | Blood-report OCR → text/biomarkers | 1k units/mo free | M1-P3 | `GCP_VISION_API_KEY` *(or none — Gemini key already set)* |
| 7 | **Gemini API** | AI health analysis, recs, OCR fallback, reminder timing | already configured | (live) | `GEMINI_API_KEY` *(already set in Convex)* |
| 8 | **Shiprocket** | Shipping rates, label/AWB, tracking webhooks (India) | Free signup; pay per shipment | M1-P6 | `SHIPROCKET_EMAIL`, `SHIPROCKET_PASSWORD` (token fetched at runtime) |
| 9 | **UPCitemdb / Barcode Lookup** | Barcode → product when OpenFDA/OFF miss | UPCitemdb trial 100/day free | M1-P2 | `UPCITEMDB_API_KEY` |
| 10 | **SerpApi or ScraperAPI** | Robust marketplace price scraping (Amazon/1mg/Zepto/Blinkit) | SerpApi 100/mo; ScraperAPI 1k/mo free | M1-P1 | `SCRAPER_API_KEY` (used by `backend/`) |
| 11 | **Convex File Storage** | Store uploaded blood reports, product/prescription images | Included in Convex | M1-P3 | none (built-in) |
| 12 | **Sentry** | Error monitoring (mobile + web + Convex) | 5k events/mo free | M3-P3 | `SENTRY_DSN` (+ `EXPO_PUBLIC_SENTRY_DSN`, `NEXT_PUBLIC_SENTRY_DSN`) |
| 13 | **PostHog** | Product analytics (DAU/MAU, funnels, retention) | 1M events/mo free | M1-P7 | `EXPO_PUBLIC_POSTHOG_KEY`, `NEXT_PUBLIC_POSTHOG_KEY` |
| 14 | **Vercel** | Host Next.js storefront + admin | Hobby free | M3-P1 | project-linked; Convex URL as `NEXT_PUBLIC_CONVEX_URL` |
| 15 | **Drug-interaction data** — NIH **RxNorm + ONCHigh / NLM Interaction** (free public APIs) | Drug↔supplement interaction checks | Free public API | M1-P3 | none (public) |

**Notes on free-tier posture:** OCR uses **Gemini vision first** (already paid for) and only falls
back to GCP Vision if quality is poor — item #6 may be skippable. Drug interactions use the free NLM
APIs (#15) before any paid DB. Daily.co + Razorpay + MSG91 are the three where we accept metered cost.

---

## Architecture (target end-state)

```
┌─────────────────────────── Convex (single backend) ───────────────────────────┐
│  Auth (@convex-dev/auth: password + phone OTP via MSG91 + Google)               │
│  DB tables: users, products, catalog, marketplace, orders, addresses, cart,     │
│    payments, shipments, health_reports, biomarkers, recommendations,            │
│    regimens, regimen_times, reminders, dose_logs, nutritionists, consultations, │
│    prescriptions, gamification (streaks/badges/points/referrals), notifications,│
│    activity, search_queries, admin_audit                                        │
│  Actions: scraping orchestration, payments (Razorpay), email (Resend),          │
│    OCR+AI (Gemini/Vision), interactions (NLM), shipping (Shiprocket),           │
│    video rooms (Daily), push (Expo), cron jobs (reminders, scrape, abandoned)   │
│  HTTP routes: webhooks (Razorpay, Shiprocket, Daily, MSG91 DLR)                 │
└──────────────┬───────────────┬────────────────┬───────────────┬───────────────┘
       Expo user app   Expo nutritionist app   Next.js storefront   Next.js admin
       (frontend/)     (nutritionist-app/)     (web/)               (admin/)
                                                         ▲
                                    backend/ (Node scraper service → writes catalog)
```

- **Monorepo layout (target):** `convex/`, `frontend/` (user app, exists), `nutritionist-app/`
  (new Expo app, M2), `web/` (Next.js storefront, M3), `admin/` (Next.js admin, M3),
  `backend/` (scraper, exists). All JS/TS apps import generated Convex client.
- **Two Convex deployments** stay as-is: dev `majestic-anteater-468`, prod `beaming-vulture-223`.

---

## Conventions for every phase
- **Read `convex/_generated/ai/guidelines.md` before writing any Convex code** (project rule).
- Convex code: new tables → add to `convex/schema.ts` with indexes; one domain file per feature
  (e.g. `convex/payments.ts`). Validate args with `v.*`. Never trust client for price/total —
  recompute server-side. Webhooks verify signatures in `convex/http.ts`.
- Frontend: match existing patterns in `frontend/constants/theme.ts`, `components/*Card.tsx`,
  screens under `app/`. Immutable state. Files 200–400 lines.
- After each phase: `npx convex dev --once` (0 errors), `tsc --noEmit` in each app (0 errors),
  run the phase's acceptance test, then commit `feat: <phase>`.
- Secrets: `npx convex env set`. Client-public only via `EXPO_PUBLIC_*` / `NEXT_PUBLIC_*`.
- Review gates (per global CLAUDE.md): after auth/payment/consult code, dispatch `red-team` +
  `adversarial-coach` + `integration-enforcer`. Tests are integration-first.

---

## Execution tooling — use skills, MCP servers & agents freely; ask the user when blocked

The executor is **encouraged to use any available skill, MCP server, or agent** wherever it makes
execution smoother — not just the ones named in a phase. Reach for them proactively.

**Skills** (invoke via the Skill tool):
- `superpowers:executing-plans` / `superpowers:subagent-driven-development` — drive this plan.
- `superpowers:test-driven-development`, `superpowers:systematic-debugging`,
  `superpowers:verification-before-completion` — per phase.
- `context7` / `context7-mcp` — fetch **current** docs for any library/SDK/API before integrating
  (Razorpay, MSG91, Resend, Shiprocket, Daily.co, Expo, Convex, Next.js, shadcn) — do not code SDK
  calls from memory.
- `frontend-design` / `impeccable` / `taste-skill` / `emil-design-eng` / `motion-framer` — UI work
  on mobile + web/admin.
- `vercel:*` skills (deploy, env, nextjs, shadcn, ai-sdk) — M3 web/admin + deploys.
- `stripe:*` skills only as **payment-integration reference**; actual gateway is Razorpay.
- `verify`, `run`, `code-review`, `security-review` — gates before "done".

**MCP servers:**
- **context7** — library docs (primary, before WebSearch).
- **github** — branches, PRs, issues for each milestone/phase.
- **stripe / vercel / figma / stitch** MCPs — use where relevant (Vercel provisioning in M3,
  design import if mockups exist).

**Agents** (dispatch via Agent tool, per global CLAUDE.md routing): `architect`, `spec-interviewer`,
`ui-architect`, `design-critic`, `red-team`, `adversarial-coach`, `constitutional-reviewer`,
`integration-enforcer`, `hypothesis-tester`, `test-authenticator`, `researcher`. Dispatch review
agents in parallel after each significant change.

**When to STOP and ask the user (use AskUserQuestion / pause):**
1. **Any third-party credential/key is missing** — do not stub or fake it; ask the user to procure +
   paste the key (then `npx convex env set`). Block the phase, continue other independent work.
2. **A provider needs account-side setup only the user can do** — Razorpay KYC/live mode, MSG91 OTP
   template + sender ID approval, Shiprocket pickup address, Daily.co domain, Vercel project link,
   verified email domain for Resend, Expo/EAS project + push credentials, Google OAuth client.
3. **A real-world value is required** — business GST/tax %, shipping origin pincode, return policy
   text, nutritionist session price, brand/legal copy, support email/phone.
4. **A product decision is ambiguous** and not resolvable from this plan or the code — ask, don't guess.
5. **A destructive or outward-facing action** — prod deploy, switching Convex to prod, sending real
   emails/SMS, going live on payments — confirm with the user first.

Default: keep momentum on anything self-contained; surface a short, specific ask the moment an
external input is the blocker, and note in the relevant `- [ ]` item that it is "blocked: awaiting X".

---

## Engineering foundations (industry-standard — set up at M1 start, before features)

Do these in **M1 Phase 0** (they pay off across all milestones; retrofitting later is expensive):
- [ ] **Monorepo tooling:** adopt npm/pnpm workspaces (+ optional Turborepo) so `convex/`, `frontend/`,
      `nutritionist-app/`, `web/`, `admin/` share a `packages/` for Convex client types, a **shared
      design system** (tokens + primitives), and shared validators. Avoids divergent UI across 4 apps.
- [ ] **Environments:** formalize **dev / staging / prod** Convex deployments (a staging deployment is
      missing today — only dev + prod). Never test against prod.
- [ ] **CI/CD:** GitHub Actions — on PR: `tsc --noEmit` (all apps), lint (biome), tests, `convex
      deploy --dry-run`/codegen check. On main: deploy Convex + Vercel previews. Block merge on red.
- [ ] **Error monitoring early:** wire **Sentry** in M1 (not M3) across Expo + Convex so you debug the
      hard integrations (payments/OCR/webhooks) with real traces from day one.
- [ ] **Secrets & config:** all secrets in Convex env / Vercel env; `.env.example` per app; never
      commit secrets; document the full var list (Procurement table).
- [ ] **Structured logging** in Convex actions (esp. webhooks/payments) — no PII in logs.
- [ ] **Data migrations:** define a Convex migration pattern (mutations to backfill on schema change)
      since several existing tables get new required fields.
- [ ] **Release pipeline (mobile):** EAS Build + EAS Submit for the user app (and nutritionist app in
      M2); set Android package + store listing track. **Feature flags** (simple Convex-backed) so
      half-done features can merge dark.
- [ ] **Accessibility & i18n** baseline in the shared design system (labels, contrast, font scaling).

## Compliance, safety & legal (non-negotiable for a health + payments product)

- [ ] **India DPDP Act 2023:** explicit consent capture before collecting health data; purpose
      limitation; data-principal rights → build **export-my-data** and **delete-my-account** flows;
      breach-notification runbook; documented retention/deletion policy.
- [ ] **Health-data access control:** every read of `health_reports`/`biomarkers` is owner-only;
      nutritionist access ONLY via an active, time-bound consult with explicit user consent; **log
      every access**. (Tested via IDOR acceptance in M1-P3.)
- [ ] **Medical-safety guardrails:** prominent "informational, not medical advice" disclaimer on all
      AI health + dosage screens; human-in-the-loop biomarker confirmation (M1-P3); unit validation;
      cumulative-dose upper-limit checks; log every recommendation shown.
- [ ] **Payments:** no card data ever stored (Razorpay-hosted); webhook signature + idempotency;
      refund authorization; this keeps PCI scope minimal (SAQ-A).
- [ ] **Legal pages:** Terms, Privacy Policy, Refund/Return Policy, Shipping Policy, medical
      disclaimer — required by Razorpay onboarding AND app stores. (Client provides copy.)
- [ ] **Rate limiting** on all public/unauthed actions (OTP, search) to control cost + abuse.

---

# MILESTONE 1 — Core Product Infrastructure (target June 25)

Goal: complete user mobile app + admin module + production-ready backend covering marketplace,
barcode, native commerce with **real payments**, AI health intelligence, AI reminders, order
tracking + email. Builds on what exists; gaps are explicitly called out.

### Phase 0 — Repo prep & durability
- [ ] Copy this plan to `docs/plans/right-supplements-full-build.md`; commit.
- [ ] Confirm Convex dev runs: `npx convex dev --once` → 0 errors.
- [ ] Confirm Expo app boots: `cd frontend && npx expo start --android`.
- [ ] Add `.env.example` files documenting every env var from the Procurement table (names only).

### Phase 1 — Authn/Authz retrofit + phone OTP + roles  *(needs: MSG91)*
**Why:** proposal needs verified users + roles; **AND the existing backend is currently unprotected**
(adversarial review found `convex/admin.ts` functions have NO auth → any client can self-promote to
admin / delete users). Authz must be fixed FIRST, before any new feature.

**P0 — Authz retrofit (do before anything else):**
- [ ] Create `convex/lib/auth.ts` helpers: `requireUser(ctx)` (returns authed userId or throws),
      `requireAdmin(ctx)`, `requireRole(ctx, role)`. Every query/mutation derives `userId` from
      `ctx.auth` — **never** trust a `userId` arg.
- [ ] Audit **every existing Convex function** (`admin.ts`, `orders`, `regimens.ts`, `activity.ts`,
      `users.ts`, `marketplace.ts`, etc.) and apply the right guard. Mark internal-only functions
      `internalMutation`/`internalQuery` so they're not client-callable.
- [ ] **Role hardening:** a single audited mutation owns role changes. Forbid self-elevation; forbid
      demoting the last admin; remove `role`/`status` writes from any generic `updateUser`. Write an
      `admin_audit` row on every change.

**Phone OTP + profile:**
- [ ] `convex/auth.ts` + `convex/otp.ts`: action `sendOtp({phone})` → MSG91; `verifyOtp({phone,code})`.
      Store in `phone_otp{phone, codeHash, expiresAt, attempts, sends}` table. **Abuse controls:**
      TTL 5 min; verify-attempt cap (5 → lock); per-phone send cap (5/hr); **per-IP + per-device send
      cap** (toll-fraud / SMS-bomb defense); resend cooldown 30s w/ backoff; hash the code at rest.
- [ ] `convex/http.ts`: MSG91 DLR webhook (delivery receipts) — log only.
- [ ] Add `timezone` (IANA) to `users` (needed by reminders P5). `convex/users.ts`: `getMe`,
      `updateProfile`.
- [ ] Frontend `app/(auth)/sign-in.tsx`: phone+OTP UI (request → enter, resend w/ cooldown).
- [ ] **Acceptance:** (1) a non-admin calling any `admin.ts` fn or the role mutation is rejected;
      (2) self-elevation rejected; (3) sign in via real phone OTP works; (4) 100 OTP sends across
      phones from one IP get throttled; (5) 6 wrong codes lock the attempt.
- [ ] **Review:** `red-team` (auth/authz) + `adversarial-coach` + `integration-enforcer`.

### Phase 2 — Marketplace aggregation + barcode completeness  *(needs: SerpApi/ScraperAPI, UPCitemdb)*
**Why:** unify official API + scraped + native inventory into one discovery surface; close barcode gaps.
- [ ] `backend/src/scrapers/index.ts` (exists, modified): finalize multi-source scraping
      (Amazon, 1mg, Zepto, Blinkit) via `SCRAPER_API_KEY`; normalize → write `catalog` table
      (schema already present). Add dedup/matching by `normalizedName` + unit; scheduler.
- [ ] `convex/catalog.ts`: queries `listByCategory`, `searchCatalog`, `getProductSources(name)`
      returning per-platform price/availability for comparison.
- [ ] `convex/products.ts` (exists): add **UPCitemdb fallback** in `lookupBarcode` after OpenFDA +
      Open Food Facts miss. Add `searchFallback` already implied by proposal (barcode→name search).
- [ ] **Unified discovery** queries: merge `products` (FDA/OFF), `catalog` (scraped), `marketplace`
      (native) into one shape `{name, source, price?, platforms[]}`; add `favorites`, `wishlist`,
      `recently_viewed` tables (per user) + queries/mutations.
- [ ] **Price history** (proposal asks for it): append-only `price_history{normalizedName, platform,
      price, scrapedAt}` written each scrape (don't overwrite). Powers the compare-screen history chart.
- [ ] **Reviews & ratings** (proposal 1A): `reviews{userId, productKey, rating, text, status,
      createdAt}` + aggregate rating per product + admin moderation. *(Candidate fast-follow — see
      Scope section; if cut, get client sign-off.)*
- [ ] **Catalog resilience:** add staleness TTL + per-platform `scraper_health{platform, lastOkAt,
      lastError, status}`; degrade gracefully (show last-known price + "as of" timestamp), cap scrape
      volume to the SerpApi/ScraperAPI free tier, never block checkout on a live scrape.
- [ ] Frontend: `app/(tabs)/search.tsx` autocomplete + filters (category/brand/price/availability);
      `app/(tabs)/compare.tsx` real cross-platform comparison + price-history chart from `catalog`;
      product detail shows source tag + "best value". New: `app/wishlist.tsx`, recently-viewed on home.
- [ ] **Acceptance:** query 'vitamin d3' returns ≥1 row each from `products`, `catalog`, `marketplace`,
      each tagged with source; compare highlights the lowest price and it equals the min across rows;
      scan an EAN missed by FDA/OFF → UPCitemdb resolves it.

### Phase 3 — AI Health Intelligence  *(needs: Gemini (set), Convex storage, NLM APIs; opt GCP Vision)*
**Why:** the proposal's flagship — blood-report upload → biomarkers → deficiencies → personalized
supplement + dosage recs → drug/supplement interaction checks → trends.
- [ ] **Schema** (`convex/schema.ts`) add:
      `health_reports{userId, storageId, fileName, mimeType, reportDate, type, status, createdAt}`,
      `biomarkers{userId, reportId, name, value, unit, refLow?, refHigh?, flag(low|normal|high)}`,
      `recommendations{userId, reportId, supplement, dosage, reason, confidence, priority, createdAt}`,
      `interactions_log{userId, items[], severity, note, createdAt}`,
      `health_scores{userId, reportId, overall, nutritional, metabolic, immune, energy, createdAt}`.
- [ ] **Upload:** Convex file storage — `convex/health.ts` mutation `generateUploadUrl`, then
      `saveReport({storageId,...})`. Frontend uses `expo-image-picker`/`expo-document-picker`
      (PDF/JPG/PNG, size/type validation, progress).
- [ ] **Schema details:** numeric `confidence ∈ [0,1]` (not string); `biomarkers` indexes `by_user`,
      `by_report`; `health_reports.consentToShareWithNutritionist` flag (M2 needs it); canonical unit
      + raw unit on biomarkers; retention metadata. Indexes on every health table.
- [ ] **OCR + extraction:** action `analyzeReport(reportId)` → fetch file → **Gemini vision**
      (structured JSON) extracts biomarkers (name/value/unit/ref range) + lab/date. Fallback GCP Vision
      if low confidence. **Reject non-lab uploads** (classify first; a selfie/meme is refused). Persist
      `biomarkers` as `status: unconfirmed`.
- [ ] **SAFETY — human-in-the-loop (P0):** user must **review & edit** extracted biomarkers before any
      recommendation runs. Validate each value's unit against an allowed-unit-per-biomarker table
      (catch mg/dL vs mmol/L, decimal-shift errors). No auto-add to cart/regimen from unconfirmed data.
- [ ] **Deficiency + scoring + recs:** action `generateRecommendations(reportId)` (only on confirmed
      biomarkers) → Gemini over biomarkers + profile (age/weight/conditions) → deficiency severity,
      health scores, ranked recs w/ numeric confidence + per-biomarker dosage. **Cumulative-dose
      check** across the user's active regimens vs tolerable-upper-limits. Persist.
- [ ] **Interactions:** `checkInteractions({supplements[], meds[]})` → NLM RxNorm + interaction API →
      severity + safer-alt + timing; **food–supplement** interactions too. Persist `interactions_log`.
- [ ] **Disclaimer + audit:** every AI health screen shows a clear "informational, not medical advice;
      consult a professional" disclaimer; log every recommendation shown (`recommendations` row) and
      every health-data read (`admin_audit`/access log).
- [ ] **Trends:** query `deficiencyTrends(userId)` over historical reports. *(Predictive/seasonal/
      chronic-pattern analysis from proposal = explicit fast-follow, see Scope section — not week 1.)*
- [ ] Frontend: extend `app/(tabs)/ai.tsx` → upload, confirm/edit biomarkers, health-score cards,
      recommendation cards (→ add to regimen/cart after confirm), interaction warnings, trends chart.
- [ ] **Acceptance (fixed fixture, not "a sample"):** fixture report with Vitamin D = 12 ng/mL
      (ref 30–100) → flagged `low`, confidence ∈ [0,1]; recs only generated after biomarker confirm;
      `checkInteractions(['vitamin K'],['warfarin'])` → severity ≥ moderate; **User B cannot read User
      A's report/biomarkers** (IDOR test).
- [ ] **Review:** `red-team` (health PII / IDOR / DPDP) + `adversarial-coach`.

### Phase 4 — Native commerce: cart, checkout, payments  *(needs: Razorpay)*
**Why:** turn the existing buy/cart stubs into real PCI-compliant purchasing.
- [ ] **Server-persisted cart (P1, not optional):** `cart{userId, items[], updatedAt}` — required to
      enable abandoned-cart recovery (proposal). Drop the "client cart" alternative.
- [ ] **Schema:** `addresses{userId, label, line1, line2, city, state, pincode, phone, isDefault}`;
      `payments{orderId, userId, provider, razorpayOrderId, paymentId?, signature?, amount, currency,
      status(created|paid|failed|refunded), createdAt}`; **fix `orders`** → add `by_user` index,
      make `userId` required for native orders, add `subtotal/tax/shipping/total`, `addressId`,
      `paymentId`, **unique `idempotencyKey`**, and an **immutable price snapshot per line item**.
- [ ] **Native inventory + reservations:** add `stock`/`reserved` to native products; add
      `reservations{orderId, items[], expiresAt, status}`. Reserve at checkout-init, release on
      payment failure or expiry cron. Validate stock at checkout.
- [ ] `convex/addresses.ts`: CRUD + default + pincode validation (+ optional Shiprocket serviceability).
- [ ] `convex/payments.ts`:
      - action `createRazorpayOrder({cartId, addressId})` → **server recomputes total** from
        catalog/native prices + tax + shipping (ignore any client amount), call Razorpay Orders API.
      - `convex/http.ts` `POST /razorpay/webhook` → **verify HMAC** (`RAZORPAY_WEBHOOK_SECRET`),
        **dedupe by Razorpay `event.id`**, apply a **forward-only status state machine** (paid never
        reverts), and do order-create + payment-update **in one Convex mutation** (transactional).
        Trigger email + reservation→commit.
      - **Reconciliation cron:** poll Razorpay for `paid` payments with no local order (dropped-webhook
        / app-died case) → create the order; admin "reconcile payment" action.
      - `verifyPaymentSignature` only as a UX confirm — never the source of truth.
- [ ] Frontend: `app/cart.tsx` quantities/totals; new `app/checkout.tsx` (address + summary);
      `app/buy.tsx` Razorpay checkout (`react-native-razorpay` or WebView) → confirmation screen.
- [ ] **Acceptance (test mode):** (1) tampered client total ignored — Razorpay order amount == server
      total; (2) test card → webhook → order paid → confirmation → in history; (3) **duplicate +
      out-of-order webhooks** don't double-create or revert; (4) webhook dropped → reconciliation
      creates order within N min; (5) **two concurrent checkouts on the last unit → exactly one order**.
- [ ] **Review:** `red-team` + `constitutional-reviewer` (billing critical path).

### Phase 5 — AI reminders, nudging & dose tracking  *(needs: Expo Push)*
**Why:** upgrade current local-only notifications to scheduled + remote push + missed-dose logic +
AI-suggested timing.
- [ ] **TIMEZONE model (P0 — current schema is broken):** `regimen_times` stores bare `hour/minute`
      with no tz; Convex crons run UTC → reminders fire hours off. Add IANA `timezone` to `users`
      (done in P1), per-regimen `travelTimezone` override, and `quietHours{start,end,tz}`. The cron
      computes the **next local occurrence per user** and converts to UTC using a real tz lib
      (handles DST double-fire/skip).
- [ ] **Schema** add: `reminders{userId, regimenId, scheduledAt(UTC), status(pending|sent|taken|
      missed|skipped|deferred), channel}`, `dose_logs{userId, regimenId, takenAt, status, source}`,
      `push_tokens{userId, token, platform}`; extend `notifications` for in-app feed.
- [ ] `convex/reminders.ts` + `convex/crons.ts`: generate instances from `regimens`+`regimen_times`;
      fire due → Expo Push. **Explicit, non-contradictory rules:** quiet-hours → defer to window end
      OR drop (per user pref); catch-up only within X min and never if next dose < Y away; double-dose
      guard checks `dose_logs` for a `taken` in the window; gentle vs urgent escalation modes.
- [ ] AI: `suggestReminderSchedule(regimenId)` → Gemini proposes times from meal/sleep/work prefs
      (new `user_prefs`). *(AI-suggest + meal-detection-from-activity = candidate fast-follow.)*
- [ ] Frontend: `app/(tabs)/reminders.tsx` → mark taken/skip, missed-dose view, AI-suggest, quiet-hours
      settings, timezone/travel toggle; register `expoPushToken` on launch.
- [ ] **Acceptance (deterministic, no real push needed for core):** (1) regimen time 08:00 in
      `Asia/Kolkata`, now 07:58 IST → next due == today 08:00 IST == 02:30 UTC; (2) a DST-boundary tz
      case fires exactly once; (3) due during quiet hours → deferred per rule; (4) end-to-end: time
      2 min out → push → mark taken → logged; skip → missed + catch-up offered (within window only).

### Phase 6 — Order tracking, shipping, email & invoices  *(needs: Shiprocket, Resend)*
**Why:** close the loop from paid → packed → shipped → delivered with notifications + invoices.
- [ ] **Schema** add: `shipments{orderId, provider:"shiprocket", awb?, courier?, status, trackingUrl,
      events[], etd?, createdAt}`. Extend `orders.status` to full lifecycle
      (confirmed→processing→packed→dispatched→in_transit→out_for_delivery→delivered / returned).
- [ ] `convex/shipping.ts`: action `createShipment(orderId)` → Shiprocket auth (**cache token w/
      expiry, refresh on 401** — tokens last ~10 days), create order + AWB; query `getTracking(orderId)`.
      `convex/http.ts` `POST /shiprocket/webhook` → update shipment status + push + email (idempotent).
- [ ] `convex/email.ts`: Resend actions — `sendOrderConfirmation`, `sendShippingUpdate`,
      `sendInvoice` (HTML templates). `convex/invoices.ts`: generate invoice number + line items +
      tax breakdown; render HTML→PDF (server) or attach HTML.
- [ ] Frontend: order detail screen with status timeline + tracking link + download invoice;
      order history list (extend account tab).
- [ ] **Acceptance:** paid order → confirmation email received (Resend test) → create shipment →
      tracking status updates via webhook → shipping email sent → invoice downloadable.

### Phase 6.5 — Returns, cancellations & refunds  *(needs: Razorpay refunds, Shiprocket reverse)*
**Why:** proposal explicitly lists return request, order cancellation, refund management, return
shipping — barely covered before. This is a state machine, not a button.
- [ ] **Schema:** `returns{orderId, items[], reason, status(requested|approved|rejected|received|
      refunded), refundId?, createdAt}`. Refund state machine `created→processing→refunded/failed`.
- [ ] `convex/returns.ts`: user request (within return-window policy), admin approve/reject,
      Razorpay refund action (full + partial), Shiprocket reverse-shipment (AWB), status notifications.
      Cancellation pre-dispatch → auto-refund; post-dispatch → return flow.
- [ ] Frontend: order detail → "Cancel" (if cancellable) / "Return" (if within window) + status.
- [ ] **Acceptance:** cancel a pending order → auto-refund (test) → status `refunded`; request a return
      within window → admin approves → reverse AWB created → partial refund issued.
- [ ] **Review:** `red-team` + `constitutional-reviewer` (refund authorization).

### Phase 7 — Admin module (in-app/web-lite) + analytics  *(needs: PostHog)*
**Why:** M1 requires a functional admin surface; full Next.js admin lands in M3 but core admin
functions + analytics events ship now.
- [ ] **Soft-delete + audit (P0):** replace all hard `db.delete` in `admin.ts` with `deletedAt`
      soft-delete; **never hard-delete orders/payments/health records** (financial/health retention).
      Add `admin_audit{actorId, action, target, before, after, createdAt}` written on every admin op.
- [ ] **Split metrics by source:** revenue/AOV/conversion/orders → Convex (`orders`/`payments`);
      DAU/WAU/MAU, geo, device, app-version, session-duration, peak usage → **PostHog** (admin embeds
      PostHog; don't promise these from Convex — no `sessions` table exists). Pick one source per metric.
- [ ] `convex/admin.ts` (exists, now authz-guarded from P1): expand — KPIs, user management
      (list/search/suspend/role via the audited role mutation), order/refund management, inventory
      (native), scraper health (from P2), search analytics (`search_queries` exists). All `requireAdmin`.
- [ ] Instrument PostHog in `frontend/` (key events: view, search, scan, add_to_cart, purchase,
      consult_booked) for the analytics the admin reads.
- [ ] Minimal admin screens now (full dashboard in M3): reuse Next.js plan or a gated
      `app/(admin)/*` route group in the Expo app for quick management.
- [ ] **Acceptance:** admin can list users, suspend one, issue a Razorpay test refund, and see
      DAU/revenue numbers that match seeded data.

### M1 exit criteria
- [ ] All P1–P7 acceptance tests pass; `tsc` 0 errors across `convex/` + `frontend/`.
- [ ] Payments, OTP, push, email, OCR/AI, shipping all live in test/sandbox.
- [ ] `red-team`+`adversarial-coach`+`integration-enforcer` run on auth/payment/health code; issues fixed.

---

# MILESTONE 2 — Nutritionist Ecosystem (target July 10)  *(needs: Daily.co)*

Goal: nutritionist mobile app + in-app booking + video/voice consults + prescriptions, plus
nutritionist management in admin.

### Phase 1 — Data model + booking
- [ ] **Schema** add: `nutritionists{userId, name, bio, specialties[], credentials, photoStorageId,
      ratePerSession, rating, status(pending|approved|suspended)}`,
      `availability{nutritionistId, dayOfWeek, startMin, endMin}`,
      `consultations{userId, nutritionistId, scheduledAt, durationMin, mode(video|voice|chat),
      status(requested|confirmed|completed|cancelled), dailyRoomUrl?, dailyToken?, notes?,
      paymentId?, createdAt}`, `consult_messages{consultationId, senderId, text, createdAt}`,
      `prescriptions{consultationId, nutritionistId, userId, items[{supplement,dosage,duration,notes}],
      pdfStorageId?, createdAt}`.
- [ ] `convex/consultations.ts`: request/confirm/cancel, slot availability query, **paid booking**
      reuses `convex/payments.ts` (Razorpay) from M1-P4. Add `no_show` status; **slot-locking to
      prevent double-booking** (two users can't book one slot); cancellation-window policy +
      refund-on-cancel rules; nutritionist-initiated cancellation (full refund).
- [ ] **Acceptance:** (1) two users cannot book the same slot — exactly one succeeds; (2) book → pay →
      `confirmed`; (3) cancel within window → refund; outside window → no refund per policy.

### Phase 2 — Video/voice consults (Daily.co)
- [ ] `convex/video.ts`: action `createConsultRoom(consultationId)` → Daily REST create room +
      meeting tokens (per participant, **expiry = slot window + grace buffer** so a late start doesn't
      kill mid-call); store `dailyRoomUrl`+tokens. `convex/http.ts` `POST /daily/webhook` →
      recording/room events → mark completed/no-show.
- [ ] Frontend (user app): consult screen embeds `@daily-co/react-native-daily-js` (join/leave,
      mute, camera, in-call chat fallback to `consult_messages`).
- [ ] **Acceptance:** at slot time both parties join the same Daily room, audio+video work, leaving
      marks consult progress.

### Phase 3 — Nutritionist app  *(new Expo app `nutritionist-app/`)*
- [ ] Scaffold `nutritionist-app/` mirroring `frontend/` setup (Convex client, theme, auth with
      `role==nutritionist`). Screens: dashboard (today's consults), availability editor, consult
      room (Daily), patient view (shared health reports w/ consent), write prescription, earnings.
- [ ] `convex/prescriptions.ts`: create prescription → render PDF (storage) → notify user + email.
- [ ] Earnings: query nutritionist's completed consults × rate; admin payout view.
- [ ] **Acceptance:** nutritionist logs into their app, sees a booked consult, joins call, writes a
      prescription → user receives it in the user app + email.

### Phase 4 — Admin: nutritionist management
- [ ] `convex/admin.ts`: approve/suspend nutritionists, view consults, earnings/payouts.
- [ ] **Review:** `red-team` (consult auth, cross-user health-data access via consent).

### M2 exit criteria
- [ ] Booking→payment→video consult→prescription end-to-end passes; nutritionist app builds & runs.

---

# MILESTONE 3 — Web Platform + Full Admin (target July 20)  *(needs: Vercel, Sentry)*

Goal: Next.js public storefront (SEO) + full Next.js admin dashboard, both on the shared Convex
backend, cross-platform sync verified, production infra + monitoring.

### Phase 1 — Storefront `web/` (Next.js App Router)
- [ ] Scaffold `web/` (Next.js 15 App Router, Tailwind/shadcn). Convex React client w/
      `NEXT_PUBLIC_CONVEX_URL`. Auth via `@convex-dev/auth` web.
- [ ] Pages: home, catalog/search (SSR for SEO), product detail (SSR + metadata), cart, checkout
      (Razorpay web), account/orders, AI report upload, nutritionist booking. Reuse Convex
      functions from M1/M2 — **no backend duplication**.
- [ ] SEO: per-product metadata, sitemap, OpenGraph, structured data.
- [ ] **Acceptance:** browse + buy on web with the same account/cart/order as mobile (cross-sync).

### Phase 2 — Admin `admin/` (Next.js)
- [ ] Scaffold `admin/` (Next.js + shadcn dashboard). Gated by `role==admin`.
- [ ] Full dashboards from proposal §1G/1H: analytics/KPIs, user mgmt, orders/invoices/refunds,
      marketplace API + scraper health, inventory, nutritionist mgmt, AI system metrics, search
      analytics, revenue + nutritionist earnings. Reads existing `convex/admin.ts` (extend as needed).
- [ ] **Acceptance:** admin performs every M1/M2 admin action from the web dashboard.

### Phase 3 — Production infra + monitoring
- [ ] Deploy `web/` + `admin/` to Vercel; point Convex to **prod** deployment
      (`beaming-vulture-223`). Configure all prod env vars/secrets.
- [ ] Sentry in all apps + Convex; PostHog dashboards; uptime/alerting.
- [ ] **Acceptance:** prod URLs live, errors report to Sentry, analytics flow to PostHog.

### M3 exit criteria
- [ ] Web + admin live on Vercel against prod Convex; mobile↔web data parity verified.

---

# MILESTONE 4 — Retention & Gamification (target July 30)

Goal: streaks, health score tracking, badges, rewards, daily check-ins, progress dashboard,
leaderboards, community challenges, referrals, loyalty tiers.

### Phase 1 — Engagement core
- [ ] **Schema** add: `streaks{userId, current, longest, lastCheckIn}`,
      `points{userId, balance, lifetime}`, `points_ledger{userId, delta, reason, createdAt}`,
      `badges{userId, key, earnedAt}`, `checkins{userId, date, mood?, note?}`,
      `referrals{referrerId, refereeId, code, status, rewardedAt?}`,
      `loyalty{userId, tier, since}`, `challenges{title, goal, startsAt, endsAt}`,
      `challenge_progress{challengeId, userId, progress}`.
- [ ] `convex/gamification.ts`: award points/badges on dose-taken, check-in, purchase, consult,
      referral; streak increment + reset; loyalty tier from lifetime points; daily check-in.
- [ ] Hook into existing events: `dose_logs` (M1-P5), `orders` (M1-P4), `consultations` (M2).

### Phase 2 — Social + referral + UI
- [ ] Leaderboard query (top by points/streak, privacy-aware), community challenges join/progress.
- [ ] Referral: generate code, attribute on signup, reward both (points/discount coupon at checkout).
- [ ] Frontend: progress dashboard, streak widget, badges grid, leaderboard, challenges,
      referral share sheet, loyalty tier card; admin can create challenges.
- [ ] **Acceptance:** taking doses 3 days builds a 3-day streak + badge; referral signup credits
      both users; leaderboard ranks correctly; challenge progress updates.

### M4 / project exit criteria (proposal completion checklist)
- [ ] **Functionality:** all features operational + tested; all integrations + webhooks reliable.
- [ ] **Performance:** queries indexed; search fast; concurrent use verified; mobile + web smooth.
- [ ] **Security:** health/PII access user-scoped; payments via Razorpay (no card data stored);
      webhook signatures verified; input validation; rate limits on OTP + public actions; secrets in
      Convex env only. `red-team` final pass clean.
- [ ] **Quality:** integration tests passing; `tsc` 0 errors all apps; cross-platform parity;
      `code-review`/`adversarial-coach` done; docs updated.
- [ ] **Reliability:** Sentry + PostHog live; cron jobs (reminders/scrape/abandoned-cart) healthy;
      backup/restore tested on Convex.

---

## Scope & timeline reality (read before committing dates) — needs client sign-off

The proposal's dates are internally inconsistent (M1 "complete" June 25 = the same day the timeline
says build starts) and the full feature list is **not** achievable to production quality in 5 weeks.
Deliver in this priority order; get explicit client sign-off on the cut list.

**MUST ship (core client promise — do not cut):** authz-secured backend; aggregated discovery +
barcode; real payments with refunds/returns; single-report AI extraction→confirm→recs→interactions
(with disclaimer); reminders with correct timezone; order tracking + email/invoice; gated admin.

**Recommended fast-follow (cut from week-1 with sign-off, schedule post-M1):**
| Feature | Why deferrable | Lands |
|---|---|---|
| **Subscriptions / premium plans** (proposal 1H) | Whole recurring-billing subsystem (Razorpay Subscriptions, trials, dunning); not on core purchase path | post-M1 |
| Long-term/predictive/seasonal/chronic health analysis | Research-grade AI; needs historical data first | M4 / post-launch |
| Reviews & ratings + moderation | Not blocking purchase | M1 fast-follow |
| Batch / multi-barcode scanning | Single-scan + fallback covers the core | fast-follow |
| AI-suggested reminder timing + meal-detection-from-activity | Manual + meal-relation reminders ship first | fast-follow |
| Native pre-order | In-stock-only commerce first | fast-follow |
| "Delivery date confidence scoring" | Downgrade to ETA range | n/a |

**DECISION REQUIRED from client (executor must ask, do not silently drop):** Is **subscription /
premium-plan billing** in the launch scope or fast-follow? It is a named deliverable with major
effort — confirm before M1 estimate is final.

## Verification (end-to-end, run before declaring any milestone done)

Per global rule — show the connectivity trace + real output, never "should work":

1. **Backend:** `npx convex dev --once` → 0 errors. `npx convex run <fn>` smoke-test new actions.
2. **Type safety:** `tsc --noEmit` in `convex/`, `frontend/`, and (when present) `nutritionist-app/`,
   `web/`, `admin/` → 0 errors each.
3. **Mobile flows:** `cd frontend && npx expo start --android` → manually exercise the milestone's
   acceptance flows; capture screenshots (use `design-critic` on UI changes).
4. **Webhooks:** use provider test events (Razorpay test payment, Shiprocket status, Daily room) and
   confirm DB state changes + emails/pushes.
5. **Integration tests:** real-system tests (max 2 mocks, never mock the unit under test) for
   payments, OCR→recs, reminders, booking→consult. Tests must fail if the feature is removed.
6. **Connectivity trace** for each new feature: `ENTRY (screen/route) → Convex fn → table/external
   API → result`, plus the test name + actual output.

## Sequencing & dependencies (critical path)
- M1-P1 (auth) precedes everything user-scoped. M1-P4 (payments) is reused by M2 booking. M1-P5
  (push) reused by reminders + consult/order alerts. M1-P6 email reused everywhere. M2 video needs
  M1 payments. M3 reuses all M1/M2 Convex functions (no new backend). M4 hooks into M1/M2 events.
- Procure in this order: MSG91 + SerpApi/ScraperAPI + UPCitemdb (M1 start) → Razorpay + Resend +
  Shiprocket + Expo Push (M1 mid) → Daily.co (M2) → Vercel + Sentry (M3). PostHog early (M1-P7).

## Risks / watch-outs
- **OCR accuracy** on varied lab formats → Gemini-vision-first with GCP Vision fallback; surface
  low-confidence to user for manual correction.
- **Razorpay India KYC** can delay live mode → build + test in test mode; live key is a procurement
  blocker, not a code blocker.
- **Scraping fragility / ToS** → prefer official APIs where possible; SerpApi reduces breakage; cache
  in `catalog`; never block checkout on a live scrape.
- **Health data is sensitive** → strict per-user access checks on `health_reports`/`biomarkers`;
  nutritionist access only via explicit consult consent.
- **Daily.co free minutes** → monitor usage; tokens scoped to slot window.
