# AA-1004 S305 lane l4-sso-profile: the Identity Center admin reads the two ops keys

Since acc2 joined the company organization (OU NonProd), the tech lead works through Identity Center (permission
set AA-Admin, CLI profile `aa365-sso`) instead of the MFA IAM-user profile `aa365-admin` (tech lead rule S305,
05/12/2026). The root repo's GitHub App and Linear tools read the two ops keys, so their resource policy
(`accounts/aa365/ops_secret_guard.tf`) must let that role through as well.

## Decisions

- **Pattern, not a written ARN.** The Identity Center role is `AWSReservedSSO_<set>_<random suffix>` under
  `aws-reserved/sso.amazonaws.com/` with an optional region segment. The reader list is
  `concat(local.id_admin_role_arns, [<pattern>])`, the pattern built from `var.account_id` and the new
  `var.identity_admin_sso_permission_set_name` (default `AA-Admin`, validated like
  `tfstate_admin_sso_permission_sets`). No account ID, suffix or region is written.
- **`ArnNotLike` instead of `StringNotLike`.** The lane brief named `StringNotLike`; both match the same strings for
  `aws:PrincipalArn`, but AWS recommends the ARN operators for ARN keys and the root's own precedent
  (`tfstate_protection.tf`, AA-1182) uses `ArnNotLike` with the same pattern shape. Exact admin role ARNs match
  themselves under a *Like operator, so the MFA admin role keeps working unchanged.
- **Own variable, not `tfstate_admin_sso_permission_sets`.** The brief asked for a variable in
  `identity_variables.tf`; a separate one also keeps the state-bucket admins and the ops-key readers independently
  adjustable. Both default to AA-Admin.
- **Break-glass secret untouched.** `identity_alerts.tf` keeps an exact `StringNotEquals` on the MFA admin role;
  a test asserts it never names the permission set variable or `AWSReservedSSO`.
- **Sid kept** (`DenyValueAccessExceptAdminRole`): renaming it adds churn to the policy diff for no reader benefit.

## Changed

- `accounts/aa365/ops_secret_guard.tf`: reader list + operator + header comment.
- `accounts/aa365/identity_variables.tf`: `identity_admin_sso_permission_set_name`.
- `tools/terraform/tests/test_secret_read_guards.py`: operator, reader list shape (no literal account / set name),
  an IAM-wildcard matcher test (both paths match; other sets, accounts, the plain role path and a workload role do
  not), variable default, break-glass unchanged.
- `CONTEXT.md`: the `ops_secret_guard.tf` line.

## Tradeoffs

- `*AWSReservedSSO_AA-Admin_*` would also match a permission set named `AA-Admin_<something>`. Only the company
  Identity Center can create roles under the reserved path, and the security digest alerts on every admin-set
  session, so the simpler pattern (same as AA-1182) wins over a fixed 16-character suffix (`????????????????`),
  whose length AWS does not document as a contract.

## Should know

- **Apply gate (S305 review):** the same Identity Center MFA gate as lane l7 (`AA-1004-s305-l7-sso-sweep.md`,
  Should know, "Apply gate") applies here: no apply of the ops key policies before Identity Center enforces MFA at
  every sign-in and a CloudTrail sign-in event shows the MFA challenge.
- **Local apply only**, targeted: `aws_secretsmanager_secret_policy.ops` (the apply boundary denies
  `PutResourcePolicy` on `aa-ecosys/*`). With `aa365-sso` the apply itself needs no MFA prompt; the plan must show
  exactly 2 in-place updates (the two policies) and nothing else.
- Docs impact: `CONTEXT.md` updated here; the root repo's tools / docs move to `aa365-sso` in a separate root PR
  of the same lane.
