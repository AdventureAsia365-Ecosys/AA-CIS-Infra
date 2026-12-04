# S301: log group retention guard (Refs AA-1209)

Tech lead request (02/12/2026): no CloudWatch log group may ever be "Never expire". The guard only checks; it changes
no live resource and no retention value (stability over small savings).

## Decisions

- **Static scan of the source, not of the plan.** `tools/terraform/log_retention_guard.py` reads every folder of `.tf`
  files under `accounts/` and `modules/` with the HCL helpers of `iam_trust_inventory.py` (same precedent: S271 G13).
  It runs in the required "Terraform Plan (dev)" check before any credential, so every PR is covered, whatever paths it
  touches, and the management / satellite roots are covered too (their plans are not all in CI).
- **Retention forms the guard accepts:** a number literal, `local.<x>` holding one, or `var.<x>` whose default is one,
  plus every `module` call (relative `source`) that passes that variable: literal, a var with a default or a local.
  Anything else (a conditional, a function) fails as "unresolved": write a literal or a var with a default. The value
  must be one CloudWatch accepts (0 = Never expire for the provider, and an odd value fails at apply).
- **Lambda rule:** an `aws_lambda_function` needs, in its own folder, an `aws_cloudwatch_log_group` whose name is
  `/aws/lambda/` + the same `function_name` expression (plain string locals are inlined on both sides), or a
  `logging_config.log_group` pointing at one of that folder's groups. Otherwise Lambda creates the group itself, with
  no retention, on the first run.
- **Allowlist only for Lambdas, never for log groups.** `tools/terraform/log_retention_allow.json` entries name the
  Lambda, the covering group (must exist; its retention is checked like any other) and a reason of 20+ characters.
  Stale or no-longer-needed entries fail, so the list cannot rot.
- **`--live` is read-only and not in CI**, like `iam_trust_inventory.py live`: the PR plan role has no reason to gain
  `logs:DescribeLogGroups` for this. Default regions = every region a provider block or region variable of the roots
  names. It catches groups an AWS service creates by itself (API Gateway execution logs, `/aws/apigateway/welcome`).

## Changed

- New `tools/terraform/log_retention_guard.py`, `tools/terraform/log_retention_allow.json`,
  `tools/terraform/tests/test_log_retention_guard.py`, fixture `tools/terraform/tests/fixtures/log_retention_bad/`.
- `.github/workflows/terraform-plan.yml`: step "Log group retention guard (static)" after the IAM trust inventory.
- `scripts/pre-push.sh`: the same command in the `tf-fmt` check (selected by any `.tf` change).
- `.github/workflows/tf-plan-guard-test.yml`: header comment only (the tests live in `tools/terraform/tests`).
- `CONTEXT.md`: one bullet next to the IAM trust inventory.

## Findings on main (02/12/2026)

- 18 Terraform log groups: all have a valid retention (30 or 365; `modules/rds` and `modules/waf` through a var with
  default 365, WAF called with 30).
- 7 Lambda functions: 5 have their group in the same folder. The 2 TripPlanner functions (`tripplanner_browse`,
  `tripplanner_assembly` in `modules/environment`) have theirs in `accounts/aa365/observability_ecosys.tf`
  (`aws_cloudwatch_log_group.tripplanner_lambda`, for_each over the module outputs, 30 days): allowlisted with that
  covering group. Moving the group into the module would need a state move for no gain.
- Live read (read-only, `--live`, us-west-1 + us-east-1): 23 groups in us-west-1, 0 in us-east-1, all with a retention.

## Tradeoffs

- A regex-level HCL reader instead of a real HCL parser (python-hcl2): stdlib only, like the other guards; forms it
  cannot read fail closed as "unresolved", never pass silently.
- Lambda matching is textual after local inlining: an equivalent but differently written name fails and needs either
  the same expression or an allowlist entry. Strict on purpose.

## Should know

- No Terraform apply is needed: nothing in `accounts/` or `modules/` changed.
- Not covered statically: log groups created by other services (ECS `awslogs-create-group`, API Gateway, CodeBuild ...)
  outside Terraform. Run `python3 tools/terraform/log_retention_guard.py --live --profile aa365-admin` in the monthly
  cost review (C8) to catch those.
