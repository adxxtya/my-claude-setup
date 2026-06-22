# ARTVEUX Platform — Rebuild to Spec (v1.6)

## Context

The repo implements the ARTVEUX Creator & Affiliate Platform spec (`ARTVEUX_Platform_Build_Spec.pdf`, §0–§17). The **backend (Convex) already matches the spec closely** — the PPV flat-halving earnings formula, affiliate attribution+dedup, 7-day window counting, contracts/buckets, manual payouts, and multi-tenant `brandId` are all present and correct (`lib/earnings.ts`, `lib/attribution.ts`, `convex/*`). The problem is the **frontend and signup flows drifted into a clone of Trybe (jointrybe.com)** — a different product. It added features that are NOT in the PDF (Discovery, Partners, Ads/Meta builder, Meta analytics, Chat, "Agency" account type, AI "Extract Brand Info", self-serve brand-tenant signup, a marketing landing page with marquees/bento/FAQ). The admin area at `/admin/dashboard` is a Trybe brand-portal shell with fake nav (`Chat`→mailto, `Ads`→deliverables, `Analytics`→dashboard, `Discovery`/`Partners` disabled), and the signup flow forks into a brand-onboarding wizard that does not exist in the spec.

**Goal:** rebuild every user-facing surface to the PDF, keep the working backend, strip the Trybe-isms, and fix the broken/wrong signup routing. Visual baseline = the supplied screenshots (clean **light theme, purple accent**, card layouts, sidebar nav, progress bars), driven by brand config. **No AI features.**

### Locked decisions (from user)
1. **Signup is creator-only.** ARTVEUX is the single pre-seeded brand; the admin (brand owner) is seeded and just logs in. Remove all self-serve brand/agency signup. Schema stays multi-tenant-ready (`brandId` everywhere) but no tenant creation in the UI.
2. **Light/purple visual** matching screenshots; accent/logo come from brand config (`--brand-*` CSS vars).
3. **Full rebuild** of all surfaces to PDF.
4. **Remove all non-PDF features.** Simplify landing to spec §5 (hero + how-it-works + Sign Up CTA).

---

## Target architecture (per PDF)

```
PUBLIC
  /                       Landing (§5): hero(brand copy) + how-it-works + Sign Up CTA
  /login                  Email+password (admin & creators share this)
  /signup                 Creator account: name, email, password
  /verify                 Email verification code
  /reset-password         Password reset
  /signup/program         Creator self-selects Program A or B  → then dashboard (pending)
  /r/[slug]               Affiliate referral 302 redirect (public, tracked)

CREATOR  (role=creator)
  /dashboard              Branches by status + programType:
                            pending  → "application under review" screen
                            suspended→ suspended screen
                            active A → PPV dashboard (§7)
                            active B → Influencer dashboard (§8)
  /deliverables           Program B upload + quota (§8)
  /affiliate              Affiliate dashboard (§9) — cross-cutting, both A & B
  /settings               Name, contact, payout details (§6)

ADMIN  (role=admin)  — single brand owner
  /admin/dashboard        Overview metrics + approval-queue summary + counting-health snapshot (§10)
  /admin/creators         List/search creators
  /admin/creators/[id]    Approve/deny; set program, rate, contract, affiliate code, payout, suspend (§6/§10)
  /admin/videos           Program A review: accept/deny + dispute view-override (§7/§10)
  /admin/deliverables     Program B review: approve/reject (§8/§10)
  /admin/conflicts        Flagged sales (code vs link attribution conflicts) (§9/§10)
  /admin/payouts          Manual payouts across all 3 earning streams; mark paid; export (§11)
  /admin/settings         Branding (§5) + Shopify integration (§9/§12) tabs (§10)
```

---

## Part A — Fix signup/onboarding flow (creator-only)

**Problem today:** `/signup` → `/verify` → `/signup/account-type` (Brand vs Creator) → brand path forks into `/signup/brand/website|details|connect` (creates a tenant, AI extract) → `/admin/dashboard`. This whole brand fork is non-spec.

**New flow:** `/signup` → `/verify` → `/signup/program` (A or B) → `/dashboard` (renders pending).

### Backend — `convex/onboarding.ts`
- **Remove** `saveBrandWebsite`, `saveBrandDetails`, `completeBrandConnect`, `skipBrandWebsite`, and the entire `intent === "brand"` branch in `setAccountIntent`.
- **Replace** `setAccountIntent` with the creator-only path only: ensure a `userMeta` row (`role:"creator"`, `status:"pending"`, `brandId:` the seeded ARTVEUX brand) and a `creatorProfiles` row exist. Drop the `accountIntent` argument/usage (field may stay in schema, unused/harmless).
- Keep `getState` but trim brand-onboarding fields it no longer needs (`brandOnboardingStep`, `accountIntent`).
- Confirm `setProgramType` (currently in `convex/users.ts`, sets `programType` + `onboardingComplete:true`) stays — this is the only step that moves a creator out of onboarding.

### Backend — seed an admin (`convex/seed.ts`, `convex/brands.ts`)
- Brand "ARTVEUX" is already seeded. **Add** an idempotent internal mutation `seedAdmin` (or extend seed) that, given the configured admin email (env `ADMIN_EMAIL`), upserts that user's `userMeta` to `role:"admin"`, `status:"active"`, `onboardingComplete:true`, `brandId:` ARTVEUX. The admin signs up once via `/signup` then is promoted by running this seed — documented in the verification section. This is how the brand owner gets `/admin` access without a self-serve brand flow.

### Frontend — routing
- **Delete** `app/(public)/signup/account-type/` and the entire `app/(public)/signup/brand/` tree (`website`, `details`, `connect`).
- `app/(public)/signup/page.tsx` → after sign-up success, `router.push("/verify?email=…")` (unchanged) then `/verify` lands on **`/signup/program`** (it already does, line ~50).
- `app/(public)/signup/program/page.tsx` — keep; it sets program and pushes `/dashboard`. Restyle to match the screenshot's two-card A/B selector.
- `lib/onboarding-paths.ts` — simplify `onboardingRedirect`: drop the `accountIntent === "brand"` branch and brand-step logic. Logic becomes: no meta → `/signup/program` after auth; `onboardingComplete && role==="admin"` → `/admin/dashboard`; `onboardingComplete` creator → `/dashboard`; no `programType` → `/signup/program`. Keep `firstNameFromState`; **delete** `suggestedBrandNameFromUrl` (AI/extraction helper).
- `components/onboarding/use-onboarding-guard.ts` — keep, now drives only the program step.

---

## Part B — Admin dashboard rebuild (§10)

Reuse the existing admin pages but replace the Trybe shell/nav and wire each to the real `convex` queries (most already exist in `convex/adminMetrics.ts`, `convex/creators.ts`, `convex/videos.ts`, `convex/contracts.ts`, `convex/payouts.ts`).

### Nav — rewrite `components/brand-portal/brand-nav-config.ts`
Replace the fake/disabled items with the real PDF set:
```
Dashboard      /admin/dashboard
Creators       /admin/creators
Videos (A)     /admin/videos
Deliverables(B)/admin/deliverables
Conflicts      /admin/conflicts
Payouts        /admin/payouts
Settings       /admin/settings
```
Remove `Chat`, `Ads`, `Analytics`, `Discovery`, `Partners`, `Integrations`-as-separate (fold Shopify into Settings tab). Keep `BrandPortalShell` look (light/purple sidebar) but rename label "Brand Portal" → "ARTVEUX Admin".

### Pages
- **`/admin/dashboard`** — overview cards from `adminMetrics.getOverview`: active creators, total qualifying views this month, total spend (CPM + retainers), affiliate sales & commission, **rough ROI** (add `roi = affiliateSales / (ppvSpend + retainerSpend + commission)` if not already returned). Add an **approval-queue summary** (counts of pending creators / pending A videos / pending B deliverables, each linking to its page) and a **counting-health snapshot** (last cron run, success/fail rate, flagged count) from `adminMetrics.getCountingHealth`.
- **`/admin/creators` + `/[id]`** — keep existing list + approval form; ensure the detail form covers all §10 controls: set program, rate (`rateCentsPerThousand`), contract/retainer, **issue affiliate code** (calls the affiliate provisioning mutation), payout details, suspend/ban.
- **`/admin/videos`** — Program A queue: accept/deny; for flagged/disputed videos, the **manual view-override** field (logged) via the existing `videos` override mutation. Show flagged videos surfaced by the counting service.
- **`/admin/deliverables`** — Program B queue: approve/reject; on approve, bucket `completedCount` increments (already in `convex/contracts.ts`).
- **`/admin/conflicts`** — list `adminMetrics.getFlaggedSales` (code+link different-affiliate conflicts).
- **`/admin/payouts`** — per-creator pending balance (sum of PPV + retainer + confirmed affiliate − paid, from `convex/payouts.ts`), mark-as-paid with amount/method/date/reference, paid history, CSV export. Enforce `minimumPayoutCents`.
- **`/admin/settings`** — two tabs: **Branding** (name, logos light/dark, colors, headline, body copy, font, domain, socials → `convex/brands.update`) and **Shopify** (store domain, admin token, webhook secret, commission %, hold days, attribution window). Drop the Trybe "Integrations" page.

---

## Part C — Creator dashboards

### `/dashboard` — branch by `status` then `programType`
- **pending** → centered "Your application is under review" card (matches screenshot empty-state style).
- **suspended** → suspended notice (settings still reachable).
- **active + Program A (PPV, §7)** — rebuild as:
  - Top stat cards: total qualifying views, earnings (paid + pending), this-period earnings, current pending balance.
  - **Paste-link submit** box (single input → `convex/videos.submit`), no account connection.
  - **Per-video table**: thumbnail, post date, platform, qualifying views, window status (counting/finalized/flagged), earnings.
  - **Views-over-time** mini-graph per video from `viewSnapshots` — render as an inline SVG sparkline (no new chart dependency) using the daily snapshot series.
  - Payout history + pending balance (`convex/payouts.getMyBalance` / `getHistory`).
- **active + Program B (Influencer, §8)** — summary on `/dashboard`: monthly quota progress per bucket (with instruction text), retainer payment status, link to `/deliverables`, plus affiliate stats summary.

### `/deliverables` (Program B, §8)
- Per-bucket progress ("3 of 3 done · 4 of 7 done — 3 remaining"), instructions shown.
- Upload flow: video file + TikTok Spark code + post URL, tag which bucket it fulfills → `convex/contracts.submitDeliverable`.
- Deliverable history with status (submitted/approved/rejected/live).

### `/affiliate` (§9, cross-cutting)
- Keep existing page; ensure all metrics: link clicks, sales generated, total order value (GMV), commission (pending + paid), **conversion rate** (= sales/clicks). Personal code(s) + link(s) with copy-to-clipboard (reuse `components/affiliate/code-copy.tsx`, `stats-card.tsx`).

### `/settings` (§6)
- Name, contact, **payout details** (manual: PayPal email / bank info), program type (read-only), assigned rate/contract (read-only).

---

## Part D — Strip non-PDF surfaces

- **Landing** (`app/(public)/page.tsx`, `components/landing/*`, `lib/landing-content.ts`): reduce to §5 — hero pulling brand `headline`/`bodyCopy`, a short 3-step "how it works", and a Sign Up CTA; minimal footer + Sign In link. **Stop using / delete**: `brand-marquee`, `creator-marquee`, `features-bento`, `use-cases`, `faq-section`, `video-quote-section`, and the audience (creators/brands/agencies) toggle in `public-nav`. Trim `landing-content.ts` to `HOW_IT_WORKS` only.
- **AI**: removed implicitly with the brand-onboarding deletion (the only "Extract Brand Info" usage). Confirm no other extraction call remains.
- **Naming**: `TrybeButton`/`trybe-*` classes are cosmetic; optional rename to brand-neutral (`BrandButton`) — low priority, can defer.

---

## Critical files

| Area | Files |
|---|---|
| Onboarding backend | `convex/onboarding.ts`, `convex/users.ts`, `convex/seed.ts`, `convex/brands.ts` |
| Onboarding routing | `lib/onboarding-paths.ts`, `components/onboarding/use-onboarding-guard.ts`, `app/(public)/signup/program/page.tsx`, `app/(public)/verify/page.tsx` |
| Delete | `app/(public)/signup/account-type/`, `app/(public)/signup/brand/**` |
| Admin shell/nav | `components/brand-portal/brand-portal-shell.tsx`, `components/brand-portal/brand-nav-config.ts` |
| Admin pages | `app/(admin)/admin/{dashboard,creators,creators/[id],videos,deliverables,conflicts,payouts,settings}/page.tsx` |
| Admin queries (reuse) | `convex/adminMetrics.ts`, `convex/creators.ts`, `convex/videos.ts`, `convex/contracts.ts`, `convex/payouts.ts`, `convex/affiliate.ts` |
| Creator pages | `app/(creator)/{dashboard,deliverables,affiliate,settings}/page.tsx`, `components/app/app-shell.tsx`, `components/affiliate/*` |
| Landing | `app/(public)/page.tsx`, `components/landing/*`, `lib/landing-content.ts` |
| Theme (keep) | `app/globals.css` (`.brand-portal` light/purple vars), `components/brand-theme.tsx` |

**Do not touch (already correct):** `lib/earnings.ts`, `lib/attribution.ts`, `lib/viewSource.ts`, `lib/publicViewFetcher.ts`, `lib/viewResolver.ts`, `convex/viewCounting.ts`, `convex/crons.ts`, `convex/http.ts` (Shopify webhooks), `convex/shopifyActions.ts`, `convex/schema.ts` (except optional unused-field cleanup).

---

## Verification (end-to-end)

1. **Start**: `npx convex dev` (one terminal) + `npm run dev` (Next). Run seed so the ARTVEUX brand + admin exist.
2. **Unit**: `npm test` — confirm `tests/lib/earnings.test.ts` (V=1.2M,R=30→25500¢) and `tests/lib/attribution.test.ts` (code>link, dedup, 30-day window) pass. These guard the money math; they must stay green.
3. **Creator onboarding**: sign up at `/signup` → verify email → land on `/signup/program` → pick Program A → `/dashboard` shows "under review". Confirm `/signup/account-type` and `/signup/brand/*` now 404.
4. **Admin**: sign in as the seeded admin → lands on `/admin/dashboard` (not the creator dashboard). Approve the pending creator (set rate + affiliate code) → creator dashboard flips to active PPV view.
5. **PPV**: as creator, paste a TikTok/Instagram URL → appears in `/admin/videos` pending → admin accepts → status `counting`, window opens; verify `viewSnapshots` populate and the per-video sparkline renders; admin view-override logs on a flagged video.
6. **Affiliate**: confirm code/link copy; POST a sample Shopify `orders/create` to the webhook (`convex/http.ts`) with the discount code and with a `note_attributes` ref → a `sales` row attributes once (dedup by `shopify_order_id`); a conflicting code+link order shows in `/admin/conflicts`.
7. **Payouts**: `/admin/payouts` shows the creator's pending balance across PPV + retainer + confirmed affiliate; mark paid → moves to paid history; `minimumPayoutCents` enforced.
8. **Type check / build**: `npx tsc --noEmit` and `npm run build` clean; no dead imports from deleted brand-onboarding / landing components.

---

## Addendum — §12 In-House View-Counting Service hardening (Artveux Affiliate Programm.pdf)

The second PDF restates the spec and stresses §12 (the scraper) as the engineering centerpiece. Orchestration is already done (daily cron, per-video poll, snapshot, freeze-on-failure, spike flag, finalize at window end, run health in `convex/viewCounting.ts` + `convex/crons.ts`). The gap is the **fetcher** `lib/publicViewFetcher.ts`: single static UA, no proxy rotation, no retry/backoff, no failure classification, parser not isolated. Build the §12 components properly behind the existing `ViewSource` interface (payout logic stays source-agnostic).

### Changes
- `lib/viewSource.ts` — extend `ViewReadResult` with `failureKind?: "blocked" | "rate_limited" | "not_found" | "region_locked" | "parse_error" | "network"`.
- `lib/scraper/userAgents.ts` (new) — pool of realistic UA + header sets; random pick per request (header spoofing).
- `lib/scraper/proxyPool.ts` (new) — round-robin proxy selection from env `SCRAPER_PROXIES` (comma-separated `http://user:pass@host:port`); empty = direct connection. Pure, unit-tested.
- `lib/scraper/platformParsers.ts` (new) — isolated, swappable per-platform parsers (tiktok / instagram / generic) extracting views (+likes/comments/shares) from HTML/JSON. Easy to update when layouts change (§12 "parser must be isolated").
- `lib/publicViewFetcher.ts` — rewrite: rotate UA/headers, optional proxy via `undici` `ProxyAgent` dispatcher, retry/backoff with jitter (3 attempts), classify failures by HTTP status (403→blocked, 429→rate_limited, 404/410→not_found, 451→region_locked, else network/parse_error). Keep `"use node"`, keep `defaultViewSource` export + `ViewSource` contract.
- `convex/viewCounting.ts` — on `failureKind === "not_found"` (video went private/deleted): freeze at last good value AND flag for admin (status `flagged`, reason), per §7. Other failures freeze silently (already done).
- `package.json` — add `undici` dependency (proxy dispatcher).
- Tests: `tests/lib/scraper.test.ts` — proxy round-robin, UA rotation non-empty, per-platform parser extraction, HTTP-status→failureKind classification.

### Verify
- `npm test` green (earnings + attribution + scraper). `next build` clean. `npx convex dev --once` deploys. Submit a link → admin accept → `pollVideo` runs without proxies (direct) and records a snapshot; with `SCRAPER_PROXIES` set it routes through a proxy.
