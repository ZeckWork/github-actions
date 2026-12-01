#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# Unbind GitHub Repository from WIF Script
# Description: Removes one repository's permission to impersonate the Service
#              Account. Secrets, the SA, the pool and the provider are untouched.
# ==============================================================================

# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

require_cmd gcloud

log_title "Unbind Repository from WIF"
announce_dry_run

ask PROJECT_ID "GCP Project ID (e.g. my-gcp-project)"
ask REPO "GitHub Repository to remove (owner/repo)"
ask WORKLOAD_IDENTITY_POOL "Workload Identity Pool ID" "$DEFAULT_POOL"
ask SERVICE_ACCOUNT_NAME "Service Account name (without domain)" "$DEFAULT_SA_NAME"

require_values PROJECT_ID REPO WORKLOAD_IDENTITY_POOL SERVICE_ACCOUNT_NAME
validate_repo "$REPO"

SA_EMAIL="$(sa_email "$SERVICE_ACCOUNT_NAME" "$PROJECT_ID")"

echo ""
log_step "check" "Looking up the binding..."
PROJECT_NUMBER="$(project_number "$PROJECT_ID")"
MEMBER="$(repo_principal_set "$PROJECT_NUMBER" "$WORKLOAD_IDENTITY_POOL" "$REPO")"

sa_exists "$SA_EMAIL" "$PROJECT_ID" || die "Service Account '$SA_EMAIL' not found."

if ! sa_wif_members "$SA_EMAIL" "$PROJECT_ID" | grep -qx "$MEMBER"; then
  echo "'$REPO' is not bound to '$SA_EMAIL' in pool '$WORKLOAD_IDENTITY_POOL'. Nothing to do."
  exit 0
fi

echo ""
echo "=== Unbind Summary ==="
echo "REPO            : $REPO"
echo "SERVICE_ACCOUNT : $SA_EMAIL"
echo "MEMBER          : $MEMBER"
echo ""

confirm "Remove this binding?" || {
  echo "Operation cancelled by user."
  exit 0
}

log_step "1/1" "Removing Workload Identity User binding..."
run gcloud iam service-accounts remove-iam-policy-binding "$SA_EMAIL" \
  --project="$PROJECT_ID" \
  --role="roles/iam.workloadIdentityUser" \
  --member="$MEMBER" \
  --all \
  --format=none

echo ""
echo "=== '$REPO' can no longer impersonate '$SA_EMAIL'. ==="
echo "Workflows in that repository will now fail at the authentication step."
