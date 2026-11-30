#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# Rotate GCP Secret Version Script
# Description: Adds a new payload version and, after you confirm your workflows
#              work with it, disables (never destroys) the previous versions.
# ==============================================================================

# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

require_cmd gcloud

log_title "Rotate GCP Secret Manager Payload"
announce_dry_run

ask PROJECT_ID "GCP Project ID (e.g. my-gcp-project)"
ask SECRET_NAME "Secret name to rotate"
require_values PROJECT_ID SECRET_NAME

secret_exists "$SECRET_NAME" "$PROJECT_ID" ||
  die "secret '$SECRET_NAME' does not exist in project '$PROJECT_ID'."

echo ""
TEMP_FILE="$(mktemp)"
trap 'rm -f "$TEMP_FILE"' EXIT
read_secret_payload "$TEMP_FILE"

echo ""
log_step "1/2" "Uploading new version for '$SECRET_NAME'..."
if [[ "${DRY_RUN:-}" == "1" ]]; then
  run gcloud secrets versions add "$SECRET_NAME" --project="$PROJECT_ID" --data-file="$TEMP_FILE"
  NEW_VERSION="<new-version>"
else
  NEW_VERSION="$(gcloud secrets versions add "$SECRET_NAME" \
    --project="$PROJECT_ID" \
    --data-file="$TEMP_FILE" \
    --format="value(name.basename())")"
fi
log_info "New version: $NEW_VERSION"

echo ""
log_step "2/2" "Run your workflows now and confirm they work with version $NEW_VERSION."
if confirm "Disable all previous ENABLED versions?"; then
  # Compare whole lines (grep -x) so version 1 never matches version 10
  OLD_VERSIONS="$(gcloud secrets versions list "$SECRET_NAME" \
    --project="$PROJECT_ID" \
    --filter="state=ENABLED" \
    --format="value(name.basename())" | grep -vx "$NEW_VERSION" || true)"

  if [[ -z "$OLD_VERSIONS" ]]; then
    log_info "No previous enabled versions."
  fi

  for ver in $OLD_VERSIONS; do
    log_info "Disabling version $ver"
    run gcloud secrets versions disable "$ver" \
      --secret="$SECRET_NAME" \
      --project="$PROJECT_ID" \
      --quiet
  done
  log_info "Disabled versions can be restored with: gcloud secrets versions enable <VERSION> --secret=$SECRET_NAME"
fi

echo ""
echo "Reminder: revoke the old value at its source (npm, PyPI, API provider...)."
echo "Disabling a version in GCP does not invalidate the old credential."
echo ""
echo "=== Secret '$SECRET_NAME' Rotated Successfully! ==="
