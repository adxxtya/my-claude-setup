# Plan: Zepto-Style Ecommerce Rebuild — "Right Supplements" Medicine Marketplace

## Context

The app currently has 5 tabs with mixed concerns: a P2P marketplace home, a separate price-compare tab, a scanner tab with hardcoded lab packages, an AI tab with hardcoded dietitian booking, and a "search" tab that's actually an account screen. The live Playwright scraper backend (6 platforms: Amazon, Flipkart, Tata 1mg, PharmEasy, Blinkit, Zepto — Mumbai hardcoded for quick-commerce) works but is only used by the compare tab.

**Goal**: rebuild into a modern Zepto/Blinkit/Swiggy-style ecommerce marketplace:
- **Home**: instant-loading product grid from a pre-scraped catalog stored in Convex
- **Search**: search bar + barcode scanner + live scrape across 6 platforms, cheapest-first comparison on the same page
- **AI**: existing Gemini advisor restyled; dietitians commented out
- **Account**: simple profile screen
- **Buy**: in-app WebView to the platform's product page
- Comment out (not delete): P2P marketplace, dietitian booking, lab test packages
- Full visual redesign keeping the green "Right Supplements" brand: new tokens, skeletons, reanimated press animations, haptics, dense 2-col grid, "Delivering to Mumbai" header

**Architecture decision — catalog wiring is PUSH, not pull**: cloud Convex cannot reach `http://localhost:3001` (this is why `compare.tsx` already bypasses `api.prices.fetchLivePrices`). The backend pushes scraped catalog data to Convex via `ConvexHttpClient` calling a secret-guarded mutation. Refresh = rerun script on demand (scraping 19 queries takes ~5-8 min; no interval timer).

**Search stays single-shot**: keep existing `GET /api/prices?name=` direct fetch from app via `EXPO_PUBLIC_SCRAPER_URL`. Cosmetic animated "Checking Amazon… Flipkart…" status strip masks the 10-25s wait.

**Expo Go works for everything**: SDK 56 is New-Architecture-only; reanimated v4 (+`react-native-worklets`), `react-native-webview`, `expo-haptics`, `expo-image`, `@react-native-async-storage/async-storage` all ship in Expo Go. No dev build. `babel-preset-expo` auto-configures the worklets plugin (no `babel.config.js` exists; default preset applies). Fallback if worklet animations crash: create `babel.config.js` with `presets: ["babel-preset-expo"]`, `plugins: ["react-native-worklets/plugin"]`, restart `npx expo start -c`.

**Verified facts** (don't re-derive):
- `backend/src/types.ts`: `PriceResult { source: 'amazon'|'flipkart'|'blinkit'|'zepto'|'onemg'|'pharmeasy'; name; price; originalPrice?; url; imageUrl?; inStock; unit? }`, `ScrapeResponse { query; results; cached; scrapedAt; errors: Record<string,string> }`
- `backend/src/browser/pool.ts:93` exports `pool` (BrowserPool) and `withPage`
- `backend/src/scrapers/index.ts:20` exports `scrapeAll(query): Promise<ScrapeResponse>` — results sorted cheapest-first
- frontend tsconfig has `@convex/*` path alias; `convex/prices.ts` exports types `LivePriceResult`, `LivePricesResponse`
- Existing scanner logic to port: `frontend/app/(tabs)/scanner.tsx` (CameraView, useCameraPermissions, `api.products.lookupBarcode`)
- Theme legacy exports `colors`, `spacing`, `radius` in `frontend/constants/theme.ts` — must stay byte-identical (hidden legacy screens import them)

**During execution, invoke UI skills** for screen polish: `impeccable` (or `frontend-design:frontend-design`) before building Home/Search screens.

---

## Task 1 — Dependencies & config

```powershell
cd c:\Brojects\medicine-marketplace-app\frontend
npx expo install react-native-reanimated react-native-worklets react-native-webview expo-haptics expo-image @react-native-async-storage/async-storage

cd c:\Brojects\medicine-marketplace-app\backend
npm i convex
```

- `frontend/app.json`: ensure `"userInterfaceStyle": "light"`.
- `frontend/.env.local` (or `.env`): `EXPO_PUBLIC_SCRAPER_URL=http://<LAN-IP>:3001` (physical device can't reach localhost). Keep existing `EXPO_PUBLIC_CONVEX_URL`.
- `backend/.env`: add
  ```
  CONVEX_URL=<same value as frontend EXPO_PUBLIC_CONVEX_URL>
  CATALOG_SEED_SECRET=<random string>
  ```
- Set secret in Convex (repo root): `npx convex env set CATALOG_SEED_SECRET <same string>`
- `backend/package.json` scripts: add `"seed-catalog": "tsx --env-file=.env src/scripts/seedCatalog.ts"` (check existing dev script runner — if backend uses `ts-node` or `tsx` already, match it; tsx forwards `--env-file`, no dotenv dep needed).
- Verify boot: `npx expo start -c`.

## Task 2 — Convex: `catalog` table + functions

### 2.1 `convex/schema.ts` — ADD (keep all existing tables untouched)

```ts
catalog: defineTable({
  name: v.string(),              // scraped product title
  normalizedName: v.string(),    // lowercased, stripped — dedupe key
  category: v.string(),          // "vitamins" | "supplements" | "protein" | "medicines" | "minerals"
  searchQuery: v.string(),       // seed query that produced this row
  platform: v.string(),          // "amazon" | "flipkart" | "onemg" | "pharmeasy" | "blinkit" | "zepto"
  price: v.number(),
  originalPrice: v.optional(v.number()),
  url: v.string(),
  imageUrl: v.optional(v.string()),
  unit: v.optional(v.string()),
  sourceCount: v.number(),       // distinct platforms that returned results for this query
  rank: v.number(),              // 0 = cheapest within its query
  scrapedAt: v.number(),
})
  .index("by_category", ["category", "rank"])
  .index("by_searchQuery", ["searchQuery"])
  .index("by_rank", ["rank"]),
```

### 2.2 New file `convex/catalog.ts`

```ts
import { mutation, query } from "./_generated/server";
import { v } from "convex/values";

// Called by backend seed script. Replaces all rows for one searchQuery atomically.
export const upsertBatch = mutation({
  args: {
    secret: v.string(),
    searchQuery: v.string(),
    category: v.string(),
    sourceCount: v.number(),
    scrapedAt: v.number(),
    items: v.array(v.object({
      name: v.string(),
      normalizedName: v.string(),
      platform: v.string(),
      price: v.number(),
      originalPrice: v.optional(v.number()),
      url: v.string(),
      imageUrl: v.optional(v.string()),
      unit: v.optional(v.string()),
      rank: v.number(),
    })),
  },
  handler: async (ctx, { secret, searchQuery, category, sourceCount, scrapedAt, items }) => {
    if (secret !== process.env.CATALOG_SEED_SECRET) throw new Error("Unauthorized");
    const existing = await ctx.db.query("catalog")
      .withIndex("by_searchQuery", (q) => q.eq("searchQuery", searchQuery)).collect();
    for (const row of existing) await ctx.db.delete(row._id);
    for (const item of items)
      await ctx.db.insert("catalog", { ...item, category, searchQuery, sourceCount, scrapedAt });
    return { replaced: existing.length, inserted: items.length };
  },
});

// Home feed: all rows grouped by category (~150 rows total; collect is fine)
export const getHomeFeed = query({
  args: {},
  handler: async (ctx) => {
    const all = await ctx.db.query("catalog").collect();
    const byCategory: Record<string, typeof all> = {};
    for (const row of all) (byCategory[row.category] ??= []).push(row);
    for (const k of Object.keys(byCategory))
      byCategory[k].sort((a, b) => a.rank - b.rank || a.price - b.price);
    return byCategory;
  },
});

export const getByCategory = query({
  args: { category: v.string() },
  handler: async (ctx, { category }) =>
    ctx.db.query("catalog").withIndex("by_category", (q) => q.eq("category", category)).collect(),
});

// Trending: rank-0 (cheapest per query) items, sorted by discount % desc
export const getTrending = query({
  args: { limit: v.optional(v.number()) },
  handler: async (ctx, { limit = 10 }) => {
    const top = await ctx.db.query("catalog").withIndex("by_rank", (q) => q.eq("rank", 0)).collect();
    const pct = (r: (typeof top)[number]) =>
      r.originalPrice && r.originalPrice > r.price ? (r.originalPrice - r.price) / r.originalPrice : 0;
    return top.sort((a, b) => pct(b) - pct(a)).slice(0, limit);
  },
});
```

`convex/prices.ts`, `products.ts`, `ai.ts`, `marketplace.ts` — untouched (marketplace/price_stubs become unused).

## Task 3 — Backend catalog seeding

### 3.1 New `backend/src/catalog/seedQueries.ts`

```ts
export type CategoryId = "vitamins" | "supplements" | "protein" | "medicines" | "minerals";

export const SEED_QUERIES: { query: string; category: CategoryId }[] = [
  { query: "vitamin d3 60000 iu",            category: "vitamins" },
  { query: "vitamin c 500mg tablets",        category: "vitamins" },
  { query: "multivitamin tablets",           category: "vitamins" },
  { query: "biotin tablets",                 category: "vitamins" },
  { query: "omega 3 fish oil capsules",      category: "supplements" },
  { query: "ashwagandha tablets",            category: "supplements" },
  { query: "melatonin 5mg",                  category: "supplements" },
  { query: "collagen powder",                category: "supplements" },
  { query: "whey protein 1kg",               category: "protein" },
  { query: "creatine monohydrate",           category: "protein" },
  { query: "protein bar",                    category: "protein" },
  { query: "peanut butter high protein",     category: "protein" },
  { query: "paracetamol 650",                category: "medicines" },
  { query: "cetirizine tablets",             category: "medicines" },
  { query: "ors electrolyte powder",         category: "medicines" },
  { query: "antacid tablets",                category: "medicines" },
  { query: "calcium magnesium zinc tablets", category: "minerals" },
  { query: "iron supplement tablets",        category: "minerals" },
  { query: "zinc tablets",                   category: "minerals" },
];
```

### 3.2 New `backend/src/catalog/normalize.ts`

```ts
import type { PriceResult } from "../types";

export function normalizeName(name: string): string {
  return name.toLowerCase().replace(/[^a-z0-9 ]/g, " ").replace(/\s+/g, " ").trim().slice(0, 80);
}

// Filter junk, dedupe by normalizedName (keep cheapest), cap at 8, assign rank
export function toCatalogItems(results: PriceResult[]) {
  const seen = new Map<string, PriceResult>();
  for (const r of results) {                       // already sorted cheapest-first
    if (!r.inStock || !r.imageUrl || r.price < 20) continue;
    const key = normalizeName(r.name);
    if (!seen.has(key)) seen.set(key, r);
  }
  return [...seen.values()].slice(0, 8).map((r, rank) => ({
    name: r.name, normalizedName: normalizeName(r.name), platform: r.source,
    price: r.price, originalPrice: r.originalPrice, url: r.url,
    imageUrl: r.imageUrl, unit: r.unit, rank,
  }));
}
```

### 3.3 New `backend/src/scripts/seedCatalog.ts`

```ts
import { ConvexHttpClient } from "convex/browser";
import { anyApi } from "convex/server";
import { pool } from "../browser/pool";
import { scrapeAll } from "../scrapers";
import { SEED_QUERIES } from "../catalog/seedQueries";
import { toCatalogItems } from "../catalog/normalize";

async function main() {
  const convexUrl = process.env.CONVEX_URL;
  const secret = process.env.CATALOG_SEED_SECRET;
  if (!convexUrl || !secret) throw new Error("CONVEX_URL and CATALOG_SEED_SECRET required");
  const client = new ConvexHttpClient(convexUrl);

  await pool.init(parseInt(process.env.BROWSER_POOL_SIZE || "4", 10));
  for (const { query, category } of SEED_QUERIES) {
    console.log(`[seed] scraping "${query}" (${category})…`);
    const res = await scrapeAll(query);            // sequential — pool has 4 contexts
    const items = toCatalogItems(res.results);
    const sourceCount = new Set(res.results.map((r) => r.source)).size;
    if (items.length === 0) {
      console.warn(`[seed] 0 usable results for "${query}", keeping old rows`);
      continue;                                    // broken scrape never wipes good catalog
    }
    await client.mutation(anyApi.catalog.upsertBatch, {
      secret, searchQuery: query, category, sourceCount, scrapedAt: res.scrapedAt, items,
    });
    console.log(`[seed] pushed ${items.length} for "${query}" (errors: ${Object.keys(res.errors).join(",") || "none"})`);
  }
  await pool.close();
}
main().catch((e) => { console.error(e); process.exit(1); });
```

`anyApi` (from `convex/server`) avoids importing `convex/_generated/api` across package boundaries. Check `pool.close()` exists on BrowserPool — if method is named differently (e.g. `shutdown`/`destroy`), use actual name from `backend/src/browser/pool.ts`.

### 3.4 Optional admin trigger — new `backend/src/routes/admin.ts`

`POST /api/admin/seed-catalog`: check header `x-admin-key === process.env.CATALOG_SEED_SECRET` (401 otherwise); module-level `let isSeeding = false` guard (409 if already running); fire-and-forget the same loop (server pool already warm — skip `pool.init/close`); respond `{ started: true }` immediately. Register in `server.ts`.

## Task 4 — Theme v2 + constants + lib

### 4.1 `frontend/constants/theme.ts` — APPEND (keep `colors`/`spacing`/`radius` byte-identical, mark `/** @deprecated legacy screens only */`)

```ts
export const palette = {
  // brand (green retained)
  primary: "#2E7D32", primaryDark: "#1B5E20", primaryTint: "#E7F4E8", primaryBorder: "#C8E6C9",
  // surfaces
  bg: "#F7F8F7", surface: "#FFFFFF", surfaceAlt: "#F1F4F1",
  border: "#E5EAE5", borderStrong: "#D2DAD2",
  // text
  ink: "#121A12", inkSecondary: "#5C6A5C", inkTertiary: "#8A968A", inkInverse: "#FFFFFF",
  // commerce
  strike: "#9AA59A", deal: "#2E7D32",
  bestPrice: "#B45309", bestPriceBg: "#FEF3C7",
  // status
  error: "#DC2626", errorBg: "#FEE2E2", warning: "#D97706", warningBg: "#FEF3C7",
  info: "#2563EB", infoBg: "#DBEAFE",
  // misc
  overlay: "rgba(10,15,10,0.55)", skeleton: "#E8ECE8", skeletonHi: "#F4F6F4",
} as const;

export const type = {
  display: { fontSize: 26, lineHeight: 32, fontWeight: "800" as const },
  title:   { fontSize: 20, lineHeight: 26, fontWeight: "700" as const },
  heading: { fontSize: 17, lineHeight: 22, fontWeight: "700" as const },
  body:    { fontSize: 14, lineHeight: 20, fontWeight: "500" as const },
  label:   { fontSize: 12, lineHeight: 16, fontWeight: "600" as const },
  caption: { fontSize: 10, lineHeight: 14, fontWeight: "600" as const, letterSpacing: 0.4 },
  price:   { fontSize: 16, lineHeight: 20, fontWeight: "800" as const },
  priceLg: { fontSize: 24, lineHeight: 28, fontWeight: "800" as const },
} as const;

export const space = { xxs: 2, xs: 4, sm: 8, md: 12, lg: 16, xl: 20, xxl: 24, xxxl: 32 } as const;
export const radii = { xs: 6, sm: 8, md: 12, lg: 16, xl: 20, pill: 999 } as const;

export const shadow = {
  card:   { shadowColor: "#1A2E1A", shadowOpacity: 0.06, shadowRadius: 12, shadowOffset: { width: 0, height: 4 }, elevation: 2 },
  sticky: { shadowColor: "#1A2E1A", shadowOpacity: 0.08, shadowRadius: 8,  shadowOffset: { width: 0, height: 2 }, elevation: 4 },
  cta:    { shadowColor: "#2E7D32", shadowOpacity: 0.30, shadowRadius: 10, shadowOffset: { width: 0, height: 6 }, elevation: 6 },
} as const;
```

### 4.2 New `frontend/constants/platforms.ts`

```ts
export const PLATFORM_META: Record<string, { label: string; color: string; textOn: string }> = {
  amazon:    { label: "Amazon",    color: "#FF9900", textOn: "#1A1A1A" },
  flipkart:  { label: "Flipkart",  color: "#2874F0", textOn: "#FFFFFF" },
  onemg:     { label: "Tata 1mg",  color: "#FF6F61", textOn: "#FFFFFF" },
  pharmeasy: { label: "PharmEasy", color: "#10847E", textOn: "#FFFFFF" },
  blinkit:   { label: "Blinkit",   color: "#F8CB46", textOn: "#1A1A1A" },
  zepto:     { label: "Zepto",     color: "#6B21A8", textOn: "#FFFFFF" },
};
```

### 4.3 New `frontend/constants/categories.ts`

```ts
export const CATEGORY_ORDER = ["vitamins", "supplements", "protein", "medicines", "minerals"] as const;
export const CATEGORIES: Record<string, { label: string; emoji: string; fallbackImage: number }> = {
  vitamins:    { label: "Vitamins",    emoji: "💊", fallbackImage: require("../assets/images/vitamin_default.png") },
  supplements: { label: "Supplements", emoji: "🌿", fallbackImage: require("../assets/images/supplement_default.png") },
  protein:     { label: "Protein",     emoji: "💪", fallbackImage: require("../assets/images/protein_default.png") },
  medicines:   { label: "Medicines",   emoji: "🩹", fallbackImage: require("../assets/images/medicine_default.png") },
  minerals:    { label: "Minerals",    emoji: "⚡", fallbackImage: require("../assets/images/other_default.png") },
};
```
(Verify actual asset filenames/extensions in `frontend/assets/images/` — they exist as defaults per category; adjust extensions if `.jpg`.)

### 4.4 New `frontend/lib/scraper.ts`

```ts
import type { LivePricesResponse } from "@convex/prices";
const BASE = process.env.EXPO_PUBLIC_SCRAPER_URL ?? "http://localhost:3001";
export async function fetchPrices(query: string): Promise<LivePricesResponse> {
  const res = await fetch(`${BASE}/api/prices?name=${encodeURIComponent(query)}`, {
    signal: AbortSignal.timeout(30000),
  });
  if (!res.ok) throw new Error(`Scraper error: ${res.status}`);
  return res.json();
}
```

### 4.5 New `frontend/lib/recents.ts`

AsyncStorage key `"recent_searches_v1"`; exports `getRecents(): Promise<string[]>`, `addRecent(q: string): Promise<string[]>`, `removeRecent(q: string): Promise<string[]>`. Max 8, most-recent-first, case-insensitive dedupe (trim, compare lowercased).

## Task 5 — Base components (`frontend/components/`)

1. **`ui/ScalePress.tsx`**
   ```ts
   interface ScalePressProps {
     onPress?: () => void; haptic?: "light" | "selection" | "medium";
     disabled?: boolean; style?: StyleProp<ViewStyle>; children: ReactNode;
   }
   ```
   `Pressable` wrapping reanimated `Animated.View`: `onPressIn` → `scale.value = withSpring(0.96, { damping: 18, stiffness: 300 })`, `onPressOut` → spring back to 1. `onPress` fires haptic first: light→`Haptics.impactAsync(ImpactFeedbackStyle.Light)`, selection→`Haptics.selectionAsync()`, medium→`ImpactFeedbackStyle.Medium`.

2. **`ui/Skeleton.tsx`** — `{ width: number | `${number}%`; height: number; radius?: number; style? }`. bg `palette.skeleton`, opacity loop `withRepeat(withTiming(0.45↔1, { duration: 700 }), -1, true)`. Also export `SkeletonProductCard` (grid-card sized: square image block + two text bars + price bar) and `SkeletonPriceRow` (72-high row: 56 square + bars).

3. **`PlatformBadge.tsx`** — `{ platform: string; size?: "sm" | "md" }`. Pill: bg `PLATFORM_META[platform]?.color`, text `textOn`, `type.caption`, paddingH 6/8, height 16/20, radius pill. Unknown platform → gray pill with raw name.

4. **`SectionHeader.tsx`** — `{ title: string; subtitle?: string; actionLabel?: string; onAction?: () => void }`. Row paddingH `space.lg`, marginTop `space.xxl`, marginBottom `space.md`. Title `type.heading` ink; subtitle `type.label` inkSecondary; action `type.label` primary.

5. **`CategoryPill.tsx`** — `{ label: string; emoji?: string; active: boolean; onPress: () => void }`. Height 34, paddingH 14, radius pill, row gap 4, in `ScalePress haptic="selection"`. Active: bg primary, white text. Inactive: bg surface, border 1 `palette.border`, text inkSecondary.

6. **`SearchBar.tsx`**
   ```ts
   interface SearchBarProps {
     value?: string; onChangeText?: (t: string) => void; placeholder: string;
     editable?: boolean; autoFocus?: boolean; onPress?: () => void;
     onSubmit?: () => void; onScanPress?: () => void; onClear?: () => void;
   }
   ```
   Height 46, radius `radii.md`, bg surface, border 1 `palette.border`. Row: `Ionicons search-outline 18 inkTertiary` | TextInput (`type.body`, flex 1, returnKeyType="search") | `close-circle` clear when value non-empty | 1×20 divider | `barcode-outline 22 primary` → `onScanPress`. If `editable === false`: wrap whole bar in `Pressable onPress` (Home fake-input mode), TextInput `pointerEvents="none"`.

7. **`LocationHeader.tsx`** — no props. Left: `"DELIVERING TO"` `type.caption` inkSecondary; below: row `Ionicons location 14 primary` + `"Mumbai, Maharashtra"` `type.heading` + `chevron-down 14 inkTertiary` (non-functional — hardcoded location matches scraper). Right: 36×36 circle bg primaryTint, `person 18 primary` → `router.push("/(tabs)/account")`.

## Task 6 — Commerce components

8. **`CatalogProductCard.tsx`**
   ```ts
   export interface CatalogItem {
     _id: string; name: string; price: number; originalPrice?: number;
     imageUrl?: string; platform: string; category: string; unit?: string; url: string;
   }
   interface CatalogProductCardProps {
     item: CatalogItem; variant?: "grid" | "compact";
     onPress: (item: CatalogItem) => void; onBuy: (item: CatalogItem) => void;
   }
   ```
   - Outer `ScalePress haptic="light"` → `onPress(item)`. Card: bg surface, radius `radii.lg`, border 1 `palette.border`, padding `space.sm`. `grid`: `width: (Dimensions.get("window").width - 16*2 - 12) / 2`; `compact`: width 150.
   - Image: square `aspectRatio: 1`, expo-image `contentFit="contain"` `transition={150}`; `onError` → swap to `CATEGORIES[item.category].fallbackImage`.
   - Discount badge (if `originalPrice > price`): absolute top-left, bg `palette.deal`, radius `radii.xs`, padH 6 padV 2, white `type.caption`: `${Math.round((1 - price/originalPrice) * 100)}% OFF`.
   - `PlatformBadge size="sm"` absolute bottom-left of image.
   - Name: `type.body` ink, `numberOfLines={2}`, `minHeight: 40`. Unit (if any): `type.caption` inkTertiary.
   - Bottom row (space-between, align flex-end, marginTop `space.xs`): left col `₹{price}` `type.price` + strikethrough `₹{originalPrice}` `type.caption` color strike; right **ADD button**: `ScalePress haptic="medium"` → `onBuy(item)`, 64×30, border 1.5 primary, radius `radii.sm`, bg primaryTint, text "ADD" `type.label` primary.

9. **`PriceRow.tsx`**
   ```ts
   interface PriceRowProps { result: LivePriceResult; isBest?: boolean; onPress: (r: LivePriceResult) => void; }
   ```
   Card row: bg surface, radius `radii.md`, border 1 (isBest: 1.5 primary), padding `space.md`, marginBottom `space.sm`, in `ScalePress` (disabled if `!inStock`). Layout: 56×56 expo-image (contain, fallback `other_default`) | middle flex col: `PlatformBadge` + name `type.body` 2-line + unit caption + strike MRP if any | right col: `₹{price}` `type.price` + ("Out of stock" caption pill on errorBg when `!inStock`) + `chevron-forward 16 inkTertiary`. `isBest`: absolute top-right ribbon "BEST PRICE" `type.caption`, bg bestPriceBg, color bestPrice.

10. **`BestPriceCard.tsx`** — `{ result: LivePriceResult; savings: number; onBuy: (r: LivePriceResult) => void }`. Hero: bg surface, radius `radii.lg`, border 1.5 primary, padding `space.lg`, `shadow.card`. Top row: 88×88 image | col: `PlatformBadge md`, name `type.heading` 2-line, `₹{price}` `type.priceLg` + strike MRP. If `savings > 0`: row `trending-down 14` + `"Save ₹{savings} vs highest price"` `type.label` color deal. Full-width CTA: height 46, bg primary, radius `radii.md`, `shadow.cta`, white `type.heading` `Buy on {PLATFORM_META[result.source].label}` → `onBuy(result)`.

11. **`ScrapeStatusBar.tsx`** — `{ active: boolean }`. Cosmetic: cycles 6 platform labels every 1.4s ("Checking Amazon…" + small spinner), reanimated FadeIn/FadeOut per swap, 6-dot progress row filling over ~12s. Companion to single-shot fetch.

12. **`ScannerSheet.tsx`**
    ```ts
    interface ScannerSheetProps { visible: boolean; onClose: () => void; onProduct: (productName: string) => void; }
    ```
    RN `Modal animationType="slide"` full screen. PORT from `app/(tabs)/scanner.tsx`: `useCameraPermissions` flow (request UI when undetermined/denied), `CameraView` with same `barcodeScannerSettings.barcodeTypes` list as scanner.tsx, torch toggle, `onBarcodeScanned` debounced via `scannedRef`. Overlay: `palette.overlay` with 260×160 cutout frame (4 white corner brackets radius lg), close X top-right (44pt), caption "Point at a product barcode". On scan: `Haptics.notificationAsync(NotificationFeedbackType.Success)` → "Looking up…" spinner → `useAction(api.products.lookupBarcode)({ barcode })` → found: `onProduct(detail.brandName || detail.name); onClose()`; null: inline error card "Product not found" + "Scan again" button (reset `scannedRef`).

## Task 7 — `app/buy.tsx` (WebView modal) + root layout

`frontend/app/_layout.tsx`: add `<Stack.Screen name="buy" options={{ presentation: "modal", headerShown: false }} />`; StatusBar style "dark". ConvexProvider unchanged.

`frontend/app/buy.tsx`:
```ts
const { url, platform } = useLocalSearchParams<{ url: string; platform: string }>();
```
SafeArea. Header (52h, bg surface, borderBottom 1 border): X close 44pt → `router.back()` | center col: `PLATFORM_META[platform]?.label ?? "Store"` `type.heading` + row `lock-closed 10 inkTertiary` + hostname `type.caption` | right: refresh icon → `webviewRef.current?.reload()`. Body: `<WebView ref source={{ uri: url }} startInLoadingState renderLoading={() => <ActivityIndicator color={palette.primary}/>} onError={...error card with retry...} />` + thin top progress bar driven by `onLoadProgress` (reanimated width %). Guard: `!url` → error state.

## Task 8 — Search screen rewrite (`app/(tabs)/search.tsx`)

FIRST: copy current `search.tsx` (account screen) content → it becomes the basis for `account.tsx` (Task 10). Then rewrite `search.tsx`.

Params: `const { q, scan } = useLocalSearchParams<{ q?: string; scan?: string }>()`.
State: `phase: "idle" | "loading" | "results" | "error"`, `query: string`, `data: LivePricesResponse | null`, `scannerVisible: boolean`, `recents: string[]`.

Effects:
- `q` change → `setQuery(q); runSearch(q)`.
- `scan === "1"` + focus (`useFocusEffect`) → `setScannerVisible(true)`; clear param `router.setParams({ scan: undefined })`.
- Mount → load recents.

`runSearch(text)`: trim, bail if empty; `Keyboard.dismiss()`; `addRecent(text)` + update state; `setPhase("loading")`; `fetchPrices(text)` → `setData; setPhase("results")`; catch → `setPhase("error")`. Use `cancelled` flag guard (same pattern as old compare.tsx).

Layout:
1. Fixed header (bg surface, paddingH lg, paddingBottom md, `shadow.sticky`): `SearchBar autoFocus={!q} value={query} onChangeText={setQuery} onSubmit={() => runSearch(query)} onClear={() => { setQuery(""); setPhase("idle"); setData(null); }} onScanPress={() => setScannerVisible(true)} placeholder="Search medicines & supplements"`.
2. Body by phase:
   - **idle**: "Recent searches" section — rows (`time-outline 16 inkTertiary` | text `type.body` | `close 16` remove), row tap → `runSearch`. Then "Popular searches" — wrap-row chips: `["Vitamin D3","Whey Protein","Omega 3","Paracetamol","Creatine","Multivitamin","Ashwagandha","Melatonin"]` → tap runs search.
   - **loading**: `<ScrapeStatusBar active/>` + skeleton BestPriceCard + 5 `SkeletonPriceRow`.
   - **results**: line `Results for "{data.query}"` `type.label` inkSecondary (+ "cached" note if `data.cached`). `const best = data.results.find(r => r.inStock)`; `const savings = Math.max(...inStockPrices) - best.price`. `<BestPriceCard result={best} savings={savings} onBuy={openBuy}/>` → `SectionHeader title={`All offers (${data.results.length})`}` → FlatList of `PriceRow` (exclude the best item; `onPress={openBuy}`). Empty results → empty state "Try a simpler name" + popular chips.
   - **error**: warning card + Retry button + hint "Is the scraper backend running on port 3001?".
3. `openBuy = (r) => router.push({ pathname: "/buy", params: { url: r.url, platform: r.source } })`.
4. `<ScannerSheet visible={scannerVisible} onClose={() => setScannerVisible(false)} onProduct={(name) => { setQuery(name); runSearch(name); }}/>`.

## Task 9 — Home rewrite (`app/(tabs)/index.tsx`)

FIRST: copy old file → `frontend/legacy/home.legacy.tsx` (outside `app/`, not routed). Then rewrite.

State: `activeCategory: "all" | CategoryId`. Data: `useQuery(api.catalog.getHomeFeed)`, `useQuery(api.catalog.getTrending, { limit: 10 })`.

Layout:
1. **Fixed header** (outside scroll; bg surface, paddingH lg, paddingBottom md, `shadow.sticky`):
   - `<LocationHeader/>`
   - `<SearchBar editable={false} placeholder='Search "vitamin d3"' onPress={() => router.push("/(tabs)/search")} onScanPress={() => router.push({ pathname: "/(tabs)/search", params: { scan: "1" } })}/>` (marginTop md)
   - Horizontal ScrollView of `CategoryPill`s (marginTop md, gap sm): "✨ All" + 5 from `CATEGORY_ORDER`.
2. **ScrollView** (bg `palette.bg`, no indicator, `contentContainerStyle={{ paddingBottom: 96 }}`):
   - Hero banner: `winter_health_banner.png`, marginH lg, marginTop lg, height 150, radius `radii.lg`, overflow hidden.
   - `feed === undefined` → skeletons: banner skeleton + 6 `SkeletonProductCard` 2-col.
   - `activeCategory === "all"`:
     - `SectionHeader title="Trending now" subtitle="Biggest discounts today"` + horizontal FlatList of `CatalogProductCard variant="compact"` (paddingLeft lg, gap md).
     - Per `cat` of `CATEGORY_ORDER` with items: `SectionHeader title={CATEGORIES[cat].label} actionLabel="See all" onAction={() => setActiveCategory(cat)}` + wrap-grid of FIRST 4: `<View style={{ flexDirection: "row", flexWrap: "wrap", gap: 12, paddingHorizontal: 16 }}>`.
   - Single category → full wrap-grid of `feed[activeCategory]`.
   - Catalog empty (loaded but no rows) → centered empty state: "Catalog not seeded yet — run `npm run seed-catalog` in backend".
3. Handlers: `onPress={(item) => router.push({ pathname: "/(tabs)/search", params: { q: item.name } })}`; `onBuy={(item) => router.push({ pathname: "/buy", params: { url: item.url, platform: item.platform } })}`.

## Task 10 — Tabs layout, CustomTabBar, Account

### 10.1 `app/(tabs)/_layout.tsx`

```tsx
<Tabs tabBar={(props) => <CustomTabBar {...props} />} screenOptions={{ headerShown: false }}>
  <Tabs.Screen name="index"   options={{ title: "Home" }} />
  <Tabs.Screen name="search"  options={{ title: "Search" }} />
  <Tabs.Screen name="ai"      options={{ title: "AI" }} />
  <Tabs.Screen name="account" options={{ title: "Account" }} />
  {/* DISABLED legacy routes — files kept, hidden from tab bar */}
  <Tabs.Screen name="compare" options={{ href: null }} />
  <Tabs.Screen name="scanner" options={{ href: null }} />
</Tabs>
```

### 10.2 `components/CustomTabBar.tsx` rewrite (4 tabs)

TAB_CONFIG: `index: home/home-outline "Home"`, `search: search/search-outline "Search"`, `ai: sparkles/sparkles-outline "AI"`, `account: person/person-outline "Account"`. Remove center consult circle. Active tab: icon in 48×28 pill (bg primaryTint, radius pill), reanimated spring scale on activation; label `type.caption` (active primary, inactive inkTertiary). `Haptics.selectionAsync()` on press. Container: bg surface, borderTop 1 border, paddingTop 8, paddingBottom `Platform.OS === "ios" ? 24 : 10`, `shadow.sticky`. Skip rendering routes with `href: null` (filter `descriptors[route.key].options.href === null` — expo-router already excludes them from `state.routes` visible set; verify and handle).

### 10.3 New `app/(tabs)/account.tsx`

Port profile content from OLD search.tsx, restyled with new tokens. Do NOT port the FDA search overlay (lives on in legacy file). Layout: header card (64 avatar circle bg primaryTint `person 28 primary`, "Guest user" `type.title`, email `type.caption`); stat strip 3 cells ("AI consults" = `useQuery(api.ai.getConsultations)?.length ?? 0`, "Saved" 0, "Orders" 0); menu group 1: Orders / Addresses / Saved items (icon 20 in 32-circle primaryTint, label `type.body`, chevron; `Alert.alert("Coming soon")`); group 2: Consultation history / Notifications / About; sign-out row (error color, stub alert). Footer caption "Right Supplements v1.0.0 · Mumbai".

## Task 11 — AI restyle + product detail restyle

### 11.1 `app/(tabs)/ai.tsx` (in place)

- Top of file: `const SHOW_DIETITIANS = false;`. Wrap entire dietitian cards + booking JSX in `{SHOW_DIETITIANS && (...)}` with comment `{/* DISABLED: dietitian booking — re-enable via SHOW_DIETITIANS */}`. Keep data constants/handlers (void unused if lint complains).
- Advisor logic untouched (`api.ai.analyzeWithAI`, pickers). Restyle: header "AI Health Advisor" `type.title` on `palette.bg`; input card bg surface radius lg `shadow.card`; analyze CTA primary 46h radius md `shadow.cta` + haptic; result sections as cards (warnings on warningBg; recommended products as rows each with "Search prices" button → `router.push({ pathname: "/(tabs)/search", params: { q: productName } })`).

### 11.2 `app/product/[id].tsx` restyle

Keep `api.products.getProduct` fetch. New tokens: hero card (category default image 120, name `type.title`, manufacturer caption, category pill); info cards purpose/indications/dosage; warnings card on warningBg with `alert-circle`. **Sticky bottom bar** (absolute bottom, bg surface, borderTop, padding lg, safe-area): full-width primary CTA 50h "Compare prices on 6 platforms" → `router.push({ pathname: "/(tabs)/search", params: { q: product.brandName || product.name } })`.

## Task 12 — Docs update

`frontend/CLAUDE.md` is stale (describes old 5-tab structure, old teal/dark tokens). Update: 4 tabs, catalog table, scraper backend role, new theme exports, seed-catalog command.

---

## Disable strategy summary

| Feature | File | Action |
|---|---|---|
| Compare tab | `app/(tabs)/compare.tsx` | Keep file; `href: null` |
| Scanner tab | `app/(tabs)/scanner.tsx` | Keep file; `href: null`; camera logic ported to `ScannerSheet` |
| Old home (P2P marketplace, flash deals, bento) | `app/(tabs)/index.tsx` | Copy → `frontend/legacy/home.legacy.tsx`, rewrite in place |
| P2P components | `AddListingModal.tsx`, `ListingCard.tsx` | Keep files, zero imports |
| Dietitians | `app/(tabs)/ai.tsx` | `SHOW_DIETITIANS = false` gate |
| Lab tests | inside `scanner.tsx` | Hidden with route |
| `marketplace` / `price_stubs` Convex | untouched | Unused |

## Task order & dependencies

1 (deps/env) → 2 (Convex) → 3 (backend seed; needs 2) → 4 (tokens/constants/lib; needs 1) → 5 (base components; needs 4) → 6 (commerce components; needs 5) → 7 (buy.tsx; needs 1) → 8 (Search; needs 6,7) → 9 (Home; needs 3 seeded data, 6) → 10 (tabs/tab bar/account; needs 8,9) → 11 (AI + product detail; needs 5, parallel-safe with 8-10) → 12 (docs).

After implementation: run `npx tsc --noEmit` in frontend; dispatch review agents (adversarial-coach + integration-enforcer per global workflow).

## Verification (end-to-end)

1. Terminal A (root): `npx convex dev` — schema pushes, no errors.
2. Terminal B: `cd backend; npm run dev` — scraper API on :3001 (`GET /health` returns ok).
3. Terminal C: `cd backend; npm run seed-catalog` — per-query logs "pushed N items"; Convex dashboard `catalog` table ~100+ rows across 5 categories.
4. Terminal D: `cd frontend; npx expo start -c` — open Expo Go on device (same Wi-Fi, `EXPO_PUBLIC_SCRAPER_URL` = LAN IP).
5. **Home**: instant grid (no scrape wait); pills filter; press animations + haptics work; ADD opens WebView on correct platform; card tap → Search tab auto-runs live scrape.
6. **Search**: type "vitamin d3" → status strip + skeletons → BestPriceCard (cheapest in-stock) + offers list → row tap opens WebView. Recents persist across app restart.
7. **Scanner**: barcode icon → camera modal → scan supplement EAN-13 → product name auto-searched. Random ISBN → "Product not found" + rescan works.
8. **AI**: text consult runs; "Search prices" on recommended product jumps to Search. Dietitians absent.
9. **Account**: rows show "Coming soon" alerts; consult count real.
10. `npx tsc --noEmit` → 0 errors.

## Risks

- **Scraper fragility**: selectors break per-platform; seed skips empty pushes so catalog never wiped by a bad run; search degrades to fewer rows. Watch `res.errors` in seed logs.
- **Image hotlinking**: Amazon/Flipkart CDNs tolerant; 1mg/PharmEasy may 403 → `onError` fallback to category defaults covers it.
- **WebView UX**: platforms show app-install banners / location prompts inside WebView — acceptable; close+refresh provided.
- **Expo Go**: all new libs bundled for SDK 56 (new-arch). Worklets babel fallback documented in Task 1 context.
- **Legacy compile safety**: hidden screens import old `colors/spacing/radius` — keep those exports byte-identical.
