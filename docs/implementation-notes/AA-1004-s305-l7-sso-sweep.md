# AA-1004 S305 lane l7-sso-sweep: the rest of the switch to the Identity Center profile (Infra)

Follows lane l4 (`AA-1004-s305-sso-ops-keys.md`, same branch). An audit listed every place that still let only the MFA
admin role (profile `aa365-admin`) through or defaulted to it. This lane admits the Identity Center admin permission
set (AA-Admin, profile `aa365-sso`) where the tech lead works every day and keeps the MFA role where it is the
break-glass path by design.

## Decisions

- **One shared local, `local.id_admin_sso_role_arn_pattern` (admin_role.tf).** Built once from `var.account_id` and
  `var.identity_admin_sso_permission_set_name` (lane l4). Every user concatenates it next to
  `local.id_admin_role_arns`: the ops keys (l4, now reading the local), both e2e mailbox read denies, the agent session
  trust, the TripPlanner artifacts writers. It lives in `admin_role.tf`, not `identity_alerts.tf`, so the break-glass
  file never names it (guard).
- **Never inside `id_admin_role_arns`.** That list is also the `Resource` of the IAM user's `sts:AssumeRole` policy;
  a wildcard there would let the user try every Identity Center role. Guard: `test_aa1004_admin_role.py`.
- **Only under ArnLike / ArnNotLike.** A wildcard in a `StringNotEquals` list matches nothing and keeps the SSO
  session denied without an error. The two e2e mailbox statements move from `StringNotEquals` to `ArnNotLike`
  (exact ARNs still match themselves). Guard scans every `condition` block that names the local.
- **Agent session trust: a second statement `HumanSsoAdmin`** (`ArnLike aws:PrincipalArn` on the pattern, principal
  the account root, no MFA key: SAML sessions never carry `aws:MultiFactorAuthPresent`, so no IAM condition can
  check MFA on an Identity Center session). MFA for this path comes only from the Identity Center sign-in setting,
  which makes enforcement on the company Identity Center a hard precondition of the apply (Should know, "Apply
  gate"). `HumanWithMfa` stays for the fallback.
- **Stays IAM user + MFA by design:** the WORKFORCE break-glass secret (`identity_alerts.tf`, comment added), the acc1
  break-glass role (outside this root; `.claude/CLAUDE.md` says it chains from `aa365-admin`), the future CRM
  break-glass role (`cicd_crm.tf` contract, comment added). `workforce_bootstrap.py breakglass-init|verify` therefore
  default to `aa365-admin`; every other command and tool defaults to `aa365-sso`.
- **Tool default order:** tool-specific variable (only `AWS_PROFILE_ADMIN` of the gate script) > `AA_AWS_PROFILE` >
  `aa365-sso`, the same order as the root tools (lane l4). Each Python tool carries the one-line expression rather
  than a shared import: the identity tools run standalone from any venv; a guard test pins the expression in each.
- **Printed follow-ups name the profile in use** (`Ctx.profile` in `workforce_bootstrap.py`; the gate script's
  renew hint asks `aws configure get sso_session`).

## Changed

- Terraform: `admin_role.tf` (local), `ops_secret_guard.tf` (reads the local), `e2e_mailbox.tf` (2 statements),
  `agent_session.tf` (trust), `environment.tf` (writers list), comments in `identity_alerts.tf`, `cicd_crm.tf`,
  `versions.tf`, `modules/environment/variables.tf` (description).
- Tools: `tools/identity/*` (6 defaults, docstrings, `workforce_bootstrap` per-command default and printed commands),
  `tools/terraform/crm_kms_alarm_check.py`, `sec_alert_check.py`, `tools/github/db_auto_apply_gate.sh`, usage lines of
  five read-only tools.
- Tests: `test_aa1004_admin_role.py` (section 4), `test_secret_read_guards.py`, `test_aa1182_tfstate_protection.py`,
  `identity_triggers_tests/test_workforce.py`, new `tools/identity/tests/test_aa1004_profile_defaults.py`,
  `tools/terraform/tests/test_aa1004_tool_profiles.py`.
- Docs: `.claude/CLAUDE.md`, `CONTEXT.md`, `README.md`, `docs/agent-session-role.md`, `docs/ci-role-split.md`,
  runbooks (NAT patching, DMARC, commercial site, CRM mail ingest, staff admin MFA, WAF count review),
  `tools/identity/README.md`; a "record" note on the two org-move runbooks and the management README §3.

## Tradeoffs

- Admitting AA-Admin on the e2e mailbox widens who reads sign-in codes from one MFA role to that role plus one
  Identity Center permission set. The intent of A10b / A10h (only an MFA principal reads the e2e-owner administrator's
  codes) holds only while the company Identity Center requires MFA at every sign-in; the security digest also pages
  on every AA-Admin session. On 05/12/2026 (S305) that setting was NOT on yet, hence the apply gate below.
- Role chaining from SSO caps an agent session at 1 h (was up to 12 h from the MFA path); the CLI renews it from the
  SSO sign-in, so the shorter session costs nothing in practice.
- The org-move runbooks and the management README bootstrap keep `aa365-admin` as the record of the day, with a
  note on top, instead of rewriting history.

## Should know

- **Apply gate (S305 review, blocking): apply none of the five policy updates until Identity Center MFA is
  verified on the management account.** On 05/12/2026 the company Identity Center did not enforce MFA yet. Before it
  does, a password-only Identity Center sign-in to AA-Admin would read the administrator sign-in codes under
  `inbound-admin/`, read the two ops keys and assume the agent session role. Verify both, then apply:
  1. IAM Identity Center console (management account) → Settings → Authentication → Multi-factor authentication:
     "Prompt users for MFA" = **Every time they sign in (always-on)**, and "If a user does not yet have a registered
     MFA device" = **Require them to register an MFA device at sign in** (or block sign-in), never "allow sign-in".
  2. CloudTrail in the management account (Identity Center home region): a `UserAuthentication` / `CredentialChallenge`
     event of the tech lead's sign-in made after the change shows the MFA challenge (`additionalEventData`
     `CredentialType` = `TOTP` / `WEBAUTHN`, `CredentialChallenge` success), not a password-only sign-in.
  Record both checks (date, event ID) in the PR thread. **Merge only after the gate too:** Terraform Apply is
  dispatch-only, but once this is on main any Terraform Apply of this root dispatched for another change would also
  apply the two CI-appliable bucket policies (e2e mailbox, TripPlanner artifacts). So: gate, then merge, then the
  targeted local apply below.
- **Apply:** `aws_iam_role.agent_session` (protected role) and `aws_secretsmanager_secret_policy.ops` are LOCAL-APPLY
  ONLY; the e2e mailbox bucket policy and the TripPlanner artifacts bucket policy are CI-appliable, but one targeted
  local apply covers all four (list in the PR body). The plan must show 5 in-place updates (2 ops secret policies,
  1 role trust, 2 bucket policies) and nothing else.
- Until the apply, UAT / e2e sign-in that reads `inbound-admin/` needs `AA_AWS_PROFILE=aa365-admin`.
- Expected after the apply: nothing new in Access Analyzer from this change (same-account principals only).
- Docs impact: Infra pages updated here; root pages move in the root PR of the same lane.
