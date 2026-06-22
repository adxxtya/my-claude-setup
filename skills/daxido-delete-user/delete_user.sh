#!/bin/bash
# daxido-delete-user — wipe a Daxido rider/driver from every prod store.
#
# Usage:
#   bash delete_user.sh +91XXXXXXXXXX            # probe only (dry-run)
#   bash delete_user.sh +91XXXXXXXXXX --execute  # actually delete
#   BACKUP=1 bash delete_user.sh +91XXXXXXXXXX --execute  # backup before delete
#
# AWS account: 541227053896 (ap-south-1).
# Targets EVERY userType row (driver, rider, verification#<ts>) under both
# the canonical hash userId AND the Cognito sub userId.

set -uo pipefail

PHONE="${1:-}"
MODE="${2:-probe}"

if [ -z "$PHONE" ] || [[ ! "$PHONE" =~ ^\+[0-9]{10,15}$ ]]; then
  echo "Usage: $0 +91XXXXXXXXXX [--execute]" >&2
  exit 2
fi

R="ap-south-1"

# ---------- table & pool inventory (physical names from CloudFormation) ----------
USERS_T="DaxiDoInfrastructureStack-UsersTable9725E9C8-1PT4ZEQE87M3K"
DRIVERS_T="DaxiDoInfrastructureStack-DriversTable8BD16CC9-9SMR6AE3ZC93"
DRIVERS_GSI_T="DaxiDoDriversGSIOptimized"
WALLETS_T="DaxiDoInfrastructureStack-WalletsTable5A66D1E7-BQFKD6K9UAV4"
WTXN_T="DaxiDoInfrastructureStack-WalletTransactionsTable86F59B54-2GDWAMG4GBWT"
AUTO_T="DaxiDoInfrastructureStack-AutopayMandatesTable260CF740-3FXTXEML4C6H"
LOC_T="DaxiDoInfrastructureStack-LocationsTable963AECFA-1TNYBA3XTQWXM"
NOTIFS_T="DaxiDoNotifications"
MSGS_T="DaxiDoInfrastructureStack-MessagesTable05B58A27-1PPS2M3DX8XY0"
REF_T="DaxiDoReferrals"
LOY_T="DaxiDoInfrastructureStack-LoyaltyTable447B025A-B1XD7KPH95XM"
LOYTXN_T="DaxiDoInfrastructureStack-LoyaltyTransactionsTableC0ED5CB2-1V9GWRC9ZUS5Q"
SCH_T="DaxiDoScheduledRides"
RP_T="DaxiDoRidePasses"
TC_T="DaxiDoInfrastructureStack-TrustedContactsTableF236E2C9-1H19WU42QD42O"
PAY_T="DaxiDoInfrastructureStack-PaymentsTable48A42630-Z13L5MCIV2UQ"
SUBS_T="DaxiDoInfrastructureStack-SubscriptionsTable40965A9D-167E4JYNFJP1S"
TCONN_T="DaxiDoInfrastructureStack-TrackingConnectionsTable37D9D452-OSWMMIWSW8CC"
TSESS_T="DaxiDoInfrastructureStack-TrackingSessionsTable83431F5B-12N0CTYBEZXVO"
RCPT_T="DaxiDoInfrastructureStack-ReceiptsTable036B344A-AUYPYLVXCZL7"
RAT_T="DaxiDoInfrastructureStack-RatingsTableAE84AA8D-14G7G46ZYUH1W"
SUP_T="DaxiDoInfrastructureStack-SupportTicketsTable98A8DE97-KARBQ23A4IU2"
PROMO_T="DaxiDoPromoIssuances"
SOS_T="DaxiDoInfrastructureStack-SOSTableB613B8ED-BXYUHMFVWDL5"
VEH_T="DaxiDoInfrastructureStack-VehiclesTable2BED75CE-YADWBUP3BRZ8"
RIDES_T="DaxiDoInfrastructureStack-RidesTableA1AE7DC2-9KVPIKGQSPW7"
RIDEEV_T="DaxiDoInfrastructureStack-RideEventsTable056DB7AA-8XZB5QVKUK25"
ROTPS_T="DaxiDoInfrastructureStack-RideOtpsTable5AD023EC-C8AB83X221HK"
REW_DRAW_T="DaxiDoRewardDraws"
REW_ELIG_T="DaxiDoRewardEligibility"
REW_CNT_T="DaxiDoRewardCounters"

COG_POOLS=(
  "ap-south-1_sxT2uuKbp"   # daxido-user-pool (legacy combined)
  "ap-south-1_D78SFNwFM"   # daxido-rider-pool
  "ap-south-1_EK47PWFVe"   # daxido-rider-pool-passwordless
  "ap-south-1_ICPPX5SWs"   # daxido-driver-pool
  "ap-south-1_2KYK7vody"   # daxido-driver-pool-passwordless
)

S3_BUCKETS=(
  "daxidoinfrastructurestack-documentsbucket9ec9deb9-pivcjdgpoacw"
  "daxidoinfrastructurestack-mediabucketbcbb02ba-psburdoe35z9"
  "daxido-driver-documents"
  "daxido-chime-recordings-541227053896"
  "daxido-reports-541227053896"
  "daxido-pod-photos"
)

# ---------- 1. Resolve canonical hash + cognito sub ----------
# Canonical userId = "usr_" + sha256(phone)[:16]
if command -v sha256sum >/dev/null 2>&1; then
  HASH=$(printf '%s' "$PHONE" | sha256sum | cut -c1-16)
elif command -v shasum >/dev/null 2>&1; then
  HASH=$(printf '%s' "$PHONE" | shasum -a 256 | cut -c1-16)
elif command -v openssl >/dev/null 2>&1; then
  HASH=$(printf '%s' "$PHONE" | openssl dgst -sha256 | sed 's/^.* //' | cut -c1-16)
else
  echo "ERROR: need sha256sum, shasum, or openssl on PATH" >&2; exit 3
fi
CANON="usr_$HASH"

echo "==== Resolving identity for $PHONE ===="
echo "  Canonical hash userId: $CANON"

# Search every Cognito pool for the phone
SUB=""
COG_POOL=""
for P in "${COG_POOLS[@]}"; do
  S=$(aws cognito-idp list-users --region "$R" --user-pool-id "$P" \
      --filter "phone_number = \"$PHONE\"" \
      --query "Users[0].Attributes[?Name=='sub'].Value | [0]" \
      --output text 2>/dev/null)
  if [ -n "$S" ] && [ "$S" != "None" ]; then
    echo "  Cognito hit: pool=$P sub=$S"
    SUB="$S"; COG_POOL="$P"; break
  fi
done

# Also check the Users table by phoneIndex in case Cognito was already wiped
PHONE_INDEX_IDS=$(aws dynamodb query --region "$R" --table-name "$USERS_T" \
    --index-name phoneIndex \
    --key-condition-expression "phoneNumber = :p" \
    --expression-attribute-values "{\":p\":{\"S\":\"$PHONE\"}}" \
    --projection-expression "userId" \
    --query "Items[].userId.S" --output text 2>/dev/null)
for ID in $PHONE_INDEX_IDS; do
  echo "  phoneIndex hit: userId=$ID"
  if [ "$ID" != "$CANON" ] && [ -z "$SUB" ]; then SUB="$ID"; fi
done

IDS=()
[ -n "$CANON" ] && IDS+=("$CANON")
[ -n "$SUB" ] && [ "$SUB" != "$CANON" ] && IDS+=("$SUB")

if [ "${#IDS[@]}" -eq 0 ]; then
  echo "  No accounts found for $PHONE. Nothing to do."
  exit 0
fi

# ---------- 2. Probe blast radius ----------
TOTAL_DDB=0
TOTAL_S3=0

probe_q() {  # label table index attr value
  local n; local extra=""
  [ -n "$3" ] && extra="--index-name $3"
  n=$(aws dynamodb query --region "$R" --table-name "$2" $extra \
      --key-condition-expression "#k = :v" \
      --expression-attribute-names "{\"#k\":\"$4\"}" \
      --expression-attribute-values "{\":v\":{\"S\":\"$5\"}}" \
      --select COUNT --query "Count" --output text 2>/dev/null)
  [ -z "$n" ] || [ "$n" = "None" ] && n=0
  TOTAL_DDB=$((TOTAL_DDB + n))
  [ "$n" -gt 0 ] && echo "  $1 = $n"
}

probe_s() {  # label table filter
  local n
  n=$(aws dynamodb scan --region "$R" --table-name "$2" \
      --filter-expression "$3" \
      --expression-attribute-values "$VAL_JSON" \
      --select COUNT --query "Count" --output text 2>/dev/null)
  [ -z "$n" ] || [ "$n" = "None" ] && n=0
  TOTAL_DDB=$((TOTAL_DDB + n))
  [ "$n" -gt 0 ] && echo "  $1 = $n"
}

probe_g() {  # label table key
  local f
  f=$(aws dynamodb get-item --region "$R" --table-name "$2" --key "$3" \
      --query "Item != null" --output text 2>/dev/null)
  if [ "$f" = "True" ]; then
    TOTAL_DDB=$((TOTAL_DDB + 1))
    echo "  $1 = 1"
  fi
}

build_vals() {
  VAL_JSON="{"
  local i=0
  for ID in "${IDS[@]}"; do
    [ $i -gt 0 ] && VAL_JSON+=","
    VAL_JSON+="\":v$i\":{\"S\":\"$ID\"}"
    i=$((i+1))
  done
  VAL_JSON+="}"
}
build_vals

build_in_expr() {  # build "X IN (:v0, :v1, ...)" for given column
  local col="$1"; local out="$col IN ("; local i=0
  for ID in "${IDS[@]}"; do
    [ $i -gt 0 ] && out+=", "
    out+=":v$i"; i=$((i+1))
  done
  out+=")"
  echo "$out"
}

echo "==== Probing all stores (blast radius) ===="
for ID in "${IDS[@]}"; do
  echo "--- $ID ---"
  probe_q "Users"                $USERS_T   ""                       "userId"          "$ID"
  probe_q "Notifications"        $NOTIFS_T  "userId-timestamp-index" "userId"          "$ID"
  probe_q "Messages.sender"      $MSGS_T    "senderIndex"            "senderId"        "$ID"
  probe_q "Referrals.referralU"  $REF_T     "referralUserId-index"   "referralUserId"  "$ID"
  probe_q "Referrals.referrerPK" $REF_T     ""                       "referrerId"      "$ID"
  probe_g "Loyalty"              $LOY_T     "{\"riderId\":{\"S\":\"$ID\"}}"
  probe_q "LoyaltyTxn"           $LOYTXN_T  "riderIndex"             "riderId"         "$ID"
  probe_q "ScheduledRides"       $SCH_T     "userId-scheduledTime-index" "userId"      "$ID"
  probe_q "RidePasses"           $RP_T      "RiderIdIndex"           "riderId"         "$ID"
  probe_q "TrustedContacts"      $TC_T      ""                       "riderId"         "$ID"
  probe_q "Payments"             $PAY_T     "userIndex"              "userId"          "$ID"
  probe_g "Autopay"              $AUTO_T    "{\"driverId\":{\"S\":\"$ID\"}}"
  probe_q "Subscriptions"        $SUBS_T    "driverid-index"         "driverId"        "$ID"
  probe_q "TrackingConns"        $TCONN_T   "UserIdIndex"            "userId"          "$ID"
  probe_q "TrackingSessions"     $TSESS_T   "RiderIdIndex"           "riderId"         "$ID"
  probe_q "Receipts.rider"       $RCPT_T    "riderIndex"             "riderId"         "$ID"
  probe_q "Ratings.ratedEntity"  $RAT_T     "entity-index"           "ratedEntity"     "$ID"
  probe_q "Locations.driver"     $LOC_T     ""                       "entityId"        "driver_$ID"
  probe_q "Locations.rider"      $LOC_T     ""                       "entityId"        "rider_$ID"
  probe_q "SupportTickets.rider" $SUP_T     "userTypeIndex"          "userKey"         "$ID#rider"
  probe_q "SupportTickets.driver" $SUP_T    "userTypeIndex"          "userKey"         "$ID#driver"
  probe_q "Rides.rider"          $RIDES_T   "riderIndex"             "riderId"         "$ID"
  probe_q "Rides.driver"         $RIDES_T   "driverIndex"            "driverId"        "$ID"
  probe_q "RideEvents.rider"     $RIDEEV_T  "riderIndex"             "riderId"         "$ID"
  probe_q "RideEvents.driver"    $RIDEEV_T  "driverIndex"            "driverId"        "$ID"
  probe_q "RewardDraws"          $REW_DRAW_T "userId-createdAt-index" "userId"         "$ID"
  probe_g "Drivers"              $DRIVERS_T "{\"driverId\":{\"S\":\"$ID\"}}"
  probe_g "Wallets"              $WALLETS_T "{\"userId\":{\"S\":\"$ID\"}}"
  probe_q "WalletTxns"           $WTXN_T    ""                       "userId"          "$ID"
done

IN_EXPR_USER=$(build_in_expr "userId")
IN_EXPR_RIDER=$(build_in_expr "riderId")
IN_EXPR_DRIVER=$(build_in_expr "driverId")

CONTAINS_EXPR=""
for i in "${!IDS[@]}"; do
  [ $i -gt 0 ] && CONTAINS_EXPR+=" OR "
  CONTAINS_EXPR+="contains(#k, :v$i)"
done

echo "--- scan-based (no GSI) ---"
probe_s "PromoIssuances"   $PROMO_T    "$IN_EXPR_USER"
probe_s "SOS"              $SOS_T      "$IN_EXPR_USER OR $IN_EXPR_RIDER"
probe_s "Vehicles"         $VEH_T      "$IN_EXPR_DRIVER"
# Use contains() for RewardEligibility/Counters (composite keys)
for T in "$REW_ELIG_T:eligibilityKey" "$REW_CNT_T:counterKey"; do
  TBL="${T%%:*}"; ATTR="${T##*:}"
  CE="${CONTAINS_EXPR//#k/$ATTR}"
  n=$(aws dynamodb scan --region "$R" --table-name "$TBL" \
      --filter-expression "$CE" \
      --expression-attribute-values "$VAL_JSON" \
      --select COUNT --query "Count" --output text 2>/dev/null)
  [ -z "$n" ] || [ "$n" = "None" ] && n=0
  TOTAL_DDB=$((TOTAL_DDB + n))
  [ "$n" -gt 0 ] && echo "  $TBL = $n"
done

echo "--- S3 ---"
for B in "${S3_BUCKETS[@]}"; do
  for ID in "${IDS[@]}"; do
    for PREFIX in "drivers/$ID/" "riders/$ID/" "$ID/" "recordings/driver/$ID/" "recordings/rider/$ID/"; do
      N=$(aws s3 ls "s3://$B/$PREFIX" --recursive 2>/dev/null | wc -l)
      if [ "$N" -gt 0 ]; then
        TOTAL_S3=$((TOTAL_S3 + N))
        echo "  s3://$B/$PREFIX = $N objects"
        # remember for delete
        S3_HITS+=("$B|$PREFIX")
      fi
    done
  done
done

S3_HITS=("${S3_HITS[@]:-}")

echo
echo "==== BLAST RADIUS for $PHONE ===="
echo "  IDs: ${IDS[*]}"
echo "  Cognito: ${COG_POOL:-<none>}  sub=${SUB:-<none>}"
echo "  DDB rows: $TOTAL_DDB"
echo "  S3 objects: $TOTAL_S3"

if [ "$MODE" != "--execute" ]; then
  echo
  echo "DRY RUN. Pass --execute as the 2nd arg to actually delete."
  exit 0
fi

if [ "$TOTAL_DDB" -eq 0 ] && [ "$TOTAL_S3" -eq 0 ] && [ -z "$SUB" ]; then
  echo "Nothing to delete."
  exit 0
fi

# ---------- 3. Optional backup ----------
if [ "${BACKUP:-}" = "1" ]; then
  BACKUP_DIR="$HOME/.claude/skills/daxido-delete-user/backups/$PHONE-$(date +%s)"
  mkdir -p "$BACKUP_DIR"
  echo "==== Backing up to $BACKUP_DIR ===="
  for ID in "${IDS[@]}"; do
    aws dynamodb query --region "$R" --table-name "$USERS_T" \
      --key-condition-expression "userId = :u" \
      --expression-attribute-values "{\":u\":{\"S\":\"$ID\"}}" \
      --output json > "$BACKUP_DIR/users-$ID.json"
  done
  for B_PREFIX in "${S3_HITS[@]}"; do
    [ -z "$B_PREFIX" ] && continue
    B="${B_PREFIX%%|*}"; PREFIX="${B_PREFIX##*|}"
    LOCAL="$BACKUP_DIR/s3/$B/$PREFIX"
    mkdir -p "$LOCAL"
    aws s3 cp "s3://$B/$PREFIX" "$LOCAL" --recursive >/dev/null
  done
fi

# ---------- 4. Execute deletions ----------
echo "==== Executing deletions ===="

del_q_pk() {  # table pk-name pk-value sk-name [extra projection]
  # Composite key delete: queries for SKs, then deletes
  local TBL="$1" PK="$2" PV="$3" SK="$4"
  local SK_VALS
  SK_VALS=$(aws dynamodb query --region "$R" --table-name "$TBL" \
      --key-condition-expression "#k = :v" \
      --expression-attribute-names "{\"#k\":\"$PK\"}" \
      --expression-attribute-values "{\":v\":{\"S\":\"$PV\"}}" \
      --projection-expression "$SK" \
      --query "Items[].$SK.S" --output text 2>/dev/null)
  for SV in $SK_VALS; do
    aws dynamodb delete-item --region "$R" --table-name "$TBL" \
      --key "{\"$PK\":{\"S\":\"$PV\"},\"$SK\":{\"S\":\"$SV\"}}" >/dev/null \
      && echo "  $TBL $PK=$PV $SK=$SV"
  done
}

del_q_pk_n() {  # same as del_q_pk but SK is a Number
  local TBL="$1" PK="$2" PV="$3" SK="$4"
  local SK_VALS
  SK_VALS=$(aws dynamodb query --region "$R" --table-name "$TBL" \
      --key-condition-expression "#k = :v" \
      --expression-attribute-names "{\"#k\":\"$PK\"}" \
      --expression-attribute-values "{\":v\":{\"S\":\"$PV\"}}" \
      --projection-expression "#s" \
      --expression-attribute-names "{\"#k\":\"$PK\",\"#s\":\"$SK\"}" \
      --query "Items[].$SK.N" --output text 2>/dev/null)
  for SV in $SK_VALS; do
    aws dynamodb delete-item --region "$R" --table-name "$TBL" \
      --key "{\"$PK\":{\"S\":\"$PV\"},\"$SK\":{\"N\":\"$SV\"}}" >/dev/null \
      && echo "  $TBL $PK=$PV $SK=$SV"
  done
}

del_gsi() {  # table gsi attr value pk-name [pk-type=S]
  # Resolve GSI hits to base-table PKs, then delete
  local TBL="$1" GSI="$2" ATTR="$3" VAL="$4" PK="$5"
  local PK_VALS
  PK_VALS=$(aws dynamodb query --region "$R" --table-name "$TBL" \
      --index-name "$GSI" \
      --key-condition-expression "#k = :v" \
      --expression-attribute-names "{\"#k\":\"$ATTR\"}" \
      --expression-attribute-values "{\":v\":{\"S\":\"$VAL\"}}" \
      --projection-expression "$PK" \
      --query "Items[].$PK.S" --output text 2>/dev/null)
  for PV in $PK_VALS; do
    aws dynamodb delete-item --region "$R" --table-name "$TBL" \
      --key "{\"$PK\":{\"S\":\"$PV\"}}" >/dev/null \
      && echo "  $TBL $PK=$PV (via $GSI)"
  done
}

del_get() {  # table key
  aws dynamodb delete-item --region "$R" --table-name "$1" --key "$2" >/dev/null \
    && echo "  $1 $2"
}

for ID in "${IDS[@]}"; do
  # Users — composite (userId+userType)
  del_q_pk "$USERS_T" "userId" "$ID" "userType"
  # WalletTransactions — composite (userId+createdAt)
  del_q_pk "$WTXN_T"  "userId" "$ID" "createdAt"
  # Locations — composite (entityId+timestamp:N)
  for PREFIX in "driver_" "rider_"; do
    TS_LIST=$(aws dynamodb query --region "$R" --table-name "$LOC_T" \
      --key-condition-expression "entityId = :e" \
      --expression-attribute-values "{\":e\":{\"S\":\"${PREFIX}${ID}\"}}" \
      --projection-expression "#t" --expression-attribute-names '{"#t":"timestamp"}' \
      --query "Items[].timestamp.N" --output text 2>/dev/null)
    for TS in $TS_LIST; do
      aws dynamodb delete-item --region "$R" --table-name "$LOC_T" \
        --key "{\"entityId\":{\"S\":\"${PREFIX}${ID}\"},\"timestamp\":{\"N\":\"$TS\"}}" >/dev/null \
        && echo "  $LOC_T entityId=${PREFIX}${ID} ts=$TS"
    done
  done
  # Single-PK deletes
  del_get "$DRIVERS_T"     "{\"driverId\":{\"S\":\"$ID\"}}"
  del_get "$WALLETS_T"     "{\"userId\":{\"S\":\"$ID\"}}"
  del_get "$AUTO_T"        "{\"driverId\":{\"S\":\"$ID\"}}"
  del_get "$LOY_T"         "{\"riderId\":{\"S\":\"$ID\"}}"
  # GSI-driven deletes
  del_gsi "$REW_DRAW_T" "userId-createdAt-index" "userId" "$ID" "drawId"
  del_gsi "$RP_T"       "RiderIdIndex"           "riderId" "$ID" "passId"
  del_gsi "$TCONN_T"    "UserIdIndex"            "userId" "$ID" "connectionId"
  del_gsi "$TSESS_T"    "RiderIdIndex"           "riderId" "$ID" "trackingId"
  del_gsi "$SUBS_T"     "driverid-index"         "driverId" "$ID" "subscriptionId"
  # Note: tables with composite GSI->base PKs (Notifications, Messages, Payments,
  # SupportTickets, Rides, RideEvents, Receipts, Ratings, Referrals, Loyalty)
  # need extra handling — see del_composite_gsi below.
done

del_composite_gsi() {  # table gsi attr value pk-name sk-name [pk-type=S sk-type=S]
  local TBL="$1" GSI="$2" ATTR="$3" VAL="$4" PK="$5" SK="$6" PT="${7:-S}" ST="${8:-S}"
  local PAIRS
  PAIRS=$(aws dynamodb query --region "$R" --table-name "$TBL" \
      --index-name "$GSI" \
      --key-condition-expression "#k = :v" \
      --expression-attribute-names "{\"#k\":\"$ATTR\"}" \
      --expression-attribute-values "{\":v\":{\"S\":\"$VAL\"}}" \
      --projection-expression "$PK, $SK" \
      --query "Items[].[$PK.$PT, $SK.$ST]" --output text 2>/dev/null)
  while IFS=$'\t' read -r PV SV; do
    [ -z "$PV" ] && continue
    aws dynamodb delete-item --region "$R" --table-name "$TBL" \
      --key "{\"$PK\":{\"$PT\":\"$PV\"},\"$SK\":{\"$ST\":\"$SV\"}}" >/dev/null \
      && echo "  $TBL $PK=$PV $SK=$SV (via $GSI)"
  done <<< "$PAIRS"
}

for ID in "${IDS[@]}"; do
  del_composite_gsi "$NOTIFS_T"  "userId-timestamp-index" "userId" "$ID"   "notificationId" "userId"
  del_composite_gsi "$MSGS_T"    "senderIndex"            "senderId" "$ID" "rideId"         "timestamp" "S" "N"
  del_composite_gsi "$PAY_T"     "userIndex"              "userId" "$ID"   "paymentId"      "timestamp" "S" "N"
  del_composite_gsi "$SUP_T"     "userTypeIndex"          "userKey" "$ID#rider"  "ticketId" "timestamp" "S" "N"
  del_composite_gsi "$SUP_T"     "userTypeIndex"          "userKey" "$ID#driver" "ticketId" "timestamp" "S" "N"
  del_composite_gsi "$RIDES_T"   "riderIndex"             "riderId" "$ID"  "rideId" "timestamp" "S" "N"
  del_composite_gsi "$RIDES_T"   "driverIndex"            "driverId" "$ID" "rideId" "timestamp" "S" "N"
  del_composite_gsi "$RIDEEV_T"  "riderIndex"             "riderId" "$ID"  "rideId" "seq" "S" "N"
  del_composite_gsi "$RIDEEV_T"  "driverIndex"            "driverId" "$ID" "rideId" "seq" "S" "N"
  del_composite_gsi "$RCPT_T"    "riderIndex"             "riderId" "$ID"  "receiptId" "timestamp" "S" "N"
  del_composite_gsi "$RAT_T"     "entity-index"           "ratedEntity" "$ID" "ratingId" "createdAt" "S" "S"
  del_composite_gsi "$LOYTXN_T"  "riderIndex"             "riderId" "$ID"  "transactionId" "timestamp" "S" "S"
  del_composite_gsi "$SCH_T"     "userId-scheduledTime-index" "userId" "$ID" "scheduledRideId" "userId" "S" "S"
  del_composite_gsi "$REF_T"     "referralUserId-index"   "referralUserId" "$ID" "referrerId" "referralId" "S" "S"
  # Referrals PK as referrer
  del_q_pk "$REF_T" "referrerId" "$ID" "referralId"
  # TrustedContacts (PK riderId + SK contactPhone)
  del_q_pk "$TC_T"  "riderId"    "$ID" "contactPhone"
done

# Scan-based deletes (no GSI)
echo "--- scan-based deletes ---"
for ID in "${IDS[@]}"; do
  # PromoIssuances (PK ruleId, SK userId)
  PI=$(aws dynamodb scan --region "$R" --table-name "$PROMO_T" \
      --filter-expression "userId = :u" \
      --expression-attribute-values "{\":u\":{\"S\":\"$ID\"}}" \
      --projection-expression "ruleId, userId" \
      --query "Items[].[ruleId.S, userId.S]" --output text 2>/dev/null)
  while IFS=$'\t' read -r RI UI; do
    [ -z "$RI" ] && continue
    aws dynamodb delete-item --region "$R" --table-name "$PROMO_T" \
      --key "{\"ruleId\":{\"S\":\"$RI\"},\"userId\":{\"S\":\"$UI\"}}" >/dev/null \
      && echo "  $PROMO_T ruleId=$RI userId=$UI"
  done <<< "$PI"
  # Vehicles (PK vehicleId, SK driverId)
  VH=$(aws dynamodb scan --region "$R" --table-name "$VEH_T" \
      --filter-expression "driverId = :d" \
      --expression-attribute-values "{\":d\":{\"S\":\"$ID\"}}" \
      --projection-expression "vehicleId, driverId" \
      --query "Items[].[vehicleId.S, driverId.S]" --output text 2>/dev/null)
  while IFS=$'\t' read -r VI DI; do
    [ -z "$VI" ] && continue
    aws dynamodb delete-item --region "$R" --table-name "$VEH_T" \
      --key "{\"vehicleId\":{\"S\":\"$VI\"},\"driverId\":{\"S\":\"$DI\"}}" >/dev/null \
      && echo "  $VEH_T vehicleId=$VI driverId=$DI"
  done <<< "$VH"
  # SOSTable (PK alertId + SK timestamp:N) — find via scan
  SO=$(aws dynamodb scan --region "$R" --table-name "$SOS_T" \
      --filter-expression "userId = :u OR riderId = :u" \
      --expression-attribute-values "{\":u\":{\"S\":\"$ID\"}}" \
      --projection-expression "alertId, #t" --expression-attribute-names '{"#t":"timestamp"}' \
      --query "Items[].[alertId.S, timestamp.N]" --output text 2>/dev/null)
  while IFS=$'\t' read -r AI TS; do
    [ -z "$AI" ] && continue
    aws dynamodb delete-item --region "$R" --table-name "$SOS_T" \
      --key "{\"alertId\":{\"S\":\"$AI\"},\"timestamp\":{\"N\":\"$TS\"}}" >/dev/null \
      && echo "  $SOS_T alertId=$AI ts=$TS"
  done <<< "$SO"
done

# RewardEligibility/Counters (composite keys contain userId)
for T_ATTR in "$REW_ELIG_T:eligibilityKey" "$REW_CNT_T:counterKey"; do
  TBL="${T_ATTR%%:*}"; ATTR="${T_ATTR##*:}"
  for ID in "${IDS[@]}"; do
    KEYS=$(aws dynamodb scan --region "$R" --table-name "$TBL" \
        --filter-expression "contains(#k, :v)" \
        --expression-attribute-names "{\"#k\":\"$ATTR\"}" \
        --expression-attribute-values "{\":v\":{\"S\":\"$ID\"}}" \
        --projection-expression "#k" \
        --query "Items[].$ATTR.S" --output text 2>/dev/null)
    for K in $KEYS; do
      aws dynamodb delete-item --region "$R" --table-name "$TBL" \
        --key "{\"$ATTR\":{\"S\":\"$K\"}}" >/dev/null \
        && echo "  $TBL $ATTR=$K"
    done
  done
done

# S3
echo "--- S3 ---"
for B_PREFIX in "${S3_HITS[@]}"; do
  [ -z "$B_PREFIX" ] && continue
  B="${B_PREFIX%%|*}"; PREFIX="${B_PREFIX##*|}"
  aws s3 rm "s3://$B/$PREFIX" --recursive
done

# Cognito
if [ -n "$SUB" ] && [ -n "$COG_POOL" ]; then
  echo "--- Cognito ---"
  aws cognito-idp admin-delete-user --region "$R" \
    --user-pool-id "$COG_POOL" --username "$SUB" \
    && echo "  Cognito deleted $SUB from $COG_POOL"
fi

# ---------- 5. Verify ----------
echo
echo "==== Verifying ===="
REMAINING_DDB=0
for ID in "${IDS[@]}"; do
  N=$(aws dynamodb query --region "$R" --table-name "$USERS_T" \
      --key-condition-expression "userId = :u" \
      --expression-attribute-values "{\":u\":{\"S\":\"$ID\"}}" \
      --select COUNT --query "Count" --output text 2>/dev/null)
  REMAINING_DDB=$((REMAINING_DDB + ${N:-0}))
done
PHONE_REMAINING=$(aws dynamodb query --region "$R" --table-name "$USERS_T" \
    --index-name phoneIndex \
    --key-condition-expression "phoneNumber = :p" \
    --expression-attribute-values "{\":p\":{\"S\":\"$PHONE\"}}" \
    --select COUNT --query "Count" --output text 2>/dev/null)
COG_REMAINING="gone"
if [ -n "$SUB" ] && [ -n "$COG_POOL" ]; then
  aws cognito-idp admin-get-user --region "$R" \
    --user-pool-id "$COG_POOL" --username "$SUB" >/dev/null 2>&1 \
    && COG_REMAINING="STILL THERE"
fi

echo "  Users rows remaining (by ID): $REMAINING_DDB"
echo "  Users rows remaining (by phone): ${PHONE_REMAINING:-0}"
echo "  Cognito: $COG_REMAINING"

if [ "$REMAINING_DDB" -eq 0 ] && [ "${PHONE_REMAINING:-0}" -eq 0 ] && [ "$COG_REMAINING" = "gone" ]; then
  echo
  echo "OK — $PHONE fully deleted."
  exit 0
else
  echo
  echo "WARN — some artifacts remain. Re-run probe to investigate."
  exit 1
fi
