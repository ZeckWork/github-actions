# GitHub Actions

Reusable GitHub Actions and automation scripts for cloud CI/CD. Every component follows the same rules: short-lived OIDC credentials instead of stored keys, least-privilege permissions, and third-party actions pinned by commit SHA.

| Cloud | Status | Components |
| :--- | :---: | :--- |
| GCP | Available | `gcp-wif-secret-fetcher` action, Secret Manager and Workload Identity Federation scripts |
| AWS | Planned | |
| Azure | Planned | |

The GCP components are the companion of the post [**Keyless**](https://zeck.work/posts/gcp-secrets-workflows/) ([PT](https://zeck.work/pt/posts/gcp-secrets-workflows/)) on zeck.work. The post explains every command; the scripts here run the same steps for you.

---

## Overview (GCP)

Keep your workflow secrets (API tokens, npm or PyPI tokens, database URLs, any value a pipeline needs) in GCP Secret Manager instead of GitHub Secrets, and let workflows read them without storing any credential in GitHub.

Each run authenticates with a short-lived OIDC token issued by GitHub. GCP checks who is asking (owner, branch, event, repository) before allowing the read:

```text
GitHub Actions run ──OIDC token──▶ WIF provider (owner + main + push/workflow_dispatch)
                                        │
                                        ▼
                     repository binding (roles/iam.workloadIdentityUser)
                                        │
                                        ▼
                     Service Account ──roles/secretmanager.secretAccessor──▶ secret
```

* **One place for every secret.** Rotate once, and every repository reads the new version.
* **Nothing to leak from GitHub.** The workflow only knows identifiers (provider and Service Account email), which grant nothing on their own.
* **Per-secret access.** The Service Account in the diagram is only the identity the run borrows for a few minutes; it is granted access to specific secrets, never to the whole project.

> **Tip:** if the value you were about to store is a key for a GCP Service Account (for example a Firebase deploy key), you do not need it at all. Workload Identity Federation can let the workflow act as that Service Account directly, with no key involved.

---

## Directory Structure

```text
github-actions/
├── .github/
│   ├── actions/
│   │   └── gcp-wif-secret-fetcher/
│   │       └── action.yml             # Composite action: WIF auth + secret fetch
│   ├── workflows/
│   │   └── lint.yml                   # shellcheck, actionlint and zizmor on every PR
│   ├── dependabot.yml                 # Keeps SHA-pinned actions and linters up to date
│   └── requirements-lint.txt
├── examples/
│   └── deploy.yml                     # Complete workflow using the composite action
├── scripts/
│   └── gcp/
│       ├── lib.sh                     # Shared helpers (sourced by every script)
│       ├── create-secret.sh           # Creates a secret in GCP Secret Manager
│       ├── setup-wif-gcp.sh           # Provisions WIF pool, provider, Service Account and IAM bindings
│       ├── bind-repo-wif.sh           # Lets another repository read a secret
│       ├── unbind-repo-wif.sh         # Removes a repository's access
│       ├── rotate-secret.sh           # Adds a new secret version and disables the old ones
│       ├── audit-wif-gcp.sh           # Read-only report: which repository can read which secret
│       ├── teardown-wif-gcp.sh        # Undoes everything the setup created
│       └── restore-service-account.sh # Undeletes a Service Account (within 30 days)
├── CODEOWNERS
└── README.md
```

---

## Requirements

* `bash` (the 3.2 shipped with macOS works) and the [gcloud CLI](https://cloud.google.com/sdk/docs/install), logged in with `gcloud auth login` using **your own account** (never a Service Account key).
* Permission to manage Workload Identity pools, Service Accounts and secrets in the project. `Owner` covers everything.
* Optional: the [GitHub CLI](https://cli.github.com/) (`gh`), used to look up the numeric owner ID. Without it, the script asks for the ID.

---

## Quick start

```bash
# 1. Store the secret (typed hidden or read from a file)
./scripts/gcp/create-secret.sh

# 2. Enable APIs, create the Service Account, pool and provider, and let the first repository read the secret
./scripts/gcp/setup-wif-gcp.sh

# 3. Let another repository (same owner) read a secret
./scripts/gcp/bind-repo-wif.sh

# 4. Check the result: APIs, provider condition, bound repositories, readable secrets
./scripts/gcp/audit-wif-gcp.sh
```

`setup-wif-gcp.sh` and `bind-repo-wif.sh` print a ready-to-use workflow at the end. See [`examples/deploy.yml`](examples/deploy.yml) for the commented version.

**Read the scripts before running them.** Every script shows a summary and asks for confirmation before changing anything.

---

## Scripts

| Script | What it does | Changes resources |
| :--- | :--- | :---: |
| `create-secret.sh` | Creates a secret from typed text (hidden) or a file. If the secret exists, warns that adding a version is a rotation. | Yes |
| `setup-wif-gcp.sh` | Enables APIs, creates the Service Account, pool and provider, binds the repository and grants access to one secret. Idempotent: reuses what exists, offers to restore soft-deleted pools/providers and to update an outdated provider condition. | Yes |
| `bind-repo-wif.sh` | Binds one more repository and grants access to one secret. Refuses to continue if the pool, provider, Service Account or secret is missing, and warns when the provider would reject the repository's owner. | Yes |
| `unbind-repo-wif.sh` | Removes a repository's access. | Yes |
| `rotate-secret.sh` | Adds a new version, then (after you confirm your workflows work) **disables** the previous ones. Never destroys versions. | Yes |
| `audit-wif-gcp.sh` | Read-only report. Exits with code 1 if it finds an issue (missing API, weak condition, user-managed keys...). | No |
| `teardown-wif-gcp.sh` | Removes secret access, optionally deletes secrets, then deletes the Service Account, provider and pool. Requires typing the project ID. Only deletes Service Accounts created by `setup-wif-gcp.sh`; any other one (and every `firebase-*` one) is kept, and only its bindings to the pool are removed. | Yes |
| `restore-service-account.sh` | Undeletes a Service Account deleted less than 30 days ago, using the unique ID printed by the teardown or found in the audit logs. | Yes |

### Non-interactive use and dry run

Every prompt can be answered by an environment variable with the same name, and two switches change the behavior of all scripts:

```bash
# Print every gcloud command that would change something, without running it
DRY_RUN=1 PROJECT_ID=my-project REPO=my-org/my-repo SECRET_NAME=API_TOKEN \
  ./scripts/gcp/setup-wif-gcp.sh

# Answer "yes" to every y/N question (the teardown still asks you to type the project ID)
ASSUME_YES=1 ./scripts/gcp/bind-repo-wif.sh
```

Variables: `PROJECT_ID`, `REPO`, `WORKLOAD_IDENTITY_POOL`, `WORKLOAD_IDENTITY_PROVIDER`, `SERVICE_ACCOUNT_NAME`, `SECRET_NAME`, `OWNER_ID`, `SECRETS_TO_DELETE`, `SA_UNIQUE_ID`.

Defaults: pool `github-actions-pool`, provider `github-actions-provider`, Service Account `github-secrets-reader`.

---

## Composite action: `gcp-wif-secret-fetcher`

```yaml
jobs:
  deploy:
    runs-on: ubuntu-latest
    permissions:
      contents: read
      id-token: write   # required: lets GitHub issue the OIDC token
    steps:
      - uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7.0.1
        with:
          persist-credentials: false

      - name: Fetch API token
        id: api_token
        uses: ZeckWork/github-actions/.github/actions/gcp-wif-secret-fetcher@<COMMIT_SHA>
        with:
          gcp_project_id: ${{ vars.GCP_PROJECT_ID }}
          wif_provider: ${{ vars.GCP_WIF_PROVIDER }}
          service_account: ${{ vars.GCP_SA_EMAIL }}
          secret_name: API_TOKEN
          # secret_version: "3"   # optional, defaults to latest

      - run: ./deploy.sh
        env:
          API_TOKEN: ${{ steps.api_token.outputs.secret_value }}
```

| Input | Required | Description |
| :--- | :---: | :--- |
| `gcp_project_id` | Yes | GCP project ID |
| `wif_provider` | Yes | Full provider path: `projects/<NUMBER>/locations/global/workloadIdentityPools/<POOL>/providers/<PROVIDER>` |
| `service_account` | Yes | Email of the Service Account the run acts as (the one with access to the secret) |
| `secret_name` | Yes | Secret name in Secret Manager |
| `secret_version` | No | Version to read (default `latest`) |

| Output | Description |
| :--- | :--- |
| `secret_value` | The secret value. The step fails if it is missing or empty. |

* **Pin the action to a commit SHA**, never to `main`: a branch or tag can be moved.
* **Run `actions/checkout` before the action**: `auth` writes its credentials file into the workspace.
* **One secret per call.** For more secrets, call the action again with another step `id`.
* **Pass the value through `env`**, never interpolate it inside a `run:` script.

---

## What the provider accepts

The provider created by `setup-wif-gcp.sh` uses this condition:

```text
assertion.repository_owner_id == '<OWNER_ID>'
  && assertion.ref == 'refs/heads/main'
  && assertion.event_name in ['push', 'workflow_dispatch']
```

* Only repositories of one owner, identified by the **numeric** ID (names can be reused, IDs cannot).
* Only the `main` branch: feature branches, pull requests and **tags** (`refs/tags/...`) are rejected.
* Only `push` and `workflow_dispatch`: this also blocks `pull_request_target`, which runs with `ref` set to the base branch.

Each repository is then authorized individually by `bind-repo-wif.sh`.

> **Shared access:** every repository bound to the same Service Account can read every secret that Service Account can read. If a repository needs secrets the others must not see, use a dedicated Service Account for it (`SERVICE_ACCOUNT_NAME=...`). Run `audit-wif-gcp.sh` to see which repository can read which secret.

---

## Test cycle: tear down, follow the post, tear down, use the scripts

```bash
# Undo everything (asks you to type the project ID)
./scripts/gcp/teardown-wif-gcp.sh

# ...follow the post by hand...

# Undo again, then reproduce it with the scripts
./scripts/gcp/teardown-wif-gcp.sh
./scripts/gcp/create-secret.sh
./scripts/gcp/setup-wif-gcp.sh
./scripts/gcp/audit-wif-gcp.sh
```

* Deleted pools and providers stay **reserved for 30 days**. Running `setup-wif-gcp.sh` with the same IDs offers to restore them (`undelete`), then checks the condition.
* Deleting a secret is **permanent**. The teardown only deletes the secrets you list.
* The teardown **never deletes a Service Account it did not create**. If you pointed the setup at an existing one (for example the `firebase-adminsdk-*` account Firebase creates), it is kept and only its bindings to the pool are removed.
* A deleted Service Account can be restored for **30 days** with `restore-service-account.sh`. The teardown prints the command with the unique ID.
* Enabled APIs are left enabled.
* What to test after each setup:
  * push to `main` → the secret is fetched;
  * push to a feature branch → `rejected by the attribute condition`;
  * pull request → rejected;
  * a second repository with only `bind-repo-wif.sh` → the secret is fetched.

---

## Development

The `Lint` workflow runs on every pull request:

* `bash -n` and [`shellcheck`](https://www.shellcheck.net/) on every script;
* [`actionlint`](https://github.com/rhysd/actionlint) on the workflows and the example;
* [`zizmor`](https://docs.zizmor.sh/) (GitHub Actions security linter) on the workflows, the composite action and the example.

Dependabot keeps the SHA-pinned actions and the linters up to date, with a 7-day cooldown before adopting new releases.

---

## Security

See [SECURITY.md](SECURITY.md).
