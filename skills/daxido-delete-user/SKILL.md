---
name: daxido-delete-user
description: Use when asked to fully delete a Daxido rider or driver from production by phone number, account hard-delete, GDPR/right-to-erasure for the daxido-platform, or wiping a test account across all stores (Cognito, DynamoDB, S3).
---

# Daxido — Hard-Delete a User by Phone Number

Wipes a Daxido rider or driver from **every** production store: 5 Cognito User Pools, ~30 DynamoDB tables, and S3 KYC/media buckets. AWS account `541227053896`, region `ap-south-1`.

## When to Use

- "Delete my rider/driver account for +91XXXXXXXXXX"
- "Wipe this test user across all stores"
- GDPR / right-to-erasure for a single phone number
- A user wants to re-onboard from scratch — soft-delete won't free up the phone number in Cognito

**Do NOT use for:**
- Bulk deletion (script is one-at-a-time and writes ~50 DDB calls)
- Soft delete / suspension — there is a different admin endpoint for that
- Phone-number changes — there's no "merge" path; deletion loses ride history

## Quick Reference

```bash
# Dry-run (probe only, no deletes):
bash ~/.claude/skills/daxido-delete-user/delete_user.sh +918879967824

# Execute (after confirming the blast-radius report):
bash ~/.claude/skills/daxido-delete-user/delete_user.sh +918879967824 --execute
```

## How the Script Works

1. **Resolve identity** — query Users `phoneIndex` GSI to find the canonical `userId`; query all 5 Cognito pools by `phone_number` filter to find the Cognito sub. The Users table holds rows under both the canonical hash (`usr_<sha256(phone)[:16]>`) AND the Cognito sub, so the script collects both.
2. **Enumerate** — probe ~30 tables + S3 prefixes for either ID, print a counted blast radius.
3. **Confirm** — without `--execute`, the script stops here.
4. **Delete** — every Users row (queries first to discover composite SKs like `userType=verification#<ts>`), Drivers, Wallets, WalletTransactions, AutopayMandates, Locations, Rewards*, plus any rows found in Rides/Receipts/etc. Deletes the S3 `drivers/<sub>/` and `riders/<sub>/` prefixes. Deletes the Cognito user in whichever pool held them.
5. **Verify** — re-runs the same probe, asserts everything is zero.

## What Gets Deleted

| Store | Keyed by | Notes |
|---|---|---|
| Cognito (5 pools) | `phone_number` filter → sub | `daxido-user-pool` (legacy combined), `daxido-rider-pool`, `daxido-rider-pool-passwordless`, `daxido-driver-pool`, `daxido-driver-pool-passwordless` |
| Users | `userId` (HASH) + `userType` (RANGE) | Up to 4 rows per person: `<canon>#driver`, `<sub>#driver`, `<sub>#rider`, `<sub>#verification#<ts>` |
| Drivers | `driverId` = sub | |
| Wallets | `userId` = sub | |
| WalletTransactions | `userId` + `createdAt` | Must query for SKs first |
| AutopayMandates | `driverId` = sub | Razorpay mandate token |
| Locations | `entityId` = `driver_<sub>` or `rider_<sub>` + `timestamp` | Driver heartbeats |
| RewardEligibility | `eligibilityKey` contains sub | e.g. `signup_spin|<sub>` |
| RewardCounters | `counterKey` contains sub | |
| RewardDraws | GSI `userId-createdAt-index` | |
| Rides / RideEvents | GSI `riderIndex`/`driverIndex` | Has ride history? Likely also has Receipts |
| Receipts | GSI `riderIndex` + `emailIndex` | |
| Notifications | GSI `userId-timestamp-index` | |
| Messages | GSI `senderIndex` (senderId) | Chat messages this user sent |
| TrustedContacts | `riderId` | Emergency contacts |
| TrackingConnections | GSI `UserIdIndex` | |
| TrackingSessions | GSI `RiderIdIndex` | |
| ScheduledRides | GSI `userId-scheduledTime-index` | |
| RidePasses | GSI `RiderIdIndex` | |
| LoyaltyTable / LoyaltyTransactions | `riderId` / GSI `riderIndex` | |
| Subscriptions | GSI `driverid-index` | |
| Payments | GSI `userIndex` | |
| Referrals | GSI `referralUserId-index` + PK `referrerId` | Both as referrer AND referee |
| SupportTickets | GSI `userTypeIndex` (`userKey` = `<sub>#rider` or `#driver`) | |
| PromoIssuances | scan filter on `userId` | No GSI |
| SOSTable | scan filter on `userId`/`riderId` | No GSI |
| Vehicles | scan filter on `driverId` | No GSI |
| S3 documents bucket | `drivers/<sub>/` and `riders/<sub>/` prefixes | KYC images (aadhar, PAN, DL, RC, vehicle photos, selfie, etc.) |
| S3 media bucket | same prefixes | Chat media uploads |
| S3 chime-recordings | `recordings/{driver,rider}/<sub>/` | Support call recordings |

## Common Gotchas

- **`userType` is a sort key, not a filter.** A user can have 4+ rows: `driver`, `rider`, `verification#<ISO timestamp>`, plus driver-app-side onboarding states. Use `KeyConditionExpression: userId = :u` and delete every row returned — don't assume types.
- **`phoneIndex` GSI is incomplete.** The rider row is often created without `phoneNumber` populated, so `phoneIndex` only returns the driver row. Always also query by Cognito sub.
- **`jq` is not installed on most dev boxes** — the script uses `--output text` with `--query` projections instead of piping through jq.
- **Composite-key deletes need the SK.** For `WalletTransactions` (userId+createdAt), `Locations` (entityId+timestamp), `RideEvents` (rideId+seq) — query first to get the SK, then delete-item.
- **Cognito is region-scoped.** Always pass `--region ap-south-1`. The pool ID prefix encodes the region but the CLI still needs the flag.
- **No backup is taken by default.** If you need one, set `BACKUP=1` env var before `--execute` — it dumps each row to `~/.claude/skills/daxido-delete-user/backups/<phone>-<timestamp>/`.
- **Don't trust soft signals.** "Verified Rider" in the rider app is a hardcoded UI string, not a userType check. A user can appear in the rider app while only having a driver row in DDB.

## Provenance

Built from a real deletion on 2026-05-23 for `+918879967824` (one driver-onboarded test account). Every command in the script was verified against the live AWS environment.
