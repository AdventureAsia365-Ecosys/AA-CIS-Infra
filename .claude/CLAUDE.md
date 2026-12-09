# AA-CIS-Infra — Claude Code Context

Updated 19/10/2026 (S243, AA-889). Short, current rules only. History lives in git, Linear and the
AA-Ecosys session logs, not here.

**Read [`CONTEXT.md`](../CONTEXT.md) before any change** — layout, accounts, every module, OIDC roles,
how a change is applied and the boundaries ("apps own code, Infra owns resources"). The ecosystem view
is `AA-Ecosys/docs/ecosystem-architecture.md`; data rules are `AA-Ecosys/docs/architecture/data-standards/`.
This repo is **public** for now (root ADR 0014 amendment), like the app repos. Account IDs and resource
names are accepted here, but never write step-by-step privilege paths, which principal can read which
secret, or a statement that a protection is missing: put one line pointing to the Linear issue and keep
the detail in Linear or a private root audit.

## Where things are

- Workspace: `~/projects/AA-Ecosys/infra/AA-CIS-Infra` (own `.git`, org `AdventureAsia365-Ecosys`,
  default branch `main`).
- **Live root: `accounts/aa365/`** (acc2). CI runs plan/apply there. The old repo-root Terraform was
  removed in AA-587; the `main.tf.bak*` files left at the root are history (cleanup: AA-890). `envs/` was
  removed in AA-841 — do not recreate it.
- Other roots, applied by a human locally with MFA: `accounts/acc3-bedrock/` (acc3:
  Bedrock invoker kept behind acc1 + Batch + Cost Explorer reader), `accounts/acc1-bedrock/` (acc1: the Bedrock
  invoker since AA-1095, an alert-only spend guard since AA-1096 and the read-only cost role
  `AA1-CostExplorer-Reader` since AA-1197; root ADR 0001a Notes S278, S279, S299) and `accounts/management/`.

| Account | ID | Region | Profile | Holds |
|---|---|---|---|---|
| acc2 | 005097885195 | us-west-1 | `aa365-sso` (daily, Identity Center AA-Admin); `aa365-admin` = IAM user + MFA fallback / break-glass | all app infrastructure (only account with infra) |
| acc3 | 786888028788 | us-west-1 | `nghiep_aa365` | Bedrock satellite (behind acc1) + Cost Explorer reader |
| acc1 | 867490540162 | us-west-1 | `pqnghiep-admin` / `acc1-admin` (break-glass, chained from `aa365-admin` by design) | Bedrock chat serving (AA-1095) + read-only cost role (AA-1197); nothing else |

Always check first: `aws sts get-caller-identity --profile aa365-sso --region us-west-1` (session over:
`aws sso login --sso-session aa-mgmt-sso --no-browser`). AA-1004 S305: `aa365-sso` is the operator profile; keep
`aa365-admin` for the paths that admit only the MFA admin role by design (the WORKFORCE break-glass secret) and as the
fallback when Identity Center is unavailable. Tools default to `aa365-sso` and read `AA_AWS_PROFILE` first.

## Live state (pointers, not numbers — checked 19/10/2026)

- ECS cluster `aa-cis-dev-cluster`; services: root `.claude/CLAUDE.md` RESOURCES (CIS api / worker / admin, Booking
  api / admin, CRM api / web).
  Current revisions: `aws ecs describe-services --cluster aa-cis-dev-cluster --services aa-cis-dev-api aa-cis-dev-worker aa-booking-dev-api --profile aa365-sso --region us-west-1 --query 'services[].[serviceName,taskDefinition]' --output text`.
- RDS `aa-cis-dev-db` (PostgreSQL 15, `db.t4g.small`, parameter group `aa-cis-dev-pg15`), shared by all three apps.
- ALB `aa-cis-dev-alb` is **internet-facing** (AA-585); APIs enter through API Gateway + the VPC link NLB.
  Look IDs and DNS names up (CLI or Terraform outputs); do not paste them into docs.
- State backend for `accounts/aa365`: S3 bucket `aa-cis-tfstate-005097885195`, key `dev/terraform.tfstate`,
  S3 lockfile locking only (`use_lockfile`; the DynamoDB lock table is retired, AA-846); Terraform pinned
  exactly to the CI version (`required_version`); no profile in the backend block (CI uses OIDC). The bucket policy
  (`accounts/aa365/tfstate_protection.tf`, AA-1182) lets only the CI plan / apply roles and the admin (MFA role or Identity Center AA-Admin) read
  or write state; a change to that file is a local admin apply.
- Secrets: names, owners and readers are in `AA-Ecosys/docs/security/secrets-register.md` (AA-878). Never
  read a secret value; never list secret values in a doc.

## ECR — immutable, one tag per git SHA

Both repositories (`aa-cis-dev-api`, `aa-booking-dev-api`) are **IMMUTABLE** (AA-869). CIS deploys tag
`dev-<git sha>`, Booking tags the git SHA; each deploy registers a task-definition revision pinned to that
tag and the api and worker run the same SHA. The `:latest` in the Terraform task definitions is only a
placeholder (services ignore `task_definition`); never push or deploy `:latest`.

## How changes land

- Branch → PR → required CI (Terraform Plan, guards, gitleaks) → squash merge to `main`.
- **Merge rights (S241 D-13, data standards DM-11.5, v1.1 wording pending N-1):** in the dev phase the
  orchestrating agent merges its own PRs after green CI, infra and IAM included, after an agent review for
  risky changes; subagents never merge. From the first prod environment or paying tenant, Nghiệp approves
  every Terraform/IAM PR before merge.
- **Apply is deliberate, never on merge:** `terraform-apply.yml` (manual dispatch, `environment: dev` (named `prod` before AA-1023),
  role `aa-cis-infra-tf-apply`) or locally from `accounts/aa365/` with exported admin credentials, never a bare
  `export $(…)` (a failed command prints the whole environment, S244): use the `bash -c` recipe with
  `aws configure export-credentials ... --format env-no-export` and `env -u AWS_PROFILE` in AA-Ecosys
  `docs/onboarding.md`.
  `terraform plan` before every apply; read the plan for destroys.
- Bootstrap objects (CI roles, both permission boundaries, the OIDC provider, `local.cicd_managed_policies` /
  `local.cicd_inline_statements` in `cicd.tf`, the agent session role) are applied locally; CI apply cannot
  change them. Every new `aws_iam_role` sets `permissions_boundary = aws_iam_policy.workload_boundary.arn`.
- Migrations: byte-identical copies in `db/migrations/<owner>/` (the bot copy), applied by **Migration Apply** once
  every job table is idle (root ADR 0017a); **DB Migrate** only for a destructive file (DRY RUN first). The registry
  of owners, prefixes and roles is `db/owners.yaml`. The schema reference is regenerated by
  **DB Schema Dump** (nightly and after each apply).

- Lean repo (AA-1161): commit code, tests, config, text docs and only a few compressed key screenshots (at most
  500 KiB each, 10 MiB per PR; compress with AA-Ecosys `tools/docs/compress_images.py`). Build artifacts (`dist/`, Lambda zips: build them with `archive_file`),
  binaries and files over 5 MiB stay out of git (CI / S3 / Drive); `tools/repo/lean_guard.py` refuses them at push and in CI.

## Cost and logs

- State the monthly cost of any new AWS resource in the PR before applying it (D-19); prefer zero-cost options.
- Every new CloudWatch log group sets `retention_in_days`: **365** for security/audit logs, **30** for
  application logs (S241 D-09, AA-872, data standards Part B §7).
- Tags (S271): follow the root tagging standard (`docs/architecture/tagging-standard.md`, FIN-03). Mandatory keys
  Environment, Project, App, Component, Owner, ManagedBy, CostCenter, DataClassification; the provider `default_tags`
  give six, every new resource or module sets `App` and `Component` (allowed values: `tools/terraform/tag_policy.json`).
  The Terraform Plan check fails otherwise (`tools/terraform/tag_guard.py`). Never add `Env`, `Service` or `Account`.
- Do not start, stop or scale ECS, RDS or the NAT instance unless Nghiệp asks.

## Access

SSM only, never SSH. Container access with ECS Exec (sessions are logged for 365 days; never print env
or secret values), one line:
`aws ecs execute-command --cluster aa-cis-dev-cluster --task <TASK_ARN> --container api --interactive --command "/bin/bash" --profile aa365-sso --region us-west-1`
Scripts against the DB use the S3-mediated pattern in `AA-Ecosys/skill/aa-cis-schema/`.
