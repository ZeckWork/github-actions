#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# Workload Identity Federation (WIF) Teardown Script
# Description: Undoes what setup-wif-gcp.sh / bind-repo-wif.sh created, in a safe
#              order: secret access -> (optional) secrets -> Service Account ->
#              provider -> pool. Enabled APIs are left as they are.
#
# Notes:
#   - Deleted pools and providers stay reserved for 30 days. Running
#     setup-wif-gcp.sh again with the same IDs offers to restore them.
#   - Deleting a secret is permanent. It is opt-in and asked per run.
#   - Only Service Accounts created by setup-wif-gcp.sh (display name
#     "GitHub Actions secrets reader") are deleted. Any other Service Account,
#     and every Firebase one (firebase-*), is kept: only this pool's bindings
#     are removed from it.
#   - A deleted Service Account can be restored for 30 days with
#     restore-service-account.sh. The teardown prints its unique ID.
# ==============================================================================

# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

require_cmd gcloud

log_title "Workload Identity Federation Teardown"
announce_dry_run

ask PROJECT_ID "GCP Project ID (e.g. my-gcp-project)"
ask WORKLOAD_IDENTITY_POOL "Workload Identity Pool ID" "$DEFAULT_POOL"
ask WORKLOAD_IDENTITY_PROVIDER "Workload Identity Provider ID" "$DEFAULT_PROVIDER"
ask SERVICE_ACCOUNT_NAME "Service Account name (without domain)" "$DEFAULT_SA_NAME"
ask SECRETS_TO_DELETE "Secrets to DELETE permanently (space-separated, empty to keep all)"

require_values PROJECT_ID WORKLOAD_IDENTITY_POOL WORKLOAD_IDENTITY_PROVIDER SERVICE_ACCOUNT_NAME

SA_EMAIL="$(sa_email "$SERVICE_ACCOUNT_NAME" "$PROJECT_ID")"

# Discover what exists, so the plan shows only real changes
echo ""
log_step "check" "Inspecting current resources..."
project_number "$PROJECT_ID" >/dev/null

POOL_STATE="$(pool_state "$PROJECT_ID" "$WORKLOAD_IDENTITY_POOL")"
PROVIDER_STATE="$(provider_state "$PROJECT_ID" "$WORKLOAD_IDENTITY_POOL" "$WORKLOAD_IDENTITY_PROVIDER")"

SA_ACTION="skip" # delete | keep | skip
SA_KEEP_REASON=""
SA_UNIQUE_ID=""
SA_POOL_MEMBERS=""
SECRETS_WITH_ACCESS=""
if sa_exists "$SA_EMAIL" "$PROJECT_ID"; then
  SA_UNIQUE_ID="$(sa_field "$SA_EMAIL" "$PROJECT_ID" uniqueId)"
  SA_DISPLAY_NAME="$(sa_field "$SA_EMAIL" "$PROJECT_ID" displayName)"

  if is_firebase_service_account "$SERVICE_ACCOUNT_NAME"; then
    SA_ACTION="keep"
    SA_KEEP_REASON="created by Firebase; other services depend on it"
  elif [[ "$SA_DISPLAY_NAME" != "$SCRIPT_SA_DISPLAY_NAME" ]]; then
    SA_ACTION="keep"
    SA_KEEP_REASON="not created by setup-wif-gcp.sh (display name: '${SA_DISPLAY_NAME:-<empty>}')"
  else
    SA_ACTION="delete"
  fi

  for secret in $(list_secrets "$PROJECT_ID"); do
    if secret_has_accessor "$secret" "$PROJECT_ID" "$SA_EMAIL"; then
      SECRETS_WITH_ACCESS="$SECRETS_WITH_ACCESS $secret"
    fi
  done

  # Repository bindings that point to this pool (removed when the SA is kept)
  for member in $(sa_wif_members "$SA_EMAIL" "$PROJECT_ID"); do
    if [[ "$member" == *"/workloadIdentityPools/$WORKLOAD_IDENTITY_POOL/"* ]]; then
      SA_POOL_MEMBERS="$SA_POOL_MEMBERS $member"
    fi
  done
fi

if [[ "$SA_ACTION" == "keep" ]]; then
  echo ""
  log_warn "Service Account '$SA_EMAIL' will NOT be deleted: $SA_KEEP_REASON."
  log_info "Only its access to the listed secrets and its bindings to pool '$WORKLOAD_IDENTITY_POOL' are removed."
  if ! is_firebase_service_account "$SERVICE_ACCOUNT_NAME"; then
    # ASSUME_YES does not apply here on purpose
    read -r -p "Delete it anyway? Type 'delete' to confirm, anything else keeps it: " __force_delete || true
    if [[ "${__force_delete:-}" == "delete" ]]; then
      SA_ACTION="delete"
    fi
  fi
fi

case "$SA_ACTION" in
delete) SA_PLAN="DELETE $SA_EMAIL (unique ID $SA_UNIQUE_ID)" ;;
keep) SA_PLAN="keep $SA_EMAIL; remove bindings to pool '$WORKLOAD_IDENTITY_POOL':${SA_POOL_MEMBERS:- (none)}" ;;
*) SA_PLAN="$SA_EMAIL (not found)" ;;
esac

SECRETS_FOUND=""
for secret in $SECRETS_TO_DELETE; do
  if secret_exists "$secret" "$PROJECT_ID"; then
    SECRETS_FOUND="$SECRETS_FOUND $secret"
  else
    log_warn "secret '$secret' not found. It will be skipped."
  fi
done

echo ""
echo "=== Teardown Plan ==="
echo "PROJECT_ID                 : $PROJECT_ID"
echo "Remove SA access from      :${SECRETS_WITH_ACCESS:- (none)}"
echo "DELETE secrets (permanent) :${SECRETS_FOUND:- (none)}"
echo "Service Account            : $SA_PLAN"
echo "Delete provider            : $WORKLOAD_IDENTITY_PROVIDER (state: ${PROVIDER_STATE:-not found})"
echo "Delete pool                : $WORKLOAD_IDENTITY_POOL (state: ${POOL_STATE:-not found})"
echo ""
echo "Every repository bound to this Service Account through this pool loses access to GCP."
echo "Deleted pools and providers stay reserved for 30 days (setup can restore them)."
echo ""

confirm_typed "$PROJECT_ID" "project ID"

# 1. Secret access first: after the SA is deleted, its bindings can no longer be removed by email
echo ""
log_step "1/5" "Removing Secret Accessor bindings for '$SA_EMAIL'..."
if [[ -z "$SECRETS_WITH_ACCESS" ]]; then
  log_info "Nothing to remove."
fi
for secret in $SECRETS_WITH_ACCESS; do
  log_info "$secret"
  run gcloud secrets remove-iam-policy-binding "$secret" \
    --project="$PROJECT_ID" \
    --member="serviceAccount:$SA_EMAIL" \
    --role="roles/secretmanager.secretAccessor" \
    --all \
    --format=none
done

# 2. Secrets (opt-in)
log_step "2/5" "Deleting secrets..."
if [[ -z "$SECRETS_FOUND" ]]; then
  log_info "Nothing to delete."
fi
for secret in $SECRETS_FOUND; do
  log_info "$secret"
  run gcloud secrets delete "$secret" --project="$PROJECT_ID" --quiet
done

# 3. Service Account: delete it (its workloadIdentityUser bindings go with it)
#    or, when it is kept, remove only the bindings that point to this pool
log_step "3/5" "Service Account..."
case "$SA_ACTION" in
delete)
  run gcloud iam service-accounts delete "$SA_EMAIL" --project="$PROJECT_ID" --quiet
  log_info "To restore it within 30 days:"
  log_info "  SA_UNIQUE_ID=$SA_UNIQUE_ID ./scripts/gcp/restore-service-account.sh"
  ;;
keep)
  log_info "Kept ($SA_KEEP_REASON)."
  if [[ -z "$SA_POOL_MEMBERS" ]]; then
    log_info "No bindings to pool '$WORKLOAD_IDENTITY_POOL'."
  fi
  for member in $SA_POOL_MEMBERS; do
    log_info "Removing binding: $member"
    run gcloud iam service-accounts remove-iam-policy-binding "$SA_EMAIL" \
      --project="$PROJECT_ID" \
      --role="roles/iam.workloadIdentityUser" \
      --member="$member" \
      --all \
      --format=none
  done
  ;;
*)
  log_info "Not found. Skipping."
  ;;
esac

# 4. Provider
log_step "4/5" "Deleting OIDC provider..."
if [[ "$PROVIDER_STATE" == "ACTIVE" ]]; then
  run gcloud iam workload-identity-pools providers delete "$WORKLOAD_IDENTITY_PROVIDER" \
    --project="$PROJECT_ID" --location="global" \
    --workload-identity-pool="$WORKLOAD_IDENTITY_POOL" --quiet
else
  log_info "State: ${PROVIDER_STATE:-not found}. Skipping."
fi

# 5. Pool
log_step "5/5" "Deleting Workload Identity Pool..."
if [[ "$POOL_STATE" == "ACTIVE" ]]; then
  run gcloud iam workload-identity-pools delete "$WORKLOAD_IDENTITY_POOL" \
    --project="$PROJECT_ID" --location="global" --quiet
else
  log_info "State: ${POOL_STATE:-not found}. Skipping."
fi

echo ""
echo "=== Teardown Completed! ==="
echo "Run ./scripts/gcp/audit-wif-gcp.sh to confirm nothing is left."
