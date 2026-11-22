#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# Workload Identity Federation (WIF) Setup Script
# Description: Configures GCP WIF for GitHub Actions authentication without key files.
#              Idempotent: existing resources are reused, soft-deleted ones can be
#              restored, and a provider with an outdated condition can be updated.
# ==============================================================================

# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

require_cmd gcloud

log_title "Workload Identity Federation Setup (GCP <-> GitHub Actions)"
announce_dry_run

# 1. Collect inputs
ask PROJECT_ID "GCP Project ID (e.g. my-gcp-project)"
ask REPO "GitHub Repository (owner/repo, e.g. my-org/my-repo)"
ask WORKLOAD_IDENTITY_POOL "Workload Identity Pool ID" "$DEFAULT_POOL"
ask WORKLOAD_IDENTITY_PROVIDER "Workload Identity Provider ID" "$DEFAULT_PROVIDER"
ask SERVICE_ACCOUNT_NAME "Service Account name (without domain)" "$DEFAULT_SA_NAME"
ask SECRET_NAME "Secret Manager secret name (e.g. MY_SECRET_NAME)"

require_values PROJECT_ID REPO WORKLOAD_IDENTITY_POOL WORKLOAD_IDENTITY_PROVIDER SERVICE_ACCOUNT_NAME SECRET_NAME
validate_repo "$REPO"

OWNER="${REPO%%/*}"
OWNER_ID="${OWNER_ID:-$(github_owner_id "$OWNER")}"

SA_EMAIL="$(sa_email "$SERVICE_ACCOUNT_NAME" "$PROJECT_ID")"
EXPECTED_CONDITION="$(wif_condition "$OWNER_ID")"

# 2. Fail early, before anything is created
echo ""
log_step "check" "Verifying project and secret..."
PROJECT_NUMBER="$(project_number "$PROJECT_ID")"
if ! secret_exists "$SECRET_NAME" "$PROJECT_ID"; then
  die "secret '$SECRET_NAME' not found in '$PROJECT_ID'. Create it first with ./scripts/gcp/create-secret.sh"
fi

echo ""
echo "=== Configuration Summary ==="
echo "PROJECT_ID                : $PROJECT_ID ($PROJECT_NUMBER)"
echo "REPO                      : $REPO"
echo "OWNER_ID                  : $OWNER_ID"
echo "WORKLOAD_IDENTITY_POOL    : $WORKLOAD_IDENTITY_POOL"
echo "WORKLOAD_IDENTITY_PROVIDER: $WORKLOAD_IDENTITY_PROVIDER"
echo "SERVICE_ACCOUNT           : $SA_EMAIL"
echo "SECRET_NAME               : $SECRET_NAME"
echo "ATTRIBUTE_CONDITION       : $EXPECTED_CONDITION"
echo ""
warn_shared_service_account "$REPO" "$SA_EMAIL"
echo ""

confirm "Do you want to proceed and execute the gcloud commands?" || {
  echo "Operation cancelled by user."
  exit 0
}

# 3. APIs
echo ""
log_step "1/6" "Enabling required APIs..."
# shellcheck disable=SC2086 # REQUIRED_APIS is a space-separated list on purpose
run gcloud services enable $REQUIRED_APIS --project="$PROJECT_ID"

# 4. Service Account
log_step "2/6" "Checking/Creating Service Account..."
if sa_exists "$SA_EMAIL" "$PROJECT_ID"; then
  log_info "Service Account '$SA_EMAIL' already exists. Skipping creation."
else
  run gcloud iam service-accounts create "$SERVICE_ACCOUNT_NAME" \
    --project="$PROJECT_ID" \
    --display-name="$SCRIPT_SA_DISPLAY_NAME"
fi

# 5. Workload Identity Pool
log_step "3/6" "Checking/Creating Workload Identity Pool..."
case "$(pool_state "$PROJECT_ID" "$WORKLOAD_IDENTITY_POOL")" in
ACTIVE)
  log_info "Pool '$WORKLOAD_IDENTITY_POOL' already exists. Skipping creation."
  ;;
DELETED)
  log_warn "pool '$WORKLOAD_IDENTITY_POOL' was deleted and is still reserved (30 days)."
  confirm "Restore it with 'undelete'?" || die "Choose another pool ID or restore it before continuing."
  run gcloud iam workload-identity-pools undelete "$WORKLOAD_IDENTITY_POOL" \
    --project="$PROJECT_ID" --location="global"
  ;;
*)
  run gcloud iam workload-identity-pools create "$WORKLOAD_IDENTITY_POOL" \
    --project="$PROJECT_ID" \
    --location="global" \
    --display-name="GitHub Actions Pool"
  ;;
esac

# 6. OIDC Provider
log_step "4/6" "Checking/Creating OIDC Provider..."
PROVIDER_STATE="$(provider_state "$PROJECT_ID" "$WORKLOAD_IDENTITY_POOL" "$WORKLOAD_IDENTITY_PROVIDER")"

if [[ "$PROVIDER_STATE" == "DELETED" ]]; then
  log_warn "provider '$WORKLOAD_IDENTITY_PROVIDER' was deleted and is still reserved (30 days)."
  confirm "Restore it with 'undelete'? Its condition will be checked right after." ||
    die "Choose another provider ID or restore it before continuing."
  run gcloud iam workload-identity-pools providers undelete "$WORKLOAD_IDENTITY_PROVIDER" \
    --project="$PROJECT_ID" --location="global" \
    --workload-identity-pool="$WORKLOAD_IDENTITY_POOL"
  PROVIDER_STATE="ACTIVE"
fi

if [[ "$PROVIDER_STATE" == "ACTIVE" ]]; then
  CURRENT_CONDITION="$(provider_condition "$PROJECT_ID" "$WORKLOAD_IDENTITY_POOL" "$WORKLOAD_IDENTITY_PROVIDER" || true)"

  if [[ "$CURRENT_CONDITION" == "$EXPECTED_CONDITION" ]]; then
    log_info "Provider '$WORKLOAD_IDENTITY_PROVIDER' already exists with the expected condition."
  else
    echo "Provider exists with a different condition:"
    echo "  current : ${CURRENT_CONDITION:-<empty>}"
    echo "  expected: $EXPECTED_CONDITION"
    if confirm "Update provider condition and mapping?"; then
      run gcloud iam workload-identity-pools providers update-oidc "$WORKLOAD_IDENTITY_PROVIDER" \
        --project="$PROJECT_ID" --location="global" \
        --workload-identity-pool="$WORKLOAD_IDENTITY_POOL" \
        --attribute-mapping="$WIF_ATTRIBUTE_MAPPING" \
        --attribute-condition="$EXPECTED_CONDITION"
    else
      log_warn "provider kept its current condition. Other repositories may be rejected by bind-repo-wif.sh."
    fi
  fi
else
  run gcloud iam workload-identity-pools providers create-oidc "$WORKLOAD_IDENTITY_PROVIDER" \
    --project="$PROJECT_ID" \
    --location="global" \
    --workload-identity-pool="$WORKLOAD_IDENTITY_POOL" \
    --display-name="GitHub Actions Provider" \
    --attribute-mapping="$WIF_ATTRIBUTE_MAPPING" \
    --attribute-condition="$EXPECTED_CONDITION" \
    --issuer-uri="$GITHUB_OIDC_ISSUER"
fi

# 7. Repository -> Service Account
log_step "5/6" "Allowing '$REPO' to impersonate the Service Account..."
run gcloud iam service-accounts add-iam-policy-binding "$SA_EMAIL" \
  --project="$PROJECT_ID" \
  --role="roles/iam.workloadIdentityUser" \
  --member="$(repo_principal_set "$PROJECT_NUMBER" "$WORKLOAD_IDENTITY_POOL" "$REPO")" \
  --condition=None \
  --format=none

# 8. Service Account -> Secret
log_step "6/6" "Granting Secret Accessor on '$SECRET_NAME'..."
run gcloud secrets add-iam-policy-binding "$SECRET_NAME" \
  --project="$PROJECT_ID" \
  --member="serviceAccount:$SA_EMAIL" \
  --role="roles/secretmanager.secretAccessor" \
  --condition=None \
  --format=none

echo ""
echo "=== Setup Completed Successfully! ==="
echo ""
print_workflow_snippet "$PROJECT_ID" \
  "$(wif_provider_resource "$PROJECT_NUMBER" "$WORKLOAD_IDENTITY_POOL" "$WORKLOAD_IDENTITY_PROVIDER")" \
  "$SA_EMAIL" "$SECRET_NAME"
