# Security Policy

## Supported Versions

Only the latest code on the `main` branch and active composite actions are currently supported for security updates. Consumers should pin the composite action to a commit SHA and update it when a fix is released.

| Component / Version | Supported |
| :--- | :---: |
| `main` branch | Yes |
| Custom feature branches | No |

---

## Security Architecture & Scope

This repository provides composite actions and shell scripts to automate authentication between GitHub Actions and Google Cloud Platform (GCP).

### Design Guiding Principles

1. **Short-Lived Credentials:** All authentication workflows utilize GCP Workload Identity Federation (WIF) via OIDC tokens. Long-lived Service Account keys (`.json`) are strictly avoided;
2. **Principle of Least Privilege:** The OIDC provider only accepts tokens from one owner (numeric `repository_owner_id`), from the `main` branch and from `push` or `workflow_dispatch` events. Each repository is then authorized individually on the Service Account (`attribute.repository`), and the Service Account only gets `roles/secretmanager.secretAccessor` on the requested secrets. Repositories that share a Service Account can read the same secrets, use a dedicated Service Account when isolation is required;
3. **Execution Safety:** The composite action fails instantly if a secret payload is missing or empty, and receives inputs through environment variables instead of interpolating them into scripts. Masking of the retrieved value is performed by `google-github-actions/get-secretmanager-secrets`;
4. **Supply Chain:** Every third-party action is pinned to a full commit SHA, updated by Dependabot with a cooldown. Workflows, the composite action and the scripts are linted with `shellcheck`, `actionlint` and `zizmor` on every pull request;
5. **Reversible Operations:** Scripts show a summary and ask for confirmation before changing resources, support `DRY_RUN=1`, disable (never destroy) old secret versions, and require typing the project ID before a teardown.

---

## Reporting a Vulnerability

If you discover a security vulnerability, misconfiguration in IAM policy generation, or credential exposure risks within this repository, please follow responsible disclosure practices.

**Do NOT open a public GitHub Issue for security vulnerabilities.**

### How to Submit

Send a report directly via email or security advisory:

* **Email:** `me@zeck.work`
* **GitHub Private Advisory:** Submit via the **Security** tab -> **Report a vulnerability** on this repository.

### What to Include in the Report

To help us assess and resolve the issue quickly, please include:

* A description of the vulnerability or security flaw;
* Steps to reproduce the issue or a proof-of-concept (PoC) workflow snippet;
* The potential impact (e.g., unauthorized access, IAM escalation, token leaks);
* Any suggested remediations or mitigations.

---

## Disclosure & Response Timeline

* **Initial Acknowledgment:** Within 48 hours of receiving the report.
* **Assessment & Fix:** Targeted within 7 to 14 days, depending on severity.
* **Public Release:** Security advisories and fixes will be committed directly to `main` once resolved.
