#!/usr/bin/env bash
# shellcheck disable=SC2034

# ==============================================================================
# Shared helpers for the GCP WIF scripts
# Description: Prompts, confirmations, dry-run, WIF naming rules and the workflow
#              snippet printed at the end of setup/bind. Sourced, never executed.
#
# Environment variables understood by every script:
#   DRY_RUN=1      Print the gcloud commands that change something instead of running them.
#   ASSUME_YES=1   Answer "yes" to every y/N confirmation (destructive steps still ask).
#   <VAR>=value    Any prompt variable (PROJECT_ID, REPO, ...) skips its prompt when set.
#
# Compatible with the bash 3.2 shipped with macOS.
# ==============================================================================

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
  echo "lib.sh is meant to be sourced by the other scripts, not executed." >&2
  exit 1
fi

# ------------------------------------------------------------------------------
# Defaults shared by all scripts (keep them in sync with the README)
# ------------------------------------------------------------------------------
readonly DEFAULT_POOL="github-actions-pool"
readonly DEFAULT_PROVIDER="github-actions-provider"
readonly DEFAULT_SA_NAME="github-secrets-reader"

# setup-wif-gcp.sh labels its Service Account with this display name. The teardown
# only deletes Service Accounts that carry it.
readonly SCRIPT_SA_DISPLAY_NAME="GitHub Actions secrets reader"

readonly GITHUB_OIDC_ISSUER="https://token.actions.githubusercontent.com"
readonly WIF_ATTRIBUTE_MAPPING="google.subject=assertion.sub,attribute.repository=assertion.repository"
readonly ACTION_REPO="ZeckWork/github-actions"

# Keep in sync with .github/workflows/lint.yml (updated by Dependabot) and examples/deploy.yml.
readonly CHECKOUT_USES="actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7.0.1"

readonly REQUIRED_APIS="iam.googleapis.com cloudresourcemanager.googleapis.com iamcredentials.googleapis.com sts.googleapis.com secretmanager.googleapis.com"

# ------------------------------------------------------------------------------
# Output
# ------------------------------------------------------------------------------
log_title() {
  echo "=== $1 ==="
  echo ""
}

log_step() {
  echo "[$1] $2"
}

log_info() {
  echo "    $1"
}

log_warn() {
  echo "Warning: $1" >&2
}

die() {
  echo "Error: $1" >&2
  exit 1
}

# ------------------------------------------------------------------------------
# Input
# ------------------------------------------------------------------------------

# ask VAR "Prompt" [default]
# (every read below ends in "|| true": an empty stdin means "use the default", not a crash)
# Reads a value into VAR. If VAR is already set in the environment, the prompt is skipped.
ask() {
  local __var="$1" __prompt="$2" __default="${3:-}" __input=""

  if [[ -n "${!__var:-}" ]]; then
    echo "$__prompt: ${!__var} (from environment)"
    return 0
  fi

  if [[ -n "$__default" ]]; then
    read -r -p "$__prompt [default: $__default]: " __input || true
  else
    read -r -p "$__prompt: " __input || true
  fi

  printf -v "$__var" '%s' "${__input:-$__default}"
}

# confirm "Question"  -> returns 0 on yes
confirm() {
  local __answer=""

  if [[ "${ASSUME_YES:-}" == "1" ]]; then
    echo "$1 (y/N): y (ASSUME_YES=1)"
    return 0
  fi

  read -r -p "$1 (y/N): " __answer || true
  [[ "$__answer" =~ ^[Yy]$ ]]
}

# confirm_typed "expected value" "What to type"
# Used before destructive operations. ASSUME_YES does not bypass it.
confirm_typed() {
  local __expected="$1" __label="$2" __answer=""

  if [[ "${DRY_RUN:-}" == "1" ]]; then
    echo "Dry run: skipping typed confirmation."
    return 0
  fi

  read -r -p "Type the $__label ('$__expected') to confirm: " __answer || true
  [[ "$__answer" == "$__expected" ]] || die "Confirmation did not match. Nothing was changed."
}

# require_values NAME [NAME...]  -> dies if any variable is empty
require_values() {
  local __name
  for __name in "$@"; do
    [[ -n "${!__name:-}" ]] || die "$__name is required and cannot be empty."
  done
}

require_cmd() {
  command -v "$1" >/dev/null 2>&1 || die "'$1' is required but was not found in PATH."
}

# read_secret_payload FILE  -> writes the secret value (typed or from a file) into FILE
read_secret_payload() {
  local __file="$1" __choice="" __value="" __path=""

  echo "Select input source:"
  echo "1) Enter text manually (hidden while typing)"
  echo "2) Read from a file (e.g. .env or a certificate)"
  read -r -p "Choice (1/2): " __choice || true

  case "$__choice" in
  1)
    read -r -s -p "Enter secret value: " __value || true
    echo ""
    [[ -n "$__value" ]] || die "Secret value cannot be empty."
    printf '%s' "$__value" >"$__file"
    ;;
  2)
    read -r -p "Path to file: " __path || true
    [[ -f "$__path" ]] || die "File '$__path' not found."
    [[ -s "$__path" ]] || die "File '$__path' is empty."
    cp "$__path" "$__file"
    ;;
  *)
    die "Invalid choice."
    ;;
  esac
}

# ------------------------------------------------------------------------------
# Execution
# ------------------------------------------------------------------------------

# run CMD [ARGS...]  -> executes, or only prints when DRY_RUN=1.
# Use it for every command that changes something. Read-only commands run directly.
run() {
  if [[ "${DRY_RUN:-}" == "1" ]]; then
    printf '    [dry-run]'
    printf ' %q' "$@"
    printf '\n'
    return 0
  fi
  "$@"
}

announce_dry_run() {
  if [[ "${DRY_RUN:-}" == "1" ]]; then
    echo "DRY_RUN=1: commands that change resources will be printed, not executed."
    echo ""
  fi
}

# ------------------------------------------------------------------------------
# Naming rules
# ------------------------------------------------------------------------------
sa_email() {
  printf '%s@%s.iam.gserviceaccount.com' "$1" "$2"
}

# wif_condition OWNER_ID
wif_condition() {
  printf "assertion.repository_owner_id == '%s' && assertion.ref == 'refs/heads/main' && assertion.event_name in ['push', 'workflow_dispatch']" "$1"
}

# wif_provider_resource PROJECT_NUMBER POOL PROVIDER
wif_provider_resource() {
  printf 'projects/%s/locations/global/workloadIdentityPools/%s/providers/%s' "$1" "$2" "$3"
}

# repo_principal_set PROJECT_NUMBER POOL REPO
repo_principal_set() {
  printf 'principalSet://iam.googleapis.com/projects/%s/locations/global/workloadIdentityPools/%s/attribute.repository/%s' "$1" "$2" "$3"
}

validate_repo() {
  [[ "$1" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || die "Repository must be in the format owner/repo. Got: '$1'"
}

# ------------------------------------------------------------------------------
# Lookups (read-only)
# ------------------------------------------------------------------------------
project_number() {
  gcloud projects describe "$1" --format="value(projectNumber)"
}

# github_owner_id OWNER  -> numeric ID, via gh when available, otherwise asks
github_owner_id() {
  local __owner="$1" __id=""

  if command -v gh >/dev/null 2>&1; then
    __id=$(gh api "users/$__owner" --jq .id 2>/dev/null || true)
  fi

  if [[ -z "$__id" ]]; then
    read -r -p "Numeric GitHub ID for '$__owner' (gh api users/$__owner --jq .id): " __id || true
  fi

  [[ "$__id" =~ ^[0-9]+$ ]] || die "GitHub owner ID must be numeric. Got: '$__id'"
  printf '%s' "$__id"
}

# pool_state PROJECT POOL  -> ACTIVE, DELETED or empty when it does not exist
pool_state() {
  gcloud iam workload-identity-pools describe "$2" \
    --project="$1" --location="global" \
    --format="value(state)" 2>/dev/null || true
}

# provider_state PROJECT POOL PROVIDER  -> ACTIVE, DELETED or empty
provider_state() {
  gcloud iam workload-identity-pools providers describe "$3" \
    --project="$1" --location="global" --workload-identity-pool="$2" \
    --format="value(state)" 2>/dev/null || true
}

# provider_condition PROJECT POOL PROVIDER
provider_condition() {
  gcloud iam workload-identity-pools providers describe "$3" \
    --project="$1" --location="global" --workload-identity-pool="$2" \
    --format="value(attributeCondition)"
}

# provider_maps_repository PROJECT POOL PROVIDER  -> 0 when attribute.repository is mapped
provider_maps_repository() {
  gcloud iam workload-identity-pools providers describe "$3" \
    --project="$1" --location="global" --workload-identity-pool="$2" \
    --format="yaml(attributeMapping)" | grep -q "attribute.repository: assertion.repository"
}

sa_exists() {
  gcloud iam service-accounts describe "$1" --project="$2" >/dev/null 2>&1
}

# sa_field SA_EMAIL PROJECT FIELD  -> e.g. displayName, uniqueId
sa_field() {
  gcloud iam service-accounts describe "$1" --project="$2" --format="value($3)"
}

# is_firebase_service_account SA_NAME  -> 0 for Service Accounts created by Firebase
# (firebase-adminsdk-xxxxx and friends), which other parts of the project depend on.
is_firebase_service_account() {
  [[ "$1" == firebase-* ]]
}

secret_exists() {
  gcloud secrets describe "$1" --project="$2" >/dev/null 2>&1
}

# sa_wif_members SA_EMAIL PROJECT  -> one principalSet per line
sa_wif_members() {
  gcloud iam service-accounts get-iam-policy "$1" --project="$2" \
    --flatten="bindings[].members" \
    --filter="bindings.role:roles/iam.workloadIdentityUser" \
    --format="value(bindings.members)" 2>/dev/null || true
}

# secret_has_accessor SECRET PROJECT SA_EMAIL  -> 0 when the SA can read the secret
secret_has_accessor() {
  gcloud secrets get-iam-policy "$1" --project="$2" \
    --flatten="bindings[].members" \
    --filter="bindings.role:roles/secretmanager.secretAccessor" \
    --format="value(bindings.members)" 2>/dev/null | grep -qx "serviceAccount:$3"
}

list_secrets() {
  gcloud secrets list --project="$1" --format="value(name.basename())"
}

# ------------------------------------------------------------------------------
# Messages shared by setup and bind
# ------------------------------------------------------------------------------
warn_shared_service_account() {
  echo "Note: '$1' will be able to read every secret that '$2' can read."
  echo "      Use a dedicated Service Account if this repository needs isolation."
}

# action_ref  -> "<sha> # <tag>" when HEAD is tagged, "<sha>" otherwise
action_ref() {
  local __dir __sha __tag

  __dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  __sha=$(git -C "$__dir" rev-parse HEAD 2>/dev/null || true)

  if [[ -z "$__sha" ]]; then
    printf '<COMMIT_SHA>'
    return 0
  fi

  if [[ -n "$(git -C "$__dir" status --porcelain 2>/dev/null)" ]]; then
    log_warn "this checkout has local changes; pin a commit that exists on GitHub."
  elif [[ -z "$(git -C "$__dir" branch -r --contains "$__sha" 2>/dev/null)" ]]; then
    log_warn "commit $__sha is not on any remote branch; pin a commit that exists on GitHub."
  fi

  __tag=$(git -C "$__dir" describe --tags --exact-match "$__sha" 2>/dev/null || true)
  if [[ -n "$__tag" ]]; then
    printf '%s # %s' "$__sha" "$__tag"
  else
    printf '%s' "$__sha"
  fi
}

# print_workflow_snippet PROJECT_ID WIF_PROVIDER SA_EMAIL SECRET_NAME
print_workflow_snippet() {
  local __project_id="$1" __wif_provider="$2" __sa_email="$3" __secret_name="$4" __ref

  __ref="$(action_ref)"

  echo "Workflow example (see examples/deploy.yml for the commented version):"
  echo ""
  cat <<EOF
on:
  push:
    branches: [main]
  workflow_dispatch:

jobs:
  deploy:
    runs-on: ubuntu-latest
    permissions:
      contents: read
      id-token: write
    steps:
      - uses: ${CHECKOUT_USES}
        with:
          persist-credentials: false

      - name: Fetch secret via WIF
        id: gcp_secret
        uses: ${ACTION_REPO}/.github/actions/gcp-wif-secret-fetcher@${__ref}
        with:
          gcp_project_id: ${__project_id}
          wif_provider: ${__wif_provider}
          service_account: ${__sa_email}
          secret_name: ${__secret_name}

      - name: Deploy
        run: ./deploy.sh
        env:
          SECRET_VALUE: \${{ steps.gcp_secret.outputs.secret_value }}
EOF
  echo ""
  echo "The provider only accepts runs from 'main' triggered by push or workflow_dispatch."
}
