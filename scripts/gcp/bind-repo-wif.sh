#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# Bind New GitHub Repository to Existing WIF Pool Script
# Description: Lets one more repository impersonate an existing Service Account
#              and read one secret. The pool and provider are not modified.
# ==============================================================================

# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

require_cmd gcloud

log_title "Bind New Repository to WIF & Secret Manager"
announce_dry_run

ask PROJECT_ID "GCP Project ID (e.g. my-gcp-project)"
ask REPO "New GitHub Repository (owner/repo, e.g. my-org/my-new-app)"
ask WORKLOAD_IDENTITY_POOL "Workload Identity Pool ID" "$DEFAULT_POOL"
ask WORKLOAD_IDENTITY_PROVIDER "Workload Identity Provider ID" "$DEFAULT_PROVIDER"
ask SERVICE_ACCOUNT_NAME "Service Account name (without domain)" "$DEFAULT_SA_NAME"
ask SECRET_NAME "Secret Manager secret name (e.g. MY_SECRET_NAME)"

require_values PROJECT_ID REPO WORKLOAD_IDENTITY_POOL WORKLOAD_IDENTITY_PROVIDER SERVICE_ACCOUNT_NAME SECRET_NAME
validate_repo "$REPO"

SA_EMAIL="$(sa_email "$SERVICE_ACCOUNT_NAME" "$PROJECT_ID")"

# Validate everything before asking for confirmation
echo ""
log_step "check" "Verifying existing setup..."
PROJECT_NUMBER="$(project_number "$PROJECT_ID")"

[[ "$(pool_state "$PROJECT_ID" "$WORKLOAD_IDENTITY_POOL")" == "ACTIVE" ]] ||
  die "pool '$WORKLOAD_IDENTITY_POOL' is not active. Run ./scripts/gcp/setup-wif-gcp.sh first."

[[ "$(provider_state "$PROJECT_ID" "$WORKLOAD_IDENTITY_POOL" "$WORKLOAD_IDENTITY_PROVIDER")" == "ACTIVE" ]] ||
  die "provider '$WORKLOAD_IDENTITY_PROVIDER' is not active. Run ./scripts/gcp/setup-wif-gcp.sh first."

sa_exists "$SA_EMAIL" "$PROJECT_ID" ||
  die "Service Account '$SA_EMAIL' not found. Run ./scripts/gcp/setup-wif-gcp.sh first."

secret_exists "$SECRET_NAME" "$PROJECT_ID" ||
  die "secret '$SECRET_NAME' not found. Create it first with ./scripts/gcp/create-secret.sh"

provider_maps_repository "$PROJECT_ID" "$WORKLOAD_IDENTITY_POOL" "$WORKLOAD_IDENTITY_PROVIDER" ||
  die "provider does not map attribute.repository, so a repository binding would never match. Re-run setup-wif-gcp.sh."

# The provider filters by owner: a repository from another owner would be bound but always rejected
OWNER_ID="${OWNER_ID:-$(github_owner_id "${REPO%%/*}")}"
CURRENT_CONDITION="$(provider_condition "$PROJECT_ID" "$WORKLOAD_IDENTITY_POOL" "$WORKLOAD_IDENTITY_PROVIDER")"
if [[ "$CURRENT_CONDITION" != *"assertion.repository_owner_id == '$OWNER_ID'"* ]]; then
  log_warn "the provider condition does not accept owner ID $OWNER_ID:"
  log_info "$CURRENT_CONDITION"
  log_info "The binding would be created, but every run from '$REPO' would be rejected."
  log_info "A provider accepts a single owner: create a separate provider for '${REPO%%/*}' with setup-wif-gcp.sh."
  confirm "Create the binding anyway?" || exit 1
fi

echo ""
echo "=== Configuration Summary ==="
echo "PROJECT_ID                : $PROJECT_ID ($PROJECT_NUMBER)"
echo "REPO                      : $REPO"
echo "WORKLOAD_IDENTITY_POOL    : $WORKLOAD_IDENTITY_POOL"
echo "WORKLOAD_IDENTITY_PROVIDER: $WORKLOAD_IDENTITY_PROVIDER"
echo "SERVICE_ACCOUNT           : $SA_EMAIL"
echo "SECRET_NAME               : $SECRET_NAME"
echo ""
warn_shared_service_account "$REPO" "$SA_EMAIL"
echo ""

confirm "Do you want to proceed and execute the gcloud commands?" || {
  echo "Operation cancelled by user."
  exit 0
}

echo ""
log_step "1/2" "Allowing '$REPO' to impersonate the Service Account..."
run gcloud iam service-accounts add-iam-policy-binding "$SA_EMAIL" \
  --project="$PROJECT_ID" \
  --role="roles/iam.workloadIdentityUser" \
  --member="$(repo_principal_set "$PROJECT_NUMBER" "$WORKLOAD_IDENTITY_POOL" "$REPO")" \
  --condition=None \
  --format=none

log_step "2/2" "Granting Secret Accessor on '$SECRET_NAME'..."
run gcloud secrets add-iam-policy-binding "$SECRET_NAME" \
  --project="$PROJECT_ID" \
  --member="serviceAccount:$SA_EMAIL" \
  --role="roles/secretmanager.secretAccessor" \
  --condition=None \
  --format=none

echo ""
echo "=== Binding Completed Successfully for $REPO! ==="
echo ""
print_workflow_snippet "$PROJECT_ID" \
  "$(wif_provider_resource "$PROJECT_NUMBER" "$WORKLOAD_IDENTITY_POOL" "$WORKLOAD_IDENTITY_PROVIDER")" \
  "$SA_EMAIL" "$SECRET_NAME"
