---
name: daxido-cancel-stale-rides
description: Use when asked to cancel stale/stuck/orphaned rides for a Daxido phone number, kill an active ride that's still showing in the rider or driver app, clear a rider's "searching..."/"ride in progress" state, or wipe ride state for a test account without deleting the user. AWS account 541227053896, region ap-south-1.
---

# Daxido — Cancel All Stale Rides for a Phone Number

Cancels every non-terminal ride for a Daxido user identified by phone number. Uses the **AppSync `cancelRide` mutation** so the rider and driver apps actually receive the subscription update and clear their UI. Falls back to a direct DDB write only if AppSync is unreachable.

## When to Use

- "Cancel the stale ride for +91XXXXXXXXXX"
- "Rider app is still showing 'ride going on' / 'searching for driver' — kill it"
- "Driver got stuck on a ride card that won't clear"
- Test account hygiene before re-running a ride flow
- Sweeper missed a ride (e.g., status `requested` for > 3 min with no driver acceptance)

**Do NOT use for:**
- Deleting the user account — use `daxido-delete-user` for that
- Refunds / receipts on a completed ride — that's a payments concern, not a stale ride
- Bulk cleanup across the fleet — this is one-user-at-a-time

## Quick Reference

```bash
# Dry-run (probe only, no cancels):
bash ~/.claude/skills/daxido-cancel-stale-rides/cancel_stale_rides.sh +918879967824

# Execute:
bash ~/.claude/skills/daxido-cancel-stale-rides/cancel_stale_rides.sh +918879967824 --execute

# Also cancel "no_drivers_available" rides (terminal-ish search-failed state):
bash ~/.claude/skills/daxido-cancel-stale-rides/cancel_stale_rides.sh +918879967824 --execute --include-failed

# Emergency DDB-only path (skips AppSync; apps will NOT update until force-refresh):
bash ~/.claude/skills/daxido-cancel-stale-rides/cancel_stale_rides.sh +918879967824 --execute --ddb-only
```

## What "stale" means

| Status | Treated as |
|---|---|
| `searching`, `requested`, `accepted`, `driverArriving`, `driverArrived`, `arrived`, `in_progress`/`inProgress`, `started`, `otp_pending` | **stale — cancel** |
| `no_drivers_available` | terminal by default; cancel only with `--include-failed` |
| `completed`, `cancelled` | terminal — skip |

## How the Script Works

1. **Resolve identity** — same approach as `daxido-delete-user`: query Cognito across all 5 user pools by `phone_number` to find the sub; query Users `phoneIndex` for the canonical userId. Collects both because rides may be tagged under either.
2. **Enumerate non-terminal rides** — queries Rides `riderIndex` AND `driverIndex` for each user ID, filters to the active-status set above, dedupes by `rideId`.
3. **Confirm** — without `--execute`, prints the list and stops.
4. **Cancel** — for each ride, fires the AppSync `cancelRide(id, reason)` mutation using the AppSync API key. **This is what makes the rider/driver app actually update**, because `cancelRide` triggers the `onRideUpdated(id)` and `onRiderRideUpdated(riderId)` subscriptions the apps listen on. If the mutation returns null (typically because the ride is already terminal in DDB but stuck in the app), falls back to a conditional DDB update.
5. **Verify** — re-queries both indexes and asserts zero non-terminal rides remain.

## Why AppSync, not direct DDB

Writing `status=cancelled` straight to the Rides table **does NOT clear the rider app**. The app subscribes to AppSync subscriptions, and DynamoDB Streams aren't wired to fire those mutations. So the DDB row says cancelled, but the app keeps spinning.

The skill uses a three-step path to handle this:

1. **Try `cancelRide(id, reason)` mutation first** — ideal, fires both `onRideUpdated(id)` and `onRiderRideUpdated(riderId)`. But this resolver requires Cognito user auth; an API key call returns null with no errors. So in practice this step almost always falls through.
2. **Direct DDB conditional write** — guarantees the row state, includes `cancelReason = admin_stale_cleanup` and `cancelledFromStatus` for audit.
3. **Fire `notifyRide(id, riderId, status: "cancelled", ...)` mutation** — `notifyRide` accepts `@aws_api_key`, so it actually runs with the script's API key. It triggers the `onRideUpdated(id)` subscription, which is what the rider/driver app listens on after a ride is placed. **This is the step that makes the app's UI clear in real time.**

If you've already done a DDB-only cancel without firing `notifyRide`, the apps will be stuck until force-refreshed. Re-running this script will just re-fire `notifyRide` (the DDB write becomes a no-op because of the condition expression), which should clear the UI without restart.

### Auth on the mutations (for reference)

| Mutation | Auth in schema | Usable with API key? |
|---|---|---|
| `cancelRide(id, reason)` | (default, Cognito) | No — returns `data: null, errors: [...]` |
| `notifyRide(...)` | `@aws_api_key @aws_iam` | **Yes** — the script's path |
| `requestRide`, `acceptRide`, `startRide`, `endRide` | Cognito | No |

## Key AWS Resources

| Resource | Value |
|---|---|
| AppSync API | `m4hshsotebd7fb2mx4jvj32isi` (DaxiDoGraphqlApi) |
| GraphQL URL | `https://i4ftuxliqzbb7ppbctg5jll4oa.appsync-api.ap-south-1.amazonaws.com/graphql` |
| Rides table | `DaxiDoInfrastructureStack-RidesTableA1AE7DC2-9KVPIKGQSPW7` |
| Rides PK | `rideId` (HASH) + `timestamp:N` (RANGE) |
| Rides GSIs | `riderIndex` (riderId+timestamp), `driverIndex` (driverId+timestamp), `statusIndex`, `createdAt-index` (KEYS_ONLY) |
| Users table | `DaxiDoInfrastructureStack-UsersTable9725E9C8-1PT4ZEQE87M3K` |
| Users phoneIndex | often incomplete — rider rows frequently lack `phoneNumber`; query Cognito too |
| Cognito pools (5) | `daxido-user-pool`, `daxido-rider-pool`, `daxido-rider-pool-passwordless`, `daxido-driver-pool`, `daxido-driver-pool-passwordless` |

## Mutation Schema (for reference)

```graphql
cancelRide(id: ID!, reason: String): Ride!

# Subscriptions this mutation fires:
onRideUpdated(id: ID!)            # rider + driver, by rideId
onRiderRideUpdated(riderId: ID!)  # rider, by riderId
```

## Common Gotchas

- **`cancelRide` returns null if the ride is already terminal.** The resolver guards on cancellable status. The script falls back to a conditional DDB write so the row gets the `admin_stale_cleanup` reason and `cancelledFromStatus` audit field, but the app won't update — user must force-refresh.
- **Both `riderIndex` and `driverIndex` must be checked.** Test accounts often log in on both apps with the same Cognito sub, so the user appears as both rider and driver on the same ride.
- **`no_drivers_available` is the search-failed terminal state.** Default-excluded. Pass `--include-failed` if you want the rider's "search failed" cards cleared too.
- **AppSync API key is required.** The script grabs the first active key from the API. If keys have been rotated/deleted, fetch one with `aws appsync list-api-keys --api-id m4hshsotebd7fb2mx4jvj32isi`.
- **The script does NOT touch:** SOS alerts, payments/receipts, driver wallets, Locations, RideEvents history. It only sets ride status.

## Provenance

Built 2026-05-25 after manually cancelling stale rides for `+918879967824` via direct DDB writes, then discovering the rider app stayed stuck on "ride in progress" because AppSync subscriptions were never fired. AppSync mutation path was verified against the live API.
