#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# Restore Deleted Service Account Script
# Description: Undeletes a Service Account removed less than 30 days ago.
#              The unique ID is printed by teardown-wif-gcp.sh; when you do not
#              have it, the script looks it up in the Admin Activity audit logs
#              (requires permission to read logs, e.g. roles/logging.viewer).
#
# Notes:
#   - After 30 days the deletion is permanent and cannot be undone.
#   - If a new Service Account with the same email was created in the meantime,
#     the old one cannot be restored.
#   - Review the project roles after restoring: some bindings may need to be granted again.
# ==============================================================================

# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

require_cmd gcloud

log_title "Restore Deleted Service Account"
announce_dry_run

ask PROJECT_ID "GCP Project ID (e.g. my-gcp-project)"
ask SERVICE_ACCOUNT_NAME "Deleted Service Account name (without domain)" "$DEFAULT_SA_NAME"
require_values PROJECT_ID SERVICE_ACCOUNT_NAME

SA_EMAIL="$(sa_email "$SERVICE_ACCOUNT_NAME" "$PROJECT_ID")"

if sa_exists "$SA_EMAIL" "$PROJECT_ID"; then
  echo "'$SA_EMAIL' exists. Nothing to restore."
  exit 0
fi

# Unique ID: from the environment (printed by the teardown) or from the audit logs
if [[ -z "${SA_UNIQUE_ID:-}" ]]; then
  echo ""
  log_step "check" "Looking for the deletion of '$SA_EMAIL' in the last 30 days of audit logs..."
  SA_UNIQUE_ID="$(gcloud logging read \
    "protoPayload.methodName=\"google.iam.admin.v1.DeleteServiceAccount\" AND protoPayload.request.name:\"$SA_EMAIL\"" \
    --project="$PROJECT_ID" \
    --freshness=30d \
    --order=desc \
    --limit=1 \
    --format="value(protoPayload.resourceName.basename())" 2>/dev/null || true)"

  if [[ -z "$SA_UNIQUE_ID" ]]; then
    log_warn "no deletion found for '$SA_EMAIL'. Recent Service Account deletions in this project:"
    gcloud logging read \
      'protoPayload.methodName="google.iam.admin.v1.DeleteServiceAccount"' \
      --project="$PROJECT_ID" \
      --freshness=30d \
      --order=desc \
      --limit=10 \
      --format="table(timestamp, protoPayload.request.name, protoPayload.resourceName.basename():label=UNIQUE_ID)" || true
    ask SA_UNIQUE_ID "Unique ID to restore (21 digits)"
  fi
fi

[[ "$SA_UNIQUE_ID" =~ ^[0-9]{21}$ ]] || die "unique ID must have 21 digits. Got: '$SA_UNIQUE_ID'"

echo ""
echo "=== Restore Summary ==="
echo "PROJECT_ID      : $PROJECT_ID"
echo "SERVICE_ACCOUNT : $SA_EMAIL"
echo "UNIQUE_ID       : $SA_UNIQUE_ID"
echo ""

confirm "Restore this Service Account?" || {
  echo "Operation cancelled by user."
  exit 0
}

log_step "1/2" "Undeleting Service Account..."
run gcloud iam service-accounts undelete "$SA_UNIQUE_ID" --project="$PROJECT_ID"

log_step "2/2" "Project roles currently granted to '$SA_EMAIL':"
if [[ "${DRY_RUN:-}" != "1" ]]; then
  ROLES="$(gcloud projects get-iam-policy "$PROJECT_ID" \
    --flatten="bindings[].members" \
    --filter="bindings.members:$SA_EMAIL" \
    --format="value(bindings.role)" || true)"
  if [[ -z "$ROLES" ]]; then
    log_info "(none) If it had project roles before, grant them again."
  fi
  for role in $ROLES; do
    log_info "$role"
  done
fi

echo ""
echo "=== '$SA_EMAIL' restored. ==="
echo "Test what depends on it (deploys, Cloud Functions, Admin SDK) before moving on."
