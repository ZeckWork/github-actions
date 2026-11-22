#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# Workload Identity Federation (WIF) Audit Script
# Description: Read-only report of the WIF setup: required APIs, pool and provider
#              state, the provider condition, which repositories can impersonate
#              the Service Account, which secrets it can read, and whether it has
#              any user-managed keys (it should have none). Changes nothing.
# ==============================================================================

# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

require_cmd gcloud

log_title "Workload Identity Federation Audit (read-only)"

ask PROJECT_ID "GCP Project ID (e.g. my-gcp-project)"
ask WORKLOAD_IDENTITY_POOL "Workload Identity Pool ID" "$DEFAULT_POOL"
ask WORKLOAD_IDENTITY_PROVIDER "Workload Identity Provider ID" "$DEFAULT_PROVIDER"
ask SERVICE_ACCOUNT_NAME "Service Account name (without domain)" "$DEFAULT_SA_NAME"
require_values PROJECT_ID WORKLOAD_IDENTITY_POOL WORKLOAD_IDENTITY_PROVIDER SERVICE_ACCOUNT_NAME

SA_EMAIL="$(sa_email "$SERVICE_ACCOUNT_NAME" "$PROJECT_ID")"
ISSUES=0

ok() { echo "  [ok]   $1"; }
bad() {
  echo "  [fail] $1"
  ISSUES=$((ISSUES + 1))
}

echo ""
echo "Project: $PROJECT_ID ($(project_number "$PROJECT_ID"))"

# APIs
echo ""
echo "APIs"
ENABLED_APIS="$(gcloud services list --enabled --project="$PROJECT_ID" --format="value(config.name)")"
for api in $REQUIRED_APIS; do
  if echo "$ENABLED_APIS" | grep -qx "$api"; then ok "$api"; else bad "$api is not enabled"; fi
done

# Pool and provider
echo ""
echo "Workload Identity"
POOL_STATE="$(pool_state "$PROJECT_ID" "$WORKLOAD_IDENTITY_POOL")"
if [[ "$POOL_STATE" == "ACTIVE" ]]; then
  ok "pool $WORKLOAD_IDENTITY_POOL is ACTIVE"
else
  bad "pool $WORKLOAD_IDENTITY_POOL: ${POOL_STATE:-not found}"
fi

PROVIDER_STATE="$(provider_state "$PROJECT_ID" "$WORKLOAD_IDENTITY_POOL" "$WORKLOAD_IDENTITY_PROVIDER")"
if [[ "$PROVIDER_STATE" == "ACTIVE" ]]; then
  ok "provider $WORKLOAD_IDENTITY_PROVIDER is ACTIVE"
  CONDITION="$(provider_condition "$PROJECT_ID" "$WORKLOAD_IDENTITY_POOL" "$WORKLOAD_IDENTITY_PROVIDER")"
  echo "         condition: ${CONDITION:-<none>}"
  check() { if [[ "$1" == "yes" ]]; then ok "$2"; else bad "$3"; fi; }
  has() { if [[ "$CONDITION" == *"$1"* ]]; then echo yes; else echo no; fi; }

  check "$(has repository_owner_id)" "condition filters by owner ID" "condition does not filter by owner ID"
  check "$(has assertion.ref)" "condition filters by ref" "condition does not filter by ref (any branch is accepted)"
  check "$(has event_name)" "condition filters by event" "condition does not filter by event (pull_request_target is accepted)"

  if provider_maps_repository "$PROJECT_ID" "$WORKLOAD_IDENTITY_POOL" "$WORKLOAD_IDENTITY_PROVIDER"; then
    ok "attribute.repository is mapped"
  else
    bad "attribute.repository is not mapped (repository bindings cannot match)"
  fi
else
  bad "provider $WORKLOAD_IDENTITY_PROVIDER: ${PROVIDER_STATE:-not found}"
fi

# Service Account
echo ""
echo "Service Account $SA_EMAIL"
if sa_exists "$SA_EMAIL" "$PROJECT_ID"; then
  ok "exists"

  USER_KEYS="$(gcloud iam service-accounts keys list --iam-account="$SA_EMAIL" \
    --project="$PROJECT_ID" --managed-by=user --format="value(name.basename())")"
  if [[ -z "$USER_KEYS" ]]; then
    ok "no user-managed keys"
  else
    bad "has user-managed keys (delete them): $(echo "$USER_KEYS" | tr '\n' ' ')"
  fi

  echo ""
  echo "  Repositories that can impersonate it (roles/iam.workloadIdentityUser):"
  MEMBERS="$(sa_wif_members "$SA_EMAIL" "$PROJECT_ID")"
  if [[ -z "$MEMBERS" ]]; then
    echo "    (none)"
  else
    for member in $MEMBERS; do
      echo "    $member"
    done
  fi

  echo ""
  echo "  Secrets it can read (roles/secretmanager.secretAccessor):"
  FOUND_SECRET="no"
  for secret in $(list_secrets "$PROJECT_ID"); do
    if secret_has_accessor "$secret" "$PROJECT_ID" "$SA_EMAIL"; then
      echo "    $secret"
      FOUND_SECRET="yes"
    fi
  done
  [[ "$FOUND_SECRET" == "yes" ]] || echo "    (none)"
  echo ""
  echo "  Every repository above can read every secret above."
else
  bad "not found"
fi

echo ""
if [[ "$ISSUES" -eq 0 ]]; then
  echo "=== Audit finished: no issues found. ==="
else
  echo "=== Audit finished: $ISSUES issue(s) found. ==="
  exit 1
fi
