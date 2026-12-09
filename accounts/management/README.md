# accounts/management: the management account root (AA-1004)

> [!NOTE]
> Applied (S259) and checked live on 2026-11-01 (read only, profile `aa-mgmt`): the organization with all features,
> OUs `NonProd` / `Prod` / `Suspended`, the three `aa-scp-*` SCPs attached to each OU (the root keeps only
> `FullAWSAccess`), the organization trail `aa-org-trail`, the budgets, Identity Center with the groups `aa-admins` /
> `aa-developers` / `aa-billing` and the four permission sets. No member account has joined yet (§6 is still ahead),
> so `member_accounts` and the `App`-tag monitors stay empty. The steps below are the record of the bootstrap and the
> procedure for what is left; read every plan for destroys.
>
> S273 (08/11/2026): OU `Transitional` (SCP 1 only) and the role `aa-org-member-access` (without its inline policy
> until apply 3) for the nonprod account's move. S298 (29/11/2026): the Billing Transfer is accepted (start
> 2026-12-01 00:00 UTC) and the nonprod account moves on 02/12/2026 by direct transfer. Apply order and checks: §6;
> the list for the day: `docs/runbooks/org-move-day-of-checklist.md`.

Terraform root for the management account of the lean AWS model (root ADR 0018, Accepted 2026-10-31; S258 blueprint
`docs/audits/2026-10-29-S258-aws-org-blueprint/` §0 in the root repo). It holds governance only. No workload ever
runs in the management account, because SCPs do not apply there.

| File | Holds |
|---|---|
| `organization.tf` | The organization (created by apply 1), OUs `Transitional` / `NonProd` / `Prod` / `Suspended`, member accounts (invited ones imported, prod created), centralized root access |
| `scp.tf` + `policies/*.json.tftpl` | 3 SCPs, attached to `NonProd` / `Prod` / `Suspended`; `Transitional` carries SCP 1 only (`scp.tf` header says why); never the root |
| `rcp.tf` + `policies/rcp-*.json.tftpl` | RCP `aa-rcp-enforce-tls` (deny requests without TLS to S3, STS, KMS, Secrets Manager, SQS, ECR, Logs, SNS, Cognito user pool resources), attached to `Transitional` and `NonProd` (S300, S306, §7a); RCP `aa-rcp-org-identity` (only principals of the organization reach S3, SQS, KMS, Secrets Manager and `sts:AssumeRole`, with the exemptions of §7c), attached to `NonProd` only (S306, AA-1278, §7c) |
| `tag_policy.tf` | Tag policy `aa-tag-policy-core`, report only, generated from `tools/terraform/tag_policy.json`, attached to the root (S300, §7a) |
| `ai_opt_out.tf` | AI services opt-out policy `aa-ai-services-opt-out` (every AI service opted out, no child override), attached to the root (S303, OC-027, §7b) |
| `org_member_access.tf` | Role `aa-org-member-access`: from an Identity Center `AA-Admin` session into `OrganizationAccountAccessRole` of the member accounts (S273); bootstrap object, applied locally |
| `identity_center.tf` | Groups `aa-admins` / `aa-developers` / `aa-billing`, permission sets `AA-Admin` / `AA-Developer` / `AA-ReadOnly` / `AA-Billing`, the group x account matrix, users from `sso_users` (all gated on `identity_center_enabled`) |
| `budgets.tf` | Organization budget, one budget per account, one Cost Anomaly Detection monitor + daily e-mail per account |
| `cost_anomaly_app_tag.tf` | One anomaly monitor per `App` tag value + one daily e-mail, off until the nonprod account joins and `App` is active here (`app_tag_anomaly_monitors_enabled`, AA-896). `App` is active since 29/11, but Cost Anomaly Detection does not alert under the Billing Transfer (S298), so the flag stays off |
| `cloudtrail.tf` | Organization trail `aa-org-trail`, its KMS key and its bucket (Object Lock GOVERNANCE, 365 days) |
| `cost_explorer_reader.tf` | Role `AA4-CostExplorer-Reader` (AA-1197, S299): the nonprod account's CIS ECS task role reads this organization's Cost Explorer (pro forma under the Billing Transfer), read only (`ce:GetCostAndUsage`, `GetCostForecast`, `GetDimensionValues`), ExternalId pinned; created only when `cost_reader_caller_account_id` is set; bootstrap object, applied locally (§11); 0 USD for the role, 0.01 USD per Cost Explorer request |
| `cicd.tf` | GitHub OIDC provider, CI roles `aa-terraform-plan` (read only) and `aa-terraform-apply` (+ boundary `aa-terraform-apply-boundary`); bootstrap objects, applied locally (§11) |
| `terraform.tfvars.example` | Every input; copy to `terraform.tfvars` (git-ignored: the repo is public, no account ID, name or e-mail is committed) |

Access matrix (permission sets per group and account):

| Group | aa-management | aa-nonprod | aa-ai | aa-prod |
|---|---|---|---|---|
| `aa-admins` (tech lead) | AA-Admin | AA-Admin, AA-Developer | AA-Admin, AA-Developer | AA-Admin, AA-ReadOnly |
| `aa-developers` (engineers) | none | AA-Developer | AA-Developer | AA-ReadOnly |
| `aa-billing` (business owner) | AA-Billing | none | none | none |

CI roles and the agent never get an Identity Center assignment: they use IAM roles inside each account (for this
account: `aa-terraform-plan` / `aa-terraform-apply`, `cicd.tf`, §11). The agent reaches the management account only
through the temporary `AA-Bootstrap` role during bootstrap (§2-§4), then through the tech lead's session or CI.

## 1. Before you start

- The tech lead created the management account on 2026-10-30 (fresh, empty). Its ID goes only into the local,
  git-ignored `terraform.tfvars` and the local `~/.aws/config` (and, for CI, the repository secrets `MGMT_ACCOUNT_ID`
  and `MGMT_TFVARS`, §11); never into a committed file.
- No root access key and no IAM user, ever. Bootstrap runs through a temporary IAM role `AA-Bootstrap` in the
  management account, assumed from the nonprod account's admin role (itself MFA-protected). Once an Identity Center
  sign-in works, the role is deleted and everyone signs in through Identity Center.
- Two FIDO2 security keys: one for the tech lead, one for the business owner's safe.
- The billing model (blueprint §5) decides whether, and when, the ai and nonprod accounts are invited (§6). Applies
  1 and 2 need no member account.
- One Terraform process at a time; Terraform `1.15.5` exactly (`versions.tf`).

## 2. Day 1: steps only a human can do

1. **Root user (tech lead with the business owner).** Sign in as root. Register both FIDO2 keys as MFA. Rename the
   account to `aa-management` (Account settings; it was created under another display name, and the name is what
   members and invoices show). Set the alternate contacts (billing, operations, security) to role mailboxes.
   The business owner adds the company card and tax details (Billing, Payment preferences, Tax settings).
   - Verify: IAM, Security credentials shows two MFA devices and no access key.
2. **Activate IAM access to billing.** Account settings, "IAM user and role access to Billing information",
   Activate. Without it `AA-Bootstrap` cannot create budgets and `AA-Billing` sees "access denied".
3. **Create the bootstrap role `AA-Bootstrap`** (root user, IAM console, Roles, Create role, custom trust policy).
   Attach `AdministratorAccess`, maximum session 1 hour. Trust only the nonprod account's admin role, the role the
   `aa365-admin` profile assumes (look its ARN up locally; never paste it into a repo):

   ```json
   {
     "Version": "2012-10-17",
     "Statement": [
       {
         "Effect": "Allow",
         "Principal": { "AWS": "<arn-of-the-nonprod-admin-role>" },
         "Action": "sts:AssumeRole"
       }
     ]
   }
   ```

   IAM is global, so the console's default region does not matter here. It does matter in step 4: a new account's
   console opens outside our region (this one showed eu-north-1).
4. **After apply 1 (§4): enable IAM Identity Center, one click.** Switch the region selector to **US West
   (N. California) us-west-1 first**: an instance lives where it is enabled, and moving it means deleting it with
   every user, group and assignment. Open IAM Identity Center, Enable, organization instance. Then in its settings:
   identity source stays the Identity Center directory; Authentication, MFA "every time they sign in", security
   keys and authenticator apps, users without MFA register one at sign-in.
   - Verify: the dashboard shows region us-west-1 and an AWS access portal URL.
5. **Open Cost Explorer once** (Billing and Cost Management, Cost Explorer, Launch), as root or through
   `AA-Bootstrap`. Anomaly monitors can be created only once it is ready (up to 24 hours); if apply 1 fails on
   `aws_ce_anomaly_monitor`, run it again the next day.

## 3. Local profile and state bucket (bootstrap, once)

> AA-1004 (S305): this bootstrap chain is the record. Today `aa-mgmt` signs in through Identity Center
> (`aws sso login --sso-session aa-mgmt-sso --no-browser`) and the nonprod account's daily profile is `aa365-sso`;
> `aa365-admin` (IAM user + MFA) stays as the fallback and the break-glass path.

The local profile chains from the nonprod admin profile into `AA-Bootstrap`. Role chaining caps a session at
1 hour. Add to `~/.aws/config` on the laptop (a local file, not a repo):

```ini
[profile aa-mgmt]
role_arn = arn:aws:iam::<management-account-id>:role/AA-Bootstrap
source_profile = aa365-admin
region = us-west-1
duration_seconds = 3600
```

Same bucket layout as the blueprint (§7 "Bố trí state"): one bucket per account, in that account.

```bash
aws sts get-caller-identity --profile aa-mgmt
aws s3api create-bucket --bucket aa-tfstate-<management-account-id>-usw1 --region us-west-1 --create-bucket-configuration LocationConstraint=us-west-1 --profile aa-mgmt  # WRITE
aws s3api put-bucket-versioning --bucket aa-tfstate-<management-account-id>-usw1 --versioning-configuration Status=Enabled --region us-west-1 --profile aa-mgmt  # WRITE
aws s3api put-public-access-block --bucket aa-tfstate-<management-account-id>-usw1 --public-access-block-configuration BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true --region us-west-1 --profile aa-mgmt  # WRITE
aws s3api put-bucket-ownership-controls --bucket aa-tfstate-<management-account-id>-usw1 --ownership-controls "Rules=[{ObjectOwnership=BucketOwnerEnforced}]" --region us-west-1 --profile aa-mgmt  # WRITE
aws s3api put-bucket-encryption --bucket aa-tfstate-<management-account-id>-usw1 --server-side-encryption-configuration "{\"Rules\":[{\"ApplyServerSideEncryptionByDefault\":{\"SSEAlgorithm\":\"AES256\"},\"BucketKeyEnabled\":true}]}" --region us-west-1 --profile aa-mgmt  # WRITE
```

Verify: the first command prints the management account and an `assumed-role/AA-Bootstrap/...` ARN, and
`aws s3api get-bucket-versioning --bucket aa-tfstate-<management-account-id>-usw1 --region us-west-1 --profile aa-mgmt`
prints `"Status": "Enabled"`. Rollback: the bucket is empty, delete it.

## 3a. Day-to-day access after bootstrap (Identity Center, S261)

The bootstrap chain in §3 (`AA-Bootstrap`) was removed after day 1. Day-to-day access is through IAM Identity Center:

- AWS access portal: `https://d-9167778552.awsapps.com/start` (us-west-1). Permission set `AA-Admin` on `aa-management`.
- Local CLI (added S261, 31/10/2026), in `~/.aws/config`:

```ini
[sso-session aa-mgmt-sso]
sso_start_url = https://d-9167778552.awsapps.com/start
sso_region = us-west-1
sso_registration_scopes = sso:account:access

[profile aa-mgmt]
sso_session = aa-mgmt-sso
sso_account_id = <management account id>
sso_role_name = AA-Admin
region = us-west-1
```

- Sign in (device code, approve in the browser): `aws sso login --sso-session aa-mgmt-sso --no-browser --use-device-code`.
  Check: `aws sts get-caller-identity --profile aa-mgmt`. The session lasts about 8 hours.
- Local Terraform with this profile uses the same env-no-export recipe as §4 with `--profile aa-mgmt`.
- Done with this profile in S261: the Anthropic use-case form for the organization (raw JSON through
  `aws bedrock put-use-case-for-model-access --form-data fileb://ftu.json --region us-west-1 --profile aa-mgmt`).

## 4. Plan and apply order

All commands run from `accounts/management/`. Fill `terraform.tfvars` first (`cp terraform.tfvars.example terraform.tfvars`).

Terraform cannot answer the MFA prompt of the source profile, so export the chained session first and pass it as
environment credentials (the workspace pattern; it refuses to run when the export is empty). Leave `aws_profile`
unset in `terraform.tfvars` for this path. Each line is one command; the last word is the Terraform step
(`init -backend-config="bucket=aa-tfstate-<management-account-id>-usw1"`, then `plan -out=mgmt.tfplan`, then
`apply mgmt.tfplan`):

```bash
bash -c 'C=$(aws configure export-credentials --profile aa-mgmt --format env-no-export </dev/null) ; grep -q "^AWS_ACCESS_KEY_ID=" <<<"$C" || exit 1 ; env -u AWS_PROFILE $(tr "\n" " " <<<"$C") terraform init -backend-config="bucket=aa-tfstate-<management-account-id>-usw1"'
bash -c 'C=$(aws configure export-credentials --profile aa-mgmt --format env-no-export </dev/null) ; grep -q "^AWS_ACCESS_KEY_ID=" <<<"$C" || exit 1 ; env -u AWS_PROFILE $(tr "\n" " " <<<"$C") terraform plan -out=mgmt.tfplan'
```

Then the same wrapper with `terraform apply mgmt.tfplan` after reading the plan.

**Trusted access check before every apply after apply 1.** `aws_service_access_principals` replaces the whole
list. Run the command below. Every principal it prints that is not in the base list of `organization.tf` (and is
not `sso.amazonaws.com` once `identity_center_enabled = true`) goes into `extra_service_access_principals`, so the
plan only adds and never switches a service off.

```bash
aws organizations list-aws-service-access-for-organization --profile aa-mgmt --region us-west-1 --query "EnabledServicePrincipals[].ServicePrincipal" --output text
```

The organization is **created by Terraform** in apply 1: the account is new, so there is nothing to import, and this
is simpler than a CLI `create-organization` followed by an import. The Identity Center instance is not a Terraform
resource; after the console click, `data.aws_ssoadmin_instances` reads it.

| Apply | When | Expected plan | Check after |
|---|---|---|---|
| 1. Organization and guards | Day 1, `identity_center_enabled = false`, `member_accounts = {}` | About 32 to add (the organization, 3 OUs, root access features, 3 SCPs + 9 attachments, 2 budgets, 1 monitor + 1 subscription, KMS key + alias, trail bucket + 7 bucket settings, the trail), **0 to change, 0 to destroy** | Organizations shows "All features" with this account as management; `aws cloudtrail get-trail-status --name aa-org-trail --region us-west-1 --profile aa-mgmt` has an empty `LatestDeliveryError` |
| (human) | After apply 1 | §2 step 4: enable Identity Center in us-west-1 | Access portal URL shown |
| 2. Identity Center | Same day: `identity_center_enabled = true`, `sso_users` with the tech lead in group `admins` | No change on the organization when the trusted access check is clean (`sso.amazonaws.com` is now declared); 3 groups, 4 permission sets + 4 policy attachments, 2 assignments (management: `AA-Admin`, `AA-Billing`), 1 user + 1 membership per entry; 0 to destroy | Identity Center, Users, the tech lead, Reset password, send an e-mail. The tech lead signs in, registers MFA and opens the management account as `AA-Admin`. Then point `aa-mgmt` at that session (`aws configure sso`, role `AA-Admin`) and **delete the `AA-Bootstrap` role** |
| 3. Each invited account | After it accepted the invitation (§6), with `ou = "transitional"`. **Local only**, with `MGMT_TFVARS` set again in the same step (§6 step 6) | 1 to import (the account), 1 in-place change (`parent_id`: root to `Transitional`), its budget, monitor, subscription and assignments; the `aa-org-member-access` inline policy is added (count 0 to 1) when no pending ID was set, which is why a CI apply cannot run it (an account that was in `org_access_pending_account_ids` gives no policy change); 0 to destroy | Developers and admins see the account in the access portal; §7 test 4 shows `Transitional` with `FullAWSAccess` + `aa-scp-deny-leave-close`; a Drift run by hand reads "In sync" |
| 3a. RCP and tag policy (S300) | Any time after apply 3; the nonprod account may sit in `Transitional`. **CI apply** (Terraform Apply Dev, `root = management`, `org` approval): no IAM object, so the CI apply role can make it; a local §4 apply works too | **5 to add, 1 to change, 0 to destroy**: `aws_organizations_organization.this` in place (`enabled_policy_types` gains `RESOURCE_CONTROL_POLICY` and `TAG_POLICY`), `aws_organizations_policy.rcp["aa-rcp-enforce-tls"]`, `aws_organizations_policy_attachment.rcp["aa-rcp-enforce-tls:transitional"]` and `["aa-rcp-enforce-tls:nonprod"]`, `aws_organizations_policy.tag`, `aws_organizations_policy_attachment.tag_root`. In the same in-place change `aws_service_access_principals` gains `tagpolicies.tag.amazonaws.com` (AWS turns it on with the tag policy type; declared so the next plan does not switch it off) and loses nothing (trusted access check above) | §7a checks; the trusted access check above then lists `tagpolicies.tag.amazonaws.com`, and the next plan of this root shows no change |
| 3c. Widened TLS RCP + org-identity RCP (S306, AA-1278) | Any time after 3a, with the nonprod account in `NonProd`. **CI apply** (Terraform Apply Dev, `root = management`, `org` approval): no IAM object; a local §4 apply works too | **2 to add, 1 to change, 0 to destroy** (local plan S306): `aws_organizations_policy.rcp["aa-rcp-enforce-tls"]` in place (actions gain `ecr:*`, `logs:*`, `sns:*`, `cognito-idp:*`; condition `BoolIfExists` becomes `Bool`; description), `aws_organizations_policy.rcp["aa-rcp-org-identity"]`, `aws_organizations_policy_attachment.rcp["aa-rcp-org-identity:nonprod"]`. The same PR changes `accounts/aa365` (bronze bucket policy, Access Analyzer archive rules): that root's own apply, order free | §7c checks; the next plan of this root shows no change |
| 3b. AI services opt-out policy (S303, OC-027) | Any time after 3a. **CI apply** (Terraform Apply Dev, `root = management`, `org` approval): no IAM object; a local §4 apply works too | **2 to add, 2 to change, 0 to destroy** (local plan S303): `aws_organizations_organization.this` in place (`enabled_policy_types` gains `AISERVICES_OPT_OUT_POLICY`; `aws_service_access_principals` unchanged), `aws_organizations_policy.ai_opt_out`, `aws_organizations_policy_attachment.ai_opt_out_root`, and `aws_s3_bucket_policy.trail` shown as `known after apply` (its policy document reads the organization, so any in-place organization change defers the read; the statements come out the same) | §7b checks; the next plan of this root shows no change |
| 4. Move to its OU | After the checks of §6 step 6 (one quiet week, region inventory clean, bootstrap applies done or the admin profile exempted): set `ou` to `nonprod` | 1 in-place change (`parent_id`) | The SCP tests in §7 |
| 5. Prod account | At go-live (ADR 0018): add `prod` with `account_id = null`, a new root e-mail, `ou = "prod"` | 1 account to create, its budget, monitor, subscription, assignments, and the `aa-org-member-access` policy gains the new account (a role policy write: local apply, §11) | Account in OU Prod; `OrganizationAccountAccessRole` exists in it |

After `AA-Bootstrap` is gone, the same wrapper works with `aa-mgmt` as an Identity Center `AA-Admin` session (run
`aws sso login --profile aa-mgmt` first). Other people are added as `sso_users` entries in `terraform.tfvars`.

A plan that wants to destroy the organization, an account or the trail bucket fails on `prevent_destroy`. That is
intended: stop and find out why.

## 5. Manual steps only the tech lead or the business owner can do

| Step | Who | Where |
|---|---|---|
| Root MFA (2 FIDO2 keys), alternate contacts, account name | Tech lead + business owner | §2 step 1 |
| Payment method and tax details of the management account | Business owner | §2 step 1 |
| Activate IAM access to billing | Tech lead | §2 step 2 |
| Create the `AA-Bootstrap` role trusting the nonprod admin role | Tech lead | §2 step 3 |
| Enable Identity Center in us-west-1 (one click) and its MFA settings | Tech lead | §2 step 4 |
| Launch Cost Explorer | Tech lead | §2 step 5 |
| MFA prompt of the `aa365-admin` session behind every chained command | Tech lead | §3, §4 |
| First sign-in, MFA registration, then delete `AA-Bootstrap` | Tech lead | §4 apply 2 |
| Send invitations, accept them in the member accounts, vendor and billing paperwork | Tech lead + business owner | §6 |

The local profile, the state bucket, applies 1-5 and the `OrganizationAccountAccessRole` of invited accounts can be
run by the tech lead or by the agent inside the tech lead's MFA session.

## 6. Inviting the existing accounts

Order and preconditions are in blueprint §3 (root e-mail owned by the company, root MFA, cost data exported, no
running wave). The nonprod account moves on **02/12/2026 (Vietnam time)** by a **direct account transfer**, confirmed
by the reseller (S298): this management account invites the nonprod account while it is still in the reseller's
organization, and the nonprod account accepts. Accepting moves it straight from that organization into ours. There is
no leave step and no standalone window, so the move never leaves an account without a payer; AWS does not ask for a
payment method, contact details or a support plan of the account for it, and the reseller does nothing on the day.
The account's own payment method matters only for one rollback (remove-account, see the end of this section). An
accepted account lands under the root, with no SCP of ours (`FullAWSAccess` only). The ai account stays standalone
until the tech lead says otherwise.

Billing (Billing Transfer plan agreed in S271: the reseller pays the organization's bill; the organization and its
controls are ours): this management account accepted the reseller's Billing Transfer on 29/11/2026, start
**2026-12-01 00:00 UTC**. Its status stays `ACCEPTED` after the start (there is no `ACTIVE` value). The nonprod
account's November and its hours from 01/12 00:00 UTC until the accept on 02/12 stay on the reseller's current bill;
from the accept, its charges are on this organization's consolidated bill, which the reseller pays. Cost Anomaly
Detection does not alert under the transfer, so budgets (e-mail only) are the spend alarm. Cost allocation tags
`App` / `Component` / `Environment` / `Project` / `CostCenter` were activated here on 29/11 (not retroactive; a linked
account cannot activate tags itself).

The step-by-step list for the day, with the freeze rule, the snapshot, the smoke and the checks from 03/12:
[`docs/runbooks/org-move-day-of-checklist.md`](../../docs/runbooks/org-move-day-of-checklist.md).

**Before the move (prepared in S273):**

0. **Read-only checks** in the nonprod account: [`docs/runbooks/org-move-readiness-checks.md`](../../docs/runbooks/org-move-readiness-checks.md)
   (what a member account can and cannot see of the reseller's SCPs, the simulator check of the accept, whether a role
   named `OrganizationAccountAccessRole` already exists, the questions only the reseller can answer). If that role
   already exists, set `org_access_adopt_existing_role = true` in `accounts/aa365/terraform.tfvars` first: the apply
   then imports it and replaces its trust and policies.
1. **Management side, local apply** (tech lead, `aa-mgmt` Identity Center session, §4 wrapper): the OU `Transitional`
   with its SCP 1 attachment and the role `aa-org-member-access`. Optional: put the nonprod account ID in
   `org_access_pending_account_ids` (git-ignored `terraform.tfvars`, and the same line in the `MGMT_TFVARS` secret so CI
   plans match) to test the path before the move. Expected plan: 4 to add (`aws_organizations_organizational_unit.transitional`,
   the `aa-scp-deny-leave-close:transitional` attachment, `aws_iam_role.org_member_access`,
   `aws_iam_role_policy.org_member_access[0]`), 0 to change, 0 to destroy (3 to add without a pending ID: the inline
   policy has `count = 0` while `member_accounts` and the pending list are both empty). A CI apply of the role fails by
   design (bootstrap object, §11), so this apply is local; plan it in full, no `-target`.
   Status 29/11 (S298): the OU, its SCP 1 attachment and the role exist; no pending ID was set, so the role has no
   inline policy yet. Apply 3 adds it (step 6).
2. **Nonprod side, local targeted apply** (tech lead, `aa365-admin` MFA session, from an up-to-date `main` checkout of
   `accounts/aa365`): `accounts/aa365/org_access.tf` creates `OrganizationAccountAccessRole` trusting only
   `aa-org-member-access`, with `aws:PrincipalOrgID` of our organization. Its two inputs come from the `aa-mgmt` profile,
   never from a file: `TF_VAR_org_management_account_id` (`aws sts get-caller-identity --profile aa-mgmt --query Account --output text`)
   and `TF_VAR_org_management_org_id` (`aws organizations describe-organization --profile aa-mgmt --query Organization.Id --output text`);
   CI reads the same values from the repo secrets `MGMT_ACCOUNT_ID` and `MGMT_ORG_ID`.
   **Gate:** runbook check 1.4 is green (or answer R2 says no SCP protects the role name); otherwise this step waits
   until the account sits in `Transitional` after the move. `terraform.tfvars` keeps `org_access_role_enabled = false`
   until this apply, so CI applies never try to create the role (the CI apply role may not write it). The repo secret
   `MGMT_ORG_ID` must exist before the flip PR below (GitHub passes a missing secret as an empty string, which fails
   the variable validation once the role is enabled). Apply with `-var org_access_role_enabled=true` and the targets
   `-target=aws_iam_role.org_access -target=aws_iam_role_policy.org_access_guard -target=aws_iam_role_policy_attachments_exclusive.org_access -target=aws_iam_role_policies_exclusive.org_access -target=aws_s3_bucket_policy.tfstate`.
   Expected: 4 to add (or 1 import plus in-place changes when adopting) and 1 in-place change (the Terraform state
   bucket policy now lets the role read and repair state, `tfstate_protection.tf`; a CI apply may not write that
   policy), 0 to destroy. **Right after**, merge the
   one-line PR setting `org_access_role_enabled = true` in `accounts/aa365/terraform.tfvars`: until it merges, every
   CI plan of `accounts/aa365` (PR plans, applies, drift) wants to destroy the role and `prevent_destroy` fails it, so
   keep that window to minutes and dispatch no aa365 apply in it. After the merge, a CI plan of `accounts/aa365` shows
   no change. The account's IAM Access Analyzer raises one external-access finding for the new trust: expected,
   review it and leave it visible (no archive rule).
3. **Test the path** (tech lead): a profile chain `aa-mgmt` -> `aa-org-member-access` ->
   `OrganizationAccountAccessRole` (in `~/.aws/config`, account IDs local only), then
   `aws sts get-caller-identity --profile <chained profile>` prints the nonprod account and the role session.

   Status 29/11 (S298): steps 2 and 3 were held (the tech lead waited for the reseller paperwork) and now run after the
   move, while the account sits in `Transitional` (first session from 03/12). Our access does not depend on them: the
   `aa365-admin` profile is an IAM role of the nonprod account, not an Identity Center path, and apply 3 adds the
   `AA-Admin` / `AA-Developer` assignments.

**On the day (02/12, Vietnam time):**

4. **Billing Transfer: done on 29/11** (accepted by this management account, start 2026-12-01 00:00 UTC). On the day,
   only check that it is still in force before inviting: status `ACCEPTED`, the current time at or after
   `StartTimestamp`, no `EndTimestamp` (checklist step 2). Stop on `WITHDRAWN`, `CANCELED` or an `EndTimestamp`. The
   nonprod account's Cost Explorer history was exported on 25/11 (S294); the final November figure comes only from the
   reseller's statement, because after the accept the account no longer sees reseller-era Cost Explorer data.
5. **Invite, then accept (direct transfer).** Send the invitation from this account (replace the ID; one line):

   ```bash
   aws organizations invite-account-to-organization --target Id=<member-account-id>,Type=ACCOUNT --profile aa-mgmt --region us-east-1  # WRITE
   ```

   The nonprod account accepts while it is still in the reseller's organization (console: Organizations, Invitations;
   or `aws organizations accept-handshake --handshake-id <handshake-id> --profile aa365-admin --region us-east-1`).
   The accepting principal needs `organizations:AcceptHandshake` and `organizations:LeaveOrganization` (the accept moves
   the account out of its current organization), plus `iam:CreateServiceLinkedRole` if the Organizations
   service-linked role is missing; the reseller's SCPs allow both organizations actions to the `aa365-admin` role
   (simulated: `LeaveOrganization` in S283, `AcceptHandshake` on 29/11). A refused accept changes nothing: the account
   stays in the reseller's organization. Smoke the account under the root before step 6 (checklist step 5).
6. **Apply 3, LOCAL only** (tech lead, `aa-mgmt` `AA-Admin` session, §4 wrapper, full plan, no `-target`). Add the
   entry to `member_accounts` with `account_id` and `ou = "transitional"` (drop the ID from
   `org_access_pending_account_ids` if it was set), and **in the same step** set the `MGMT_TFVARS` secret again from
   that file (§11.2 item 3), before any CI plan of this root runs. A CI plan or drift run against the old secret wants
   to drop `member["nonprod"]`, `prevent_destroy` fails it and CI goes red (no runtime effect, but no CI apply of this
   root works until the secret matches). Why local: the plan adds `aws_iam_role_policy.org_member_access[0]` (count
   0 to 1), an IAM role write that the CI apply boundary denies (§11). Expected plan: the account imported, its
   `parent_id` changed in place from the root to `Transitional`, its budget, anomaly monitor and subscription, the 2
   Identity Center assignments, the inline policy; 0 to destroy. After the apply: sign in once with `AA-Admin` into
   the nonprod account (access portal), and run Terraform Drift by hand on `main` (§11.3): the `accounts/management`
   entry must read "In sync" (a refresh AccessDenied names a read missing from `aa-terraform-plan`). The new anomaly
   monitor exists but does not alert under the Billing Transfer.
7. **Leaving Transitional** (apply 4, `ou = "nonprod"`) needs: one quiet week; the region inventory of the runbook shows
   nothing outside `allowed_regions` (SCP 3), and that includes the us-east-2 EventBridge rule `aa-sec-dev-root-forward`
   that `accounts/aa365` manages: SCP 3 denies `events:*` there, so aa365 plans and applies would fail (give it a narrow
   exception or remove the rule first; S304: missed at the move, the CI plans of aa365 failed, fixed by the narrow
   exception `var.events_extra_regions` = EventBridge only in us-east-2, guarded by `tools/terraform/tests/test_aa1004_scp_regions.py`); the bootstrap applies of `accounts/aa365` (`cicd*.tf`, which run locally with
   the `aa365-admin` profile, not an exempt role) are done, or that profile's role is appended to
   `scp_exempt_role_arn_patterns` in `terraform.tfvars` for the time being (SCP 2; SCP 2 also denies
   `account:PutAlternateContact` to that role, so contact changes go before apply 4 or through an exempt role); a clean
   aa365 plan while in `Transitional`. Clean up the reseller's access first (first session from 03/12): its Identity
   Center role and SAML provider in the nonprod account.

Rollback (details in §9). Which path works depends on where the account sits:

- **Under the root (after the accept, before apply 3).** No SCP of ours applies. (a) Direct transfer back: the
  reseller's management account invites the account and the account accepts; nothing to set up first. (b)
  `aws organizations remove-account-from-organization --account-id <member-account-id> --profile aa-mgmt --region us-east-1`
  makes it a standalone account; AWS refuses it unless the account has a valid payment method, full contact details
  and a support plan (Basic is fine), and the standalone account then pays its own bill.
- **In `Transitional` (after apply 3).** SCP 1 denies `LeaveOrganization`, so the account cannot accept another
  organization's invitation. Either first set its `ou = "root"` and apply locally (or detach `aa-scp-deny-leave-close`
  from `Transitional` in the console), then do (a); or do (b), which SCPs never block, with the same standalone
  conditions.
- **After apply 4.** Set `ou = "transitional"` (or `"root"`) again and apply.

## 7. Testing the SCPs

Run these once per account right after apply 4, with an `AA-Developer` session in that account (profile names
from blueprint §8, for example `aa-nonprod`). Positive controls first, so a failure means the SCP, not the session.
No test below changes anything when the SCP is missing.

1. **Positive control.** `aws sts get-caller-identity --profile aa-nonprod` and
   `aws ec2 describe-vpcs --region us-west-1 --profile aa-nonprod` both succeed.
2. **Region outside the list is denied.** Expected: `UnauthorizedOperation` naming "an explicit deny in a service
   control policy".

   ```bash
   aws ec2 describe-vpcs --region eu-west-1 --profile aa-nonprod
   ```

   Also `aws sts get-caller-identity --region eu-west-1 --profile aa-nonprod` must still succeed (global service).
3. **Trail protection, with no side effect.** Use a trail name that does not exist: with the SCP the call is
   denied before the lookup (`AccessDeniedException`, service control policy); without it you get
   `TrailNotFoundException` and nothing changes.

   ```bash
   aws cloudtrail stop-logging --name aa-scp-test-does-not-exist --region us-west-1 --profile aa-nonprod
   ```

4. **Leave-organization is denied, checked without calling it.** Never run `leave-organization` as a test: if the
   SCP were missing, the account would leave. Instead:
   - the account sits in the expected OU and the OU carries the SCP (management side):

     ```bash
     aws organizations list-parents --child-id <member-account-id> --profile aa-mgmt --region us-west-1
     aws organizations list-policies-for-target --target-id <ou-id> --filter SERVICE_CONTROL_POLICY --profile aa-mgmt --region us-west-1
     ```

     Expected: the parent is the `NonProd` (or `Prod`) OU from the `ou_ids` output, and the list holds
     `FullAWSAccess` plus the three `aa-scp-*` policies;
   - IAM console of the member account, Policy simulator, the `AWSReservedSSO_AA-Developer_*` role, action
     `organizations:LeaveOrganization`: expected "denied" by an Organizations SCP.
5. **Exempt roles are protected.** Same simulator, same role, action `iam:UpdateAssumeRolePolicy` on
   `OrganizationAccountAccessRole` and `iam:CreateRole` on a role named `aa-terraform-apply`: both denied by an
   Organizations SCP.
6. **Bedrock still answers (ai and nonprod).** One real call per route through `LLMClient` (stage
   `adhoc_aa1004`, logged in `shared.llm_call_log`), including a `global.` inference profile. AccessDenied naming a
   service control policy means the inference-profile exception of SCP 3 does not cover that route: set
   `ou = "root"` for that account, apply, fix.

Evidence (command output) goes into `docs/audits/<date>-S<nnn>-aa1004-scp-tests/` in the root repo.

## 7a. Resource control and tag policies (S300)

Turned on by the tech lead on the day the nonprod account joined (01/12/2026). Both are the smallest safe baseline;
cost 0 USD.

| Policy | Type | What it does | Attached to |
|---|---|---|---|
| `aa-rcp-enforce-tls` | RCP | Denies every request without TLS (`aws:SecureTransport = false`) to S3, STS, KMS, Secrets Manager and SQS resources of the member accounts, whoever the caller is; since S306 (AA-1278) also ECR, CloudWatch Logs, SNS and Cognito user pools, with `Bool` instead of `BoolIfExists` (same plain-HTTP requests; a request without the key is not denied). AWS example "Restrict access to only HTTPS connections to your resources" | OUs `Transitional` and `NonProd` (`rcp_ou_policies` in `rcp.tf`); not the root, not `Prod` yet |
| `aa-rcp-org-identity` | RCP | S306 (AA-1278): §7c | OU `NonProd` only |
| `aa-tag-policy-core` | Tag policy | Key spelling and allowed values of the tagging standard (the eight mandatory keys with their values; `Issue` = `AA-*`, `Severity`, `Mutable`). **Report only**: no `enforced_for`, so it blocks nothing; the Terraform tag guard stays the gate | Organization root (every account, the management account included) |

Enabling the RCP type makes AWS attach `RCPFullAWSAccess` to the root, every OU and every account. It allows
everything, cannot be detached and is not in Terraform, so plans never show it. RCPs, like SCPs, never apply to the
management account or to service-linked roles. The "deny access from outside the organization" RCP came in S306 with
its own exemptions (§7c).

Apply: row 3a of §4. Checks after it (read only; one line each; IDs are placeholders):

1. Policy types: `aws organizations list-roots --profile aa-mgmt --region us-east-1 --query "Roots[0].PolicyTypes"`
   lists `SERVICE_CONTROL_POLICY`, `RESOURCE_CONTROL_POLICY` and `TAG_POLICY`, all `ENABLED`.
2. Attachments: `aws organizations list-policies-for-target --target-id <transitional-ou-id> --filter RESOURCE_CONTROL_POLICY --profile aa-mgmt --region us-east-1`
   lists `RCPFullAWSAccess` and `aa-rcp-enforce-tls` (same for the `NonProd` OU);
   `aws organizations list-policies-for-target --target-id <root-id> --filter TAG_POLICY --profile aa-mgmt --region us-east-1`
   lists `aa-tag-policy-core`.
3. RCP refuses plain HTTP. Presign an object of a nonprod bucket
   (`aws s3 presign s3://<bucket>/<key> --expires-in 120 --profile aa365-admin --region us-west-1`), then `curl` the
   URL once as printed (`https://`, expected 200) and once with `http://` in front (expected 403 `AccessDenied`). The
   message names a resource control policy, or the bucket policy when the bucket denies non-TLS itself.
4. Nothing broke: the health and ready endpoints of the apps, one CI run that assumes a nonprod role (any Terraform
   Plan), and, within 24 h, new objects keep arriving in the account's CloudTrail, ALB access-log and SES buckets
   (AWS deliveries use TLS). AccessDenied "because of a resource control policy" anywhere: detach
   `aa-rcp-enforce-tls` from the OU in the console (management account, Organizations, Policies), then fix in a PR.
5. Tag compliance. Effective policy in the nonprod account:
   `aws organizations describe-effective-policy --policy-type TAG_POLICY --profile aa365-admin --region us-east-1`.
   Non-compliant resources of that account (per region):
   `aws resourcegroupstaggingapi get-resources --include-compliance-details --exclude-compliant-resources --profile aa365-admin --region us-west-1`
   (console: Resource Groups and Tag Editor, Tag policies). Expected findings: old ECS task-definition revisions with
   retired `Project` / `ManagedBy` spellings, a few hand-made secrets and snapshots; they feed the monthly C8 review,
   nothing to fix on the day. The organization-wide report (Organizations, Tag policies, compliance report) needs an
   S3 bucket in us-east-1 in the management account: not set up.

Rollback: detach in the console (always works from the management account), or revert the PR and apply. The plan
guard refuses deleting an organization policy or attachment and dropping a policy type, so that apply is dispatched
with `allow_guarded=true` and an `allow_reason`. Disabling the RCP type deletes nothing but takes every RCP off.
Widening later: add an OU to `rcp_ou_policies` (for `Prod`, when its first account lands); move to enforcement of the
tag policy (`enforced_for`) only after the C8 review shows a clean report.

## 7b. AI services opt-out policy and cost alerts after the transfer (S303)

**AI services opt-out (`ai_opt_out.tf`, OC-027).** Policy `aa-ai-services-opt-out`, type `AISERVICES_OPT_OUT_POLICY`,
attached to the organization root (every account, the management account included): `default` = `optOut` with
`@@operators_allowed_for_child_policies = ["@@none"]`, so every AWS AI service (and any added later) stops storing and
using our content for service improvement, in every account and Region, and no OU or account can opt back in. It
changes no permission and blocks no call. Cost 0 USD.

Checks after the apply (read only; one line each; IDs are placeholders):

1. `aws organizations list-roots --profile aa-mgmt --region us-east-1 --query "Roots[0].PolicyTypes"` lists
   `AISERVICES_OPT_OUT_POLICY` as `ENABLED` beside the three others.
2. `aws organizations list-policies-for-target --target-id <root-id> --filter AISERVICES_OPT_OUT_POLICY --profile aa-mgmt --region us-east-1`
   lists `aa-ai-services-opt-out`.
3. Effective policy in the nonprod account:
   `aws organizations describe-effective-policy --policy-type AISERVICES_OPT_OUT_POLICY --profile aa365-admin --region us-east-1`
   shows `default` -> `optOut`.
4. Nothing broke: the health and ready endpoints of the apps and one LLM gateway probe (Bedrock chat + one embedding).
   The policy is not an access control, so an AccessDenied there would have another cause.

Rollback: detach the policy in the console (management account, Organizations, Policies), or revert the PR and apply
with `allow_guarded=true` and an `allow_reason` (the plan guard refuses deleting an organization policy or attachment and
dropping a policy type).

**Budgets and anomaly monitors (OC-028).** Nothing to add in Terraform: the organization budget, one budget per account
and one anomaly monitor + subscription per account exist since apply 1 / apply 3 (`budgets.tf`), and budgets without
actions are free (none of ours has an action). Under the Billing Transfer this organization is the **bill source**, and
AWS Cost Anomaly Detection does not support bill-source accounts: existing and new monitors generate no alert (AWS
Billing user guide, "Transfer billing management to external accounts", Important impacts). So
`app_tag_anomaly_monitors_enabled` stays false (creating the per-App monitors would only add silent monitors), and the
cost alerts that still work are the budgets (pro forma figures) and the CIS daily AWS bill job. Revisit if the billing
model changes (the transfer ends, or the reseller offers anomaly alerts for our usage).

## 7c. Org-identity RCP (S306, AA-1278)

`aa-rcp-org-identity` (`policies/rcp-org-identity.json.tftpl`, about 0.9k characters minified) is the AWS
data-perimeter sample with the exemptions the S300 inventory found. Three Deny statements:

| Statement | Actions | Denies when |
|---|---|---|
| `EnforceOrgIdentitiesS3` | `s3:*` | the caller is not a principal of this organization (`aws:PrincipalOrgID`), not the ELB log-delivery account of us-west-1 (`aws:PrincipalAccount`, from `data.aws_elb_service_account`; it writes the ALB access logs), and not an AWS service principal |
| `EnforceOrgIdentities` | `sqs:*`, `kms:*`, `secretsmanager:*`, `sts:AssumeRole`, `sts:SetContext` | the caller is not a principal of this organization and not an AWS service principal |
| `EnforceConfusedDeputyProtection` | `s3:*`, `sqs:*`, `kms:*`, `secretsmanager:*`, `sts:*` | an AWS service principal acts for an account outside the organization (`aws:SourceOrgID`, only when `aws:SourceAccount` is present) |

Left out on purpose:

- STS web-identity and SAML calls (`AssumeRoleWithWebIdentity`, `AssumeRoleWithSAML`, `TagSession`,
  `SetSourceIdentity`): GitHub Actions OIDC and Identity Center requests carry no `aws:PrincipalOrgID`. The sessions
  they create are member-account principals and pass the policy (the AWS Control Tower CT.STS.PV.1 list).
- Cognito user pools (sign-in calls are anonymous), AWS Sign-In, SNS (e-mail confirm links are anonymous), Logs, ECR
  and the other newer RCP services.
- Calls from a member account to a resource outside the organization (the Bedrock invoker role of the LLM serving
  account, the cost reader roles): the RCPs of the account that owns the resource apply, not these.

The same change removes the bronze bucket statement for the Bedrock batch role of an account outside the organization
(`modules/s3`; Batch has been closed by its kill switch since AA-642). Reopening Batch needs a batch role inside the
organization or a reviewed exemption here first.

Apply: row 3c of §4. Checks after it (read only; one line each; IDs are placeholders):

1. Attachments: `aws organizations list-policies-for-target --target-id <nonprod-ou-id> --filter RESOURCE_CONTROL_POLICY --profile aa-mgmt --region us-east-1`
   lists `RCPFullAWSAccess`, `aa-rcp-enforce-tls` and `aa-rcp-org-identity`; the same call for `<transitional-ou-id>`
   lists only the first two.
2. Nothing broke, at once: the app health and ready endpoints; one CI run that assumes a nonprod role (any Terraform
   Plan, an app deploy); an Identity Center sign-in into the nonprod account (`aws sts get-caller-identity --profile aa365-sso`);
   a presigned download (§7a check 3, the `https://` half); a staff Cognito sign-in.
3. Over the next 24 h, CloudTrail of the nonprod account shows no denial that names a resource control policy:
   `aws cloudtrail lookup-events --start-time <apply time> --profile aa365-sso --region us-west-1 --query "Events[?contains(CloudTrailEvent, 'resource control policy')].[EventTime,EventName,EventSource]" --output table`
   and the same command with `--region us-east-1` (calls to the global STS endpoint, such as an `sts:AssumeRole`
   the policy denies, are logged there). Pass no `--max-results`: it is the API page size, and setting it by hand
   turns off the CLI's automatic paging, so the filter would see only the newest page and miss an older denial.
   The filter matches the denial text itself, so no `ReadOnly` split is needed. lookup-events covers management
   events; S3 object reads and writes are data events, so check 4 covers them.
4. Deliveries keep arriving: the newest object under `alb-access-logs/` of the diagnostics ALB-log bucket, and the
   newest object of the account's CloudTrail bucket, are younger than the apply (`aws s3api list-objects-v2 --bucket <bucket> --prefix <prefix> --query "sort_by(Contents,&LastModified)[-1].LastModified" --profile aa365-sso --region us-west-1`).
5. Access Analyzer, after the `accounts/aa365` apply of the same change: archive rules act on new findings only, so
   run the rule once over the existing ones
   (`aws accessanalyzer apply-archive-rule --analyzer-arn <analyzer-arn> --rule-name identity-center-admin-permission-set --profile aa365-sso --region us-west-1`),
   then `aws accessanalyzer list-findings-v2 --analyzer-arn <analyzer-arn> --filter '{"status":{"eq":["ACTIVE"]}}' --profile aa365-sso --region us-west-1`
   shows 0 ACTIVE findings; the bronze batch finding turns RESOLVED after the next scan.

Rollback (always works from the management account, RCPs never bind it):
`aws organizations detach-policy --policy-id <aa-rcp-org-identity-id> --target-id <nonprod-ou-id> --profile aa-mgmt --region us-east-1`
(the policy ID is in `terraform output rcp_ids`, or `aws organizations list-policies --filter RESOURCE_CONTROL_POLICY`),
then fix in a PR; the plan guard refuses the detach as a Terraform change, so a revert apply is dispatched with
`allow_guarded=true` and an `allow_reason`. For the TLS widening the same command with the `aa-rcp-enforce-tls` ID
takes the whole TLS RCP off; a revert of `rcp.tf` puts back the five-service version.
**After a hand detach, no other apply of this root may run until the fix PR is merged:** the attachment is still in
the state and in `rcp_ou_policies`, so any routine apply would quietly attach the policy again (the plan guard refuses
deletes, not creates). The fix PR first removes `"aa-rcp-org-identity"` (or the TLS policy) from
`rcp_ou_policies.nonprod`; after a refresh its plan is a no-op for the attachment.

## 8. After the organization trail runs

- After 7 days of clean delivery, remove the nonprod account's own trail `aa-cis-dev-trail` from `accounts/aa365`
  in a PR and apply it **through the CI apply role** (`aa-cis-infra-tf-apply`, Terraform Apply workflow): once the
  account is in an OU, SCP 2 denies `DeleteTrail` to every other principal. Until then the organization pays for a
  second copy of the account's management events (2 USD per 100k events; about 17-53 USD per 30 days, §10). Keep its
  old bucket until its Object Lock retention
  ends. The plan guard refuses every `aws_cloudtrail` delete (§11), so dispatch that apply with
  `allow_guarded=true` and `allow_reason` naming this step.
- Done in code in S309 (ops calendar OC-102): `aws_cloudtrail.main` is removed from `accounts/aa365`; its bucket,
  bucket policy, lifecycle, versioning, Object Lock and KMS key stay (`observability.tf` CloudTrail header). The
  EventBridge rules of that account (`identity_alerts.tf`, `security_baseline.tf`, `security_sso_signin.tf`) keep
  working on the organization trail: AWS places a copy of an organization trail in every member account and Region,
  and EventBridge needs a trail in the account that is logging management events (read + write here). After the
  apply, check one monitored call still raises its alert (`docs/runbooks/oc-102-account-trail-removal.md`); if it
  does not, re-add the trail from git history and apply (a create passes the plan guard).
- Later, optional: delete the root credentials of invited accounts through centralized root access, once their root
  e-mail is confirmed as company-owned.

## 9. Rollback

| Problem | Rollback |
|---|---|
| An SCP blocks real work in an account | Set that account's `ou = "root"` and apply (no SCP of ours there), or in the console detach the one policy from the OU. Then fix the policy text in a PR |
| The nonprod account must go back while still under the root (after the accept, before apply 3: billing, credits or Bedrock broke) | (a) Direct transfer back: the reseller's management account invites it and the account accepts (no SCP of ours applies at the root). (b) Management side: `aws organizations remove-account-from-organization --account-id <id> --profile aa-mgmt --region us-east-1`; AWS refuses it unless the account has a valid payment method, full contact details and a support plan (Basic is fine), and the standalone account then pays its own bill. Neither path needs a Terraform change (the account is not in the state yet). If only a Bedrock Marketplace model (Cohere Embed v4, Writer) fails, raise it with the reseller the same day before rolling back |
| The account in `Transitional` must go back (after apply 3) | SCP 1 denies `LeaveOrganization`, which an accept of another organization's invitation needs. Either set its `ou = "root"` and apply locally (or detach `aa-scp-deny-leave-close` from `Transitional` in the console), then (a) above; or (b) above, which SCPs never block, with the same standalone conditions. Then drop its entry and `terraform state rm` it |
| `OrganizationAccountAccessRole` (nonprod) or `aa-org-member-access` must go | The nonprod role carries `prevent_destroy`: remove that line in a PR, then a local targeted destroy (CI apply cannot write either role). The nonprod account stays reachable through its own admin profile and, after the move, Identity Center |
| An SCP breaks every account at once | Management console, Organizations, Policies: detach it from the three OUs (SCPs never bind the management account, so this always works) |
| Identity Center sign-in broken | Root of the management account (FIDO2), fix Identity Center; member accounts through `OrganizationAccountAccessRole` |
| Organization trail fails | Remove `aws_cloudtrail.organization` in a PR and apply; the bucket stays (`prevent_destroy`) |
| The trail bucket itself must go | Not within 365 days of the last log file without a GOVERNANCE bypass: every object version is locked, and deleting one needs `s3:BypassGovernanceRetention` plus the bypass header, object by object. Plan for the bucket to live a year after the last write |
| A member must leave the organization | Not through Terraform (`prevent_destroy`): remove it from the management side (standalone conditions above), or move it to the root first and let it accept another organization's invitation (direct transfer), then drop its entry and `terraform state rm` it |
| Abandon the whole root before members join | Possible while the organization has no member: remove the `prevent_destroy` lines deliberately in a PR, destroy, close the organization (the trail bucket stays until its locks expire) |

## 10. Cost

| Item | USD per month |
|---|---|
| Organizations, Identity Center, SCPs, RCP, tag and AI services opt-out policies, budgets without actions, Cost Anomaly Detection | 0 |
| KMS key of the trail | 1 |
| Trail bucket (management events, a few GB a year) | under 0.5 |
| Second copy of the nonprod account's management events, from the accept until its own trail is removed (§8; removed in S309, OC-102) | about 17-53 per 30 days (estimate); 0 after the removal |
| **Total** | **about 1-2.5; about 19-56 while the second copy runs** |

The second copy (S298 estimate, not billed data): the first copy of management events per account and region is
free, and the nonprod account's own multi-region trail `aa-cis-dev-trail` is that copy today (the reseller runs no
organization trail on it). From the accept, `aa-org-trail` (all management events, no data events, no Insights) also
logs the account, and that copy is billed at 2 USD per 100k events. The account's trail logs showed about 28k-88k
events a day (log size on 20/11 and 25-28/11 times a sampled events-per-byte ratio), so about 0.55-1.75 USD a day:
about 4-12 USD for the 7-day overlap of §8, about 17-53 USD for 30 days. The extra S3 and KMS requests are cents. The
line most likely shows on this management account as the trail owner (inference); it is on the same consolidated
bill either way. Read the real figure in Cost Explorer (service CloudTrail) a few days after the accept and keep the
overlap short.

## 11. CI wiring

Built in code (AA-1004): `cicd.tf` here, plus jobs in `terraform-plan.yml`, `terraform-apply.yml` and
`terraform-drift.yml`. It goes live after the one-time steps 11.1 and 11.2. Until then the plan and drift jobs of this
root warn and skip (they fail instead once the repo variable `MGMT_CI_LIVE` is `true`), and the root is applied as in
§4.

| Workflow | When | Role in the management account | OIDC subject (immutable form) |
|---|---|---|---|
| Terraform Plan, job "Terraform Plan (management)" | A PR touching `accounts/management/**`, `terraform-plan.yml` or `drift_report.py` | `aa-terraform-plan` (read only) | `...:pull_request` |
| Terraform Drift, matrix entry `accounts/management` | Nightly 05:37 UTC and by hand, from `main` | `aa-terraform-plan` | `...:ref:refs/heads/main` |
| Terraform Apply Dev, `root = management`, job "Terraform Plan (management, for review)" | Manual dispatch from `main` | `aa-terraform-plan` | `...:ref:refs/heads/main` |
| Same run, job "Terraform Apply (management)" | After the `org` environment's reviewer approves | `aa-terraform-apply` (boundary `aa-terraform-apply-boundary`) | `...:environment:org`, plus the `ref` claim `refs/heads/main` |

- **No blind approval.** The review-plan job writes the masked plan summary and a digest (SHA-256 of the sorted
  planned address/action list). The reviewer reads that summary, then approves the `org` deployment. The apply job
  first checks that `org` carries a required reviewer and a branch policy (an environment GitHub auto-creates on a first
  run has neither) and stops before any secret or credential if not; then it re-plans with the apply role and fails
  when the digest differs from the reviewed one; then the plan guard; then it applies exactly that saved plan. The
  digest covers addresses and actions, not attribute values: a value-only difference between the two plans (same
  resources, same actions) is not caught.
- **No plan text in the logs.** This root's plan holds e-mail addresses and member account IDs, and the repo's run
  logs are public. Terraform runs with `-json` into `RUNNER_TEMP`; `tools/terraform/drift_report.py` (`--mode plan`,
  `--mode apply`, drift) writes only resource addresses, actions and masked errors to the job summary; the index key
  of an `aws_identitystore_*` address is redacted (`[{key}]`), and `sso_users` keys must be handles `u1`, `u2`, ...
  (validated). Every 12-digit number and e-mail in the inputs is masked in the log before Terraform starts. No
  `terraform output` in CI.
- **Plan guard.** Besides the aa365 types, `plan_guard.py` refuses any delete, replace or forget of an organization,
  OU, member account, organization policy (SCP, RCP, tag policy) or policy attachment, trail, trail bucket policy, centralized root access, permission set (or its
  policy), account assignment, Identity Center user, group or membership, and an update of the organization that drops
  an enabled policy type or a trusted-access principal (or leaves either unknown). Create, other updates and import
  pass. An intended change (a user who leaves, README §8 trail removal) is dispatched with `allow_guarded=true` and an
  `allow_reason`.
- **Apply role scope.** Organizations, identity store, Identity Center (`sso:*` through AWS managed
  `AWSSSOMasterAccountAdministrator`), budgets, anomaly detection, CloudTrail, the trail key and bucket settings, this
  root's state objects, plus `ReadOnlyAccess` for refresh. Its boundary denies: **every IAM role write and PassRole**
  (`UpdateAssumeRolePolicy` included, on every role, the Identity Center `aws-reserved/sso.amazonaws.com/` roles too:
  Identity Center provisions those itself), every SAML / OIDC provider write, users, keys, groups and customer managed
  policies, leaving / closing / removing accounts, deleting the organization, invitations, delegated administrators,
  `account:*`, switching off centralized root access, `cloudtrail:StopLogging`, deleting the trail bucket or any log
  object, governance bypass, disabling, deleting or decrypting with the trail key, `sts:AssumeRole` and
  `sts:AssumeRoot`. If a CI apply of an account assignment in this (management) account ever fails with an IAM
  AccessDenied, that assignment change is a local apply (§4).
- **`account:*` is local only.** Alternate contacts, the account name and other Account Management settings (of this
  or a member account) are never changed by CI; they stay console or local-apply steps (§2 step 1). The trusted access
  for `account.amazonaws.com` in `organization.tf` only lets a local session set them from here.
- **Bootstrap objects.** Everything in `cicd.tf` (OIDC provider, both roles, their policies, the boundary), the role
  `aa-org-member-access` and the role `AA4-CostExplorer-Reader` (`cost_explorer_reader.tf`, AA-1197) are changed
  only by a local apply (§4 wrapper). A CI apply of such a change fails with AccessDenied by design.

### 11.1 One-time bootstrap (local, tech lead's session)

After apply 2 of §4 (the organization exists; `AA-Bootstrap` or an `AA-Admin` session), from the commit that holds
`cicd.tf`, in `accounts/management/`, with the usual `terraform.tfvars`:

1. **Rename the `sso_users` key** of the tech lead from `techlead` to `u1` in the local `terraform.tfvars` (keys must
   match `^u[0-9]+$`, the plan fails otherwise). `identity_center.tf` carries `moved` blocks for exactly that rename, so
   the plan shows the user and its group membership as **moved**, not destroyed and created: the user keeps its ID,
   password and MFA device. Any other key needs its own `moved` block in a PR first.
2. Plan with the §4 wrapper (`plan -out=mgmt.tfplan`). Expected: **9 to add, 0 to change, 0 to destroy** (plus the two
   moves of step 1) when the rest of the root is in sync: `aws_iam_openid_connect_provider.github_actions`,
   `aws_iam_role.ci_plan`, `aws_iam_role_policy_attachment.ci_plan_readonly`, `aws_iam_role_policy.ci_plan`,
   `aws_iam_policy.ci_apply_boundary`, `aws_iam_role.ci_apply`, `aws_iam_role_policy_attachment.ci_apply_managed`
   (2: `ReadOnlyAccess`, `AWSSSOMasterAccountAdministrator`) and `aws_iam_role_policy.ci_apply`. Anything else in the
   plan: stop and find out why.
3. Apply that plan with the same wrapper (`apply mgmt.tfplan`).
4. Verify (one line each):

   ```bash
   aws iam get-role --role-name aa-terraform-apply --profile aa-mgmt --query "Role.[MaxSessionDuration,PermissionsBoundary.PermissionsBoundaryArn]" --output text
   aws iam list-open-id-connect-providers --profile aa-mgmt --output text
   ```

   Expected: `3600` and the `aa-terraform-apply-boundary` ARN; one provider ending in `token.actions.githubusercontent.com`.

Rollback: remove `cicd.tf` in a PR and apply that locally (a CI apply cannot remove the CI roles: bootstrap objects).

### 11.2 GitHub settings (once, repo AdventureAsia365-Ecosys/AA-CIS-Infra), in this order

The environment comes **first**: a dispatch that names a missing environment makes GitHub create it with no
protection rule, and the apply job would then run unreviewed (its own check stops it, but do not rely on one guard).

1. **Environment `org`** with a required reviewer (the tech lead) and deployment branches limited to `main`. The
   reviewer's numeric user ID comes from `gh api users/<login> --jq .id`. Write
   `{"reviewers":[{"type":"User","id":<user id>}],"prevent_self_review":false,"deployment_branch_policy":{"protected_branches":false,"custom_branch_policies":true}}`
   to a scratch file `env-org.json`, then:

   ```bash
   gh api -X PUT repos/AdventureAsia365-Ecosys/AA-CIS-Infra/environments/org --input env-org.json
   gh api -X POST repos/AdventureAsia365-Ecosys/AA-CIS-Infra/environments/org/deployment-branch-policies -f name=main -f type=branch
   gh api repos/AdventureAsia365-Ecosys/AA-CIS-Infra/environments/org --jq "[.protection_rules[].type, .deployment_branch_policy]"
   ```

   Expected from the last line: `required_reviewers` and `branch_policy` rules, custom branch policies on.
   `prevent_self_review` is off on purpose: the gate is there to stop an unattended (agent or bot) dispatch, and the
   tech lead may dispatch and approve their own run. No `org-plan` environment: a reviewer in front of every PR plan
   adds nothing to a read-only role.
2. **Repository secret `MGMT_ACCOUNT_ID`**: the 12-digit management account ID. CI builds both role ARNs and the
   state bucket name (`aa-tfstate-<id>-usw1`, §3) from it, so there is no bucket setting. The value is typed at the
   prompt, never on the command line:

   ```bash
   gh secret set MGMT_ACCOUNT_ID --repo AdventureAsia365-Ecosys/AA-CIS-Infra
   ```

3. **Repository secret `MGMT_TFVARS`**: the content of the local `terraform.tfvars` (with the `u1` key of 11.1) without
   the `aws_profile` line (CI refuses a secret that sets it). Run from `accounts/management/`:

   ```bash
   grep -vE '^[[:space:]]*aws_profile[[:space:]]*=' terraform.tfvars | gh secret set MGMT_TFVARS --repo AdventureAsia365-Ecosys/AA-CIS-Infra
   ```

   Set it again after every change of `terraform.tfvars` (users, member accounts, flags), before the next CI plan;
   otherwise CI plans against old inputs and shows changes that undo the local ones.

   Secrets, not variables: GitHub masks secrets in the public logs, not variables. Repository level, not environment:
   the PR plan, the drift run and the review plan have no environment (their OIDC subjects are `pull_request` and
   `ref:refs/heads/main`, which is what the plan role trusts), and an environment's secrets reach only jobs in that
   environment. Fork PRs get neither the secrets nor an OIDC token.
4. **Repository variable `MGMT_CI_LIVE` = `true`**, last: from then on a missing secret fails the management plan and
   drift jobs instead of warning.

   ```bash
   gh variable set MGMT_CI_LIVE --body true --repo AdventureAsia365-Ecosys/AA-CIS-Infra
   ```

### 11.3 First CI runs to expect

1. **Drift, by hand on `main`** (Actions, Terraform Drift, Run workflow) once the PR with `cicd.tf` is merged and
   11.1-11.2 are done. Expected: the `accounts/management` entry green, "In sync". The aa365 entry is unchanged.
2. **PR plan**: the next PR touching `accounts/management/**` shows job "Terraform Plan (management)" with
   **"No changes"** in its summary (or only that PR's changes).
3. If either shows changes nobody made: `MGMT_TFVARS` differs from the local `terraform.tfvars` (set it again, 11.2),
   or someone changed the account outside Terraform. Do not apply until the difference is explained. An AccessDenied
   during refresh names a read missing from `aa-terraform-plan` (`PlanRefreshReads` in `cicd.tf`): add it and repeat
   11.1 (local apply).
4. **First CI apply** only for a real change: Terraform Apply Dev, `root = management`. Read the summary of
   "Terraform Plan (management, for review)", then approve the `org` deployment; the apply job's summary shows the
   environment check, the re-plan (same digest), the guard result and what was applied.

