# AA-1425 slice C, lane g4-infra: lessons turned into AA-CIS-Infra guards (S313)

## Decisions

- One guard per lesson, in the tool that already reads the input (plan guard, trust inventory, workflow lint, Expand
  classify, runner lint); a new file only where none fits. Every guard has a refused sample and a passing near-miss.
- Plan guard rules keep the one way through, `allow_guarded` + `allow_reason`; each refusal prints what to do instead,
  never an ARN or an OU id. `deploy-prod.yml` passes no reason, so a KMS key of the prod root is a local apply too.
- A same-account `:root` trust with an MFA condition has its own list (`self_root_mfa_acknowledged`, exact keys): the
  existing acknowledgements never accept an account root, and that rule stays.
- Expand classify fails a contract copy only for files the PR names and only in the live-dump order. The number-order
  fallback has no hand-made roles, and a run on main must not go red for an unrelated pending file.
- The design ERD check judges only the copies of the PR. Judging all copies is red on main today:
  `tripplanner.agency_prices` (tp-036) is missing from the enforced root page.
- It is a step of the advisory `retention-rows` job, not a job of its own: same inputs, same token, no extra runner.
- The isolation probe waits (10 x 60 s) instead of sharing a concurrency group (AA-993 M3), then fails with the reason.
- The post-apply plan warns and does not fail: the apply succeeded and `docs-gen-dispatch` needs that result.
- The post-apply plan calls `terraform-bin`: the setup-terraform wrapper exits 0 when the plan exits 2, so `$?` of
  `terraform plan -detailed-exitcode` could never say "not converged" (review finding).
- The scheduler trust and placeholder secret scans are one static tool run by the required Terraform Plan (dev) check, as
  the log retention guard is: the path filter of `tf-plan-guard-test.yml` skips most `.tf` files (review finding).
- The Dependabot message is in Terraform Plan (dev) only. The Retention rows job reads a public file with
  `github.token` since AA-1183, so it works on a Dependabot PR and refusing it there would be a false red.

## Changed

- `tools/terraform/plan_guard.py`, `iam_trust_inventory.py` + `iam_trust_allowlist.json`; new
  `scheduler_secret_guard.py` with tests `test_scheduler_trust.py`, `test_secret_string_wo.py`.
- `.github/scripts/workflow_lint.py` WL7; `.github/scripts/db-migrate-idle-wait.sh`.
- `db/expand_check.py`, `db/check_erd_design.py` (new), `db/run_migration.py` (lint warning for RAISE NOTICE in a DO
  block; the app preflights print it once their Infra tools pin moves).
- `tools/identity/aws_session.py`: every identity tool opens its session through it. The test suite of that folder hides
  the machine's AWS config, so an MFA default profile there cannot fail a test.
- Workflows: `terraform-plan.yml`, `terraform-apply.yml`, `db-migrate.yml`, `db-isolation-probe.yml`,
  `migration-apply.yml` (the probe call grants `actions: read`), `migration-copy-guard.yml`.
- `scripts/pre-push.sh`: default `MISE_SHELLCHECK_VERSION`; the new static guard runs with the other two on a `.tf` change.

## Tradeoffs

- The static trust check cannot tell two statements with the same principal apart: both rows of a role are flagged.
- The design ERD check reads static CREATE / DROP / RENAME statements only; foreign keys stay with the nightly report.
- The bounds of the probe wait and the RDS waiter are workflow constants: this repo has no admin settings.

## Should know

- `modules/environment/tripplanner.tf` `tripplanner_db` is the one waiting entry of `KNOWN_SECRETS` in
  `scheduler_secret_guard.py`; the check asks to drop it when the resource moves to `secret_string_wo`.
- `workflow_lint.py` was byte-identical in six repos; WL7 is only here until the other five copies follow.
