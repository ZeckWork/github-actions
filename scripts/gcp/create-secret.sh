#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# Create Secret in GCP Secret Manager Script
# Description: Provisions a new secret from typed text or a file. If the secret
#              already exists, it asks before adding a version (that is a rotation).
# ==============================================================================

# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

require_cmd gcloud

log_title "Create GCP Secret Manager Entry"
announce_dry_run

ask PROJECT_ID "GCP Project ID (e.g. my-gcp-project)"
ask SECRET_NAME "New secret name (e.g. MY_APP_SECRET)"
require_values PROJECT_ID SECRET_NAME

[[ "$SECRET_NAME" =~ ^[A-Za-z0-9_-]{1,255}$ ]] ||
  die "secret names may only contain letters, numbers, '_' and '-' (up to 255 characters)."

SECRET_ALREADY_EXISTS="no"
if secret_exists "$SECRET_NAME" "$PROJECT_ID"; then
  SECRET_ALREADY_EXISTS="yes"
  log_warn "secret '$SECRET_NAME' already exists. Adding a version here is a rotation."
  log_info "Prefer ./scripts/gcp/rotate-secret.sh, which also disables the previous versions."
  confirm "Add a new version anyway?" || exit 0
fi

echo ""
TEMP_FILE="$(mktemp)"
trap 'rm -f "$TEMP_FILE"' EXIT
read_secret_payload "$TEMP_FILE"

echo ""
if [[ "$SECRET_ALREADY_EXISTS" == "yes" ]]; then
  log_step "1/2" "Secret '$SECRET_NAME' already exists. Skipping creation."
else
  log_step "1/2" "Creating secret '$SECRET_NAME'..."
  run gcloud secrets create "$SECRET_NAME" \
    --project="$PROJECT_ID" \
    --replication-policy="automatic"
fi

log_step "2/2" "Adding version payload to '$SECRET_NAME'..."
run gcloud secrets versions add "$SECRET_NAME" \
  --project="$PROJECT_ID" \
  --data-file="$TEMP_FILE"

echo ""
if confirm "Grant Secret Accessor on '$SECRET_NAME' to a Service Account now?"; then
  ask SERVICE_ACCOUNT_NAME "Service Account name (without domain)" "$DEFAULT_SA_NAME"
  SA_EMAIL="$(sa_email "$SERVICE_ACCOUNT_NAME" "$PROJECT_ID")"
  run gcloud secrets add-iam-policy-binding "$SECRET_NAME" \
    --project="$PROJECT_ID" \
    --member="serviceAccount:$SA_EMAIL" \
    --role="roles/secretmanager.secretAccessor" \
    --condition=None \
    --format=none
  echo "Note: every repository bound to '$SA_EMAIL' can now read '$SECRET_NAME'."
fi

echo ""
echo "=== Secret '$SECRET_NAME' Created & Payload Uploaded Successfully! ==="
