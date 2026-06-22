#!/usr/bin/env bash
# Cancel all non-terminal Daxido rides for a phone number.
# AWS account 541227053896, region ap-south-1.
#
# Usage:
#   bash cancel_stale_rides.sh +918879967824            # dry run
#   bash cancel_stale_rides.sh +918879967824 --execute  # cancel
#
# Optional flags:
#   --include-failed     Also cancel rides in `no_drivers_available` (terminal-ish failure state)
#   --ddb-only           Skip AppSync cancelRide mutation, write straight to DDB
#                        (apps subscribed via AppSync won't get notified -- use only if AppSync is down)

set -euo pipefail

REGION="ap-south-1"
RIDES_TABLE="DaxiDoInfrastructureStack-RidesTableA1AE7DC2-9KVPIKGQSPW7"
USERS_TABLE="DaxiDoInfrastructureStack-UsersTable9725E9C8-1PT4ZEQE87M3K"
APPSYNC_API_ID="m4hshsotebd7fb2mx4jvj32isi"
APPSYNC_URL="https://i4ftuxliqzbb7ppbctg5jll4oa.appsync-api.ap-south-1.amazonaws.com/graphql"
COGNITO_POOLS=(daxido-user-pool daxido-rider-pool daxido-rider-pool-passwordless daxido-driver-pool daxido-driver-pool-passwordless)

PHONE="${1:-}"
EXECUTE=0
INCLUDE_FAILED=0
DDB_ONLY=0
for arg in "${@:2}"; do
  case "$arg" in
    --execute) EXECUTE=1 ;;
    --include-failed) INCLUDE_FAILED=1 ;;
    --ddb-only) DDB_ONLY=1 ;;
    *) echo "unknown flag: $arg" >&2; exit 2 ;;
  esac
done

if [[ -z "$PHONE" || ! "$PHONE" =~ ^\+[0-9]{10,15}$ ]]; then
  echo "usage: $0 +91XXXXXXXXXX [--execute] [--include-failed] [--ddb-only]" >&2
  exit 2
fi

# Non-terminal statuses that "active rides" can be in.
# Terminal:      completed, cancelled
# Quasi-terminal: no_drivers_available  (included only with --include-failed)
ACTIVE_STATUSES='searching|requested|accepted|driverArriving|driverArrived|arrived|in_progress|inProgress|started|otp_pending'
if [[ "$INCLUDE_FAILED" -eq 1 ]]; then
  ACTIVE_STATUSES="$ACTIVE_STATUSES|no_drivers_available"
fi

echo ">> Resolving identity for $PHONE"

# Find Cognito sub across all 5 pools.
SUB=""
SUB_POOL=""
for POOL_NAME in "${COGNITO_POOLS[@]}"; do
  POOL_ID=$(aws cognito-idp list-user-pools --region "$REGION" --max-results 60 \
    --query "UserPools[?Name=='$POOL_NAME'].Id" --output text)
  [[ -z "$POOL_ID" ]] && continue
  FOUND=$(aws cognito-idp list-users --region "$REGION" --user-pool-id "$POOL_ID" \
    --filter "phone_number = \"$PHONE\"" \
    --query 'Users[].Attributes[?Name==`sub`].Value' --output text 2>/dev/null || true)
  if [[ -n "$FOUND" ]]; then
    SUB="$FOUND"
    SUB_POOL="$POOL_NAME"
    break
  fi
done

# Find canonical userId via phoneIndex GSI (may be absent; rider rows often miss phoneNumber).
CANON_USER=$(aws dynamodb query --region "$REGION" --table-name "$USERS_TABLE" \
  --index-name phoneIndex \
  --key-condition-expression "phoneNumber = :p" \
  --expression-attribute-values "{\":p\":{\"S\":\"$PHONE\"}}" \
  --query 'Items[0].userId.S' --output text 2>/dev/null || true)
[[ "$CANON_USER" == "None" ]] && CANON_USER=""

if [[ -z "$SUB" && -z "$CANON_USER" ]]; then
  echo "!! No user found for $PHONE in Cognito or Users.phoneIndex" >&2
  exit 1
fi

echo "   Cognito sub: ${SUB:-<none>} (pool: ${SUB_POOL:-n/a})"
echo "   Canonical userId: ${CANON_USER:-<none>}"

# Collect distinct user IDs to query rides by.
declare -a USER_IDS=()
[[ -n "$SUB" ]] && USER_IDS+=("$SUB")
[[ -n "$CANON_USER" && "$CANON_USER" != "$SUB" ]] && USER_IDS+=("$CANON_USER")

# Query Rides via riderIndex and driverIndex for each ID, collect non-terminal ones.
echo
echo ">> Scanning Rides table"
declare -a STALE_RIDES=()  # entries: rideId:timestamp:status

for USER_ID in "${USER_IDS[@]}"; do
  for IDX in riderIndex driverIndex; do
    KEY_ATTR="riderId"; [[ "$IDX" == "driverIndex" ]] && KEY_ATTR="driverId"
    ITEMS=$(aws dynamodb query --region "$REGION" --table-name "$RIDES_TABLE" \
      --index-name "$IDX" \
      --key-condition-expression "$KEY_ATTR = :u" \
      --expression-attribute-values "{\":u\":{\"S\":\"$USER_ID\"}}" \
      --query 'Items[].[rideId.S,timestamp.N,status.S,createdAt.S]' --output text 2>/dev/null || true)
    [[ -z "$ITEMS" ]] && continue
    while IFS=$'\t' read -r RIDE_ID TS STATUS CREATED; do
      [[ -z "$RIDE_ID" ]] && continue
      if [[ "$STATUS" =~ ^($ACTIVE_STATUSES)$ ]]; then
        # dedupe by rideId
        DUP=0
        for EXISTING in "${STALE_RIDES[@]:-}"; do
          [[ "${EXISTING%%:*}" == "$RIDE_ID" ]] && DUP=1 && break
        done
        [[ "$DUP" -eq 0 ]] && STALE_RIDES+=("$RIDE_ID:$TS:$STATUS:$CREATED:$IDX")
      fi
    done <<< "$ITEMS"
  done
done

if [[ "${#STALE_RIDES[@]}" -eq 0 ]]; then
  echo "   No stale rides for $PHONE. Done."
  exit 0
fi

printf "\n   Found %d stale ride(s):\n" "${#STALE_RIDES[@]}"
printf "     %-38s  %-13s  %-22s  %s\n" "rideId" "ts" "status" "createdAt"
for E in "${STALE_RIDES[@]}"; do
  IFS=':' read -r RIDE_ID TS STATUS CREATED IDX <<< "$E"
  printf "     %-38s  %-13s  %-22s  %s\n" "$RIDE_ID" "$TS" "$STATUS" "$CREATED"
done

if [[ "$EXECUTE" -ne 1 ]]; then
  echo
  echo "   (dry run -- pass --execute to cancel)"
  exit 0
fi

echo
echo ">> Cancelling"

# Fetch the AppSync API key once if we'll use the mutation path.
APIKEY=""
if [[ "$DDB_ONLY" -ne 1 ]]; then
  APIKEY=$(aws appsync list-api-keys --region "$REGION" --api-id "$APPSYNC_API_ID" \
    --query 'apiKeys[0].id' --output text 2>/dev/null || true)
  if [[ -z "$APIKEY" || "$APIKEY" == "None" ]]; then
    echo "   !! No AppSync API key; falling back to DDB-only."
    DDB_ONLY=1
  fi
fi

NOW=$(date -u "+%Y-%m-%dT%H:%M:%SZ")

for E in "${STALE_RIDES[@]}"; do
  IFS=':' read -r RIDE_ID TS STATUS CREATED IDX <<< "$E"
  echo "   - $RIDE_ID (was: $STATUS)"

  # 1. Try cancelRide first -- this is the ideal path (fires both onRideUpdated AND
  #    onRiderRideUpdated subscriptions and writes DDB). But the resolver requires
  #    Cognito user auth; an API key call typically returns null with no error.
  CANCELLED_VIA_MUTATION=0
  if [[ "$DDB_ONLY" -ne 1 ]]; then
    RESP=$(curl -sS -X POST -H "Content-Type: application/json" -H "x-api-key: $APIKEY" \
      -d "{\"query\":\"mutation(\$id:ID!,\$r:String){cancelRide(id:\$id,reason:\$r){id status}}\",\"variables\":{\"id\":\"$RIDE_ID\",\"r\":\"admin_stale_cleanup\"}}" \
      "$APPSYNC_URL")
    if echo "$RESP" | grep -q '"status":"cancelled"'; then
      echo "       cancelled via cancelRide mutation (apps will auto-update)"
      CANCELLED_VIA_MUTATION=1
    fi
  fi

  # 2. DDB write (always do this -- either as primary or to guarantee the row state
  #    when cancelRide silently failed).
  if [[ "$CANCELLED_VIA_MUTATION" -eq 0 ]]; then
    aws dynamodb update-item --region "$REGION" --table-name "$RIDES_TABLE" \
      --key "{\"rideId\":{\"S\":\"$RIDE_ID\"},\"timestamp\":{\"N\":\"$TS\"}}" \
      --update-expression "SET #s = :cancelled, cancelReason = :reason, updatedAt = :now, cancelledFromStatus = :prev" \
      --condition-expression "#s <> :cancelled AND #s <> :completed" \
      --expression-attribute-names '{"#s":"status"}' \
      --expression-attribute-values "{\":cancelled\":{\"S\":\"cancelled\"},\":completed\":{\"S\":\"completed\"},\":reason\":{\"S\":\"admin_stale_cleanup\"},\":now\":{\"S\":\"$NOW\"},\":prev\":{\"S\":\"$STATUS\"}}" \
      --output text >/dev/null 2>&1 || true
    echo "       cancelled via DDB"

    # 3. Fire notifyRide to wake onRideUpdated(id) subscribers. notifyRide accepts
    #    API key auth (@aws_api_key in schema), unlike cancelRide. This is what
    #    actually clears the rider app's "ride in progress" screen when cancelRide
    #    can't run. We need the ride's coordinates for the mutation -- fetch them.
    if [[ "$DDB_ONLY" -ne 1 ]]; then
      COORDS=$(aws dynamodb get-item --region "$REGION" --table-name "$RIDES_TABLE" \
        --key "{\"rideId\":{\"S\":\"$RIDE_ID\"},\"timestamp\":{\"N\":\"$TS\"}}" \
        --query 'Item.[riderId.S,driverId.S,pickupLat.N,pickupLng.N,dropLat.N,dropLng.N]' \
        --output text 2>/dev/null || true)
      if [[ -n "$COORDS" ]]; then
        read -r RIDER_ID DRIVER_ID PLAT PLNG DLAT DLNG <<< "$COORDS"
        [[ "$DRIVER_ID" == "None" ]] && DRIVER_ID=""
        DRIVER_ARG=""; [[ -n "$DRIVER_ID" ]] && DRIVER_ARG=",\"did\":\"$DRIVER_ID\""
        DRIVER_FIELD=""; [[ -n "$DRIVER_ID" ]] && DRIVER_FIELD=",driverId:\$did"
        DRIVER_VAR=""; [[ -n "$DRIVER_ID" ]] && DRIVER_VAR=",\$did:ID"
        NOTIFY=$(curl -sS -X POST -H "Content-Type: application/json" -H "x-api-key: $APIKEY" \
          -d "{\"query\":\"mutation(\$id:ID!,\$rid:ID!${DRIVER_VAR},\$plat:Float!,\$plng:Float!,\$dlat:Float!,\$dlng:Float!,\$s:String){notifyRide(id:\$id,riderId:\$rid${DRIVER_FIELD},pickupLat:\$plat,pickupLng:\$plng,dropLat:\$dlat,dropLng:\$dlng,status:\$s){id status}}\",\"variables\":{\"id\":\"$RIDE_ID\",\"rid\":\"$RIDER_ID\"${DRIVER_ARG/did/did},\"plat\":$PLAT,\"plng\":$PLNG,\"dlat\":$DLAT,\"dlng\":$DLNG,\"s\":\"cancelled\"}}" \
          "$APPSYNC_URL")
        if echo "$NOTIFY" | grep -q '"errors"'; then
          echo "       !! notifyRide had errors; rider app may need force-refresh"
          echo "       resp: $NOTIFY"
        else
          echo "       notifyRide fired -- rider app onRideUpdated subscription should clear UI"
        fi
      fi
    fi
  fi
done

echo
echo ">> Verifying"

REMAINING=0
for USER_ID in "${USER_IDS[@]}"; do
  for IDX in riderIndex driverIndex; do
    KEY_ATTR="riderId"; [[ "$IDX" == "driverIndex" ]] && KEY_ATTR="driverId"
    STATUSES=$(aws dynamodb query --region "$REGION" --table-name "$RIDES_TABLE" \
      --index-name "$IDX" \
      --key-condition-expression "$KEY_ATTR = :u" \
      --expression-attribute-values "{\":u\":{\"S\":\"$USER_ID\"}}" \
      --query 'Items[].status.S' --output text 2>/dev/null || true)
    [[ -z "$STATUSES" ]] && continue
    for S in $STATUSES; do
      if [[ "$S" =~ ^($ACTIVE_STATUSES)$ ]]; then
        REMAINING=$((REMAINING + 1))
      fi
    done
  done
done

if [[ "$REMAINING" -eq 0 ]]; then
  echo "   OK -- zero non-terminal rides remain for $PHONE."
else
  echo "   !! $REMAINING non-terminal ride(s) still present; re-run." >&2
  exit 1
fi
