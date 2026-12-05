# Nonprod account: read-only checks before the move into the AA organization (AA-1004)

> **Profiles (AA-1004, S305).** The move is done. Since then the daily operator profile of the nonprod account is
> `aa365-sso` (Identity Center, permission set AA-Admin); `aa365-admin` (IAM user + MFA) is the fallback and the
> break-glass path. The commands below keep the profile they were run with on the day, as the record.

The nonprod account (acc2, profile `aa365-admin`) moves from the reseller's AWS organization into the AA organization
on **02/12/2026 (Vietnam time) by direct account transfer**: the AA management account invites, the nonprod account
accepts while still in the reseller's organization, with no standalone window (S298; procedure in
[`accounts/management/README.md`](../../accounts/management/README.md) §6, the list for the day in
[`org-move-day-of-checklist.md`](org-move-day-of-checklist.md)). The management account accepted the reseller's
Billing Transfer on 29/11 (start 2026-12-01 00:00 UTC). This page lists what can be checked **from the member
account, read only**, what a member account cannot see at all, and the questions only the reseller can answer.
The checks ran in S273, S283 and S298; the results are in the session notes.

Rules for running it:

- Every command is one line and changes nothing (no `# WRITE` command on this page). Profile `aa365-admin`, region
  `us-west-1` (Organizations is global; its calls answer from any region). Run
  `aws sts get-caller-identity --profile aa365-admin --region us-west-1` first and check the account.
- Outputs hold the reseller's organization ID, its management account ID and e-mail. Paste them only into the private
  notes of the session, masked (`python3 tools/docs/aws_mask.py`) if they go anywhere in a repo; never into this public
  repo.
- `aws iam` reads are refused to agent subagents by a hook; the orchestrating session or the tech lead runs them.

## 1. What a member account can see

| # | Check | Command | Read the result |
|---|---|---|---|
| 1.1 | Organization membership | `aws organizations describe-organization --profile aa365-admin --region us-west-1` | `FeatureSet = ALL` and `SERVICE_CONTROL_POLICY` `ENABLED` in `AvailablePolicyTypes` mean the reseller **can** attach SCPs to this account (checked S273: both true). It does not say which SCPs are attached. After the accept, `Organization.MasterAccountId` is the AA management account |
| 1.2 | Pending invitations | `aws organizations list-handshakes-for-account --profile aa365-admin --region us-west-1` | Empty before the invitation (checked 29/11). After README §6 step 5: one `INVITE` from the AA organization, state `OPEN` (it expires after 15 days) |
| 1.3 | Does the accept pass the reseller's SCPs? | First the admin role: `aws sts get-caller-identity --profile aa365-admin --query Arn --output text` (an `assumed-role/<role>/<session>` ARN; the role ARN is `arn:aws:iam::<account>:role/<role>`). Then `aws iam simulate-principal-policy --policy-source-arn <admin role arn> --action-names organizations:AcceptHandshake organizations:LeaveOrganization iam:CreateServiceLinkedRole --profile aa365-admin --region us-west-1 --query "EvaluationResults[].[EvalActionName,EvalDecision,OrganizationsDecisionDetail.AllowedByOrganizations]" --output text` | A direct transfer needs `AcceptHandshake` **and** `LeaveOrganization` (accepting moves the account out of its current organization; an SCP that denies `LeaveOrganization` blocks the transfer), plus `iam:CreateServiceLinkedRole` when the Organizations service-linked role is missing (it normally exists from the current organization). The simulator evaluates the SCPs of a member account and reports them in `OrganizationsDecisionDetail`. Results: `LeaveOrganization` allowed (S283), `AcceptHandshake` allowed (S298, 29/11). `True` is strong evidence but not proof: the simulator skips SCP conditions on context keys it is not given, and it does not evaluate resource control policies. A refused accept changes nothing (the account stays where it is) |
| 1.4 | Would the reseller's SCPs let us create the organization admin role? | `aws iam simulate-principal-policy --policy-source-arn <admin role arn> --action-names iam:CreateRole iam:AttachRolePolicy iam:PutRolePolicy iam:TagRole --resource-arns arn:aws:iam::<account>:role/OrganizationAccountAccessRole --profile aa365-admin --region us-west-1 --query "EvaluationResults[].[EvalActionName,EvalDecision,OrganizationsDecisionDetail.AllowedByOrganizations]" --output text` | All `allowed` + `True` (S283): the local apply of README §6 step 2 could run before the move. It was held and now runs after the move, while the account sits in `Transitional` (where SCP 2 does not apply) |
| 1.5 | Does a role with that name exist already? | `aws iam get-role --role-name OrganizationAccountAccessRole --profile aa365-admin --region us-west-1 --query "Role.[Arn,CreateDate]" --output text` | `NoSuchEntity` (expected, S283; the S256 Access Analyzer triage saw no such trust): keep `org_access_adopt_existing_role = false`. If it exists, read its trust once (`--query Role.AssumeRolePolicyDocument`), mask it, and set the flag to `true` before the apply (the apply then imports it, replaces its trust and detaches every other policy) |
| 1.6 | Every role trusted from outside (all principal kinds) | `python3 -B tools/terraform/iam_trust_inventory.py live --profile aa365-admin --region us-west-1 --access-analyzer` | Lists the reseller's Identity Center role (`AWSReservedSSO_AdministratorAccess_*`, SAML) and anything else trusted from another account. These are the clean-up items for the first session from 03/12; run it again after the clean-up |
| 1.7 | Contact details for the remove-account rollback | `aws account get-contact-information --profile aa365-admin --region us-west-1`, then `aws account get-alternate-contact --alternate-contact-type BILLING --profile aa365-admin --region us-west-1` (and the same with `SECURITY`, `OPERATIONS`) | **Not needed for the move**: a direct transfer asks for no payment method, contact details or support plan. They matter only for the rollback that removes the account from the AA organization (README §9): AWS lets an account become standalone only with full contact details, a valid payment method and a support plan (Basic is fine). `SECURITY` and `OPERATIONS` were set on 29/11. An `AccessDenied` means the reseller manages the account's settings centrally: ask R4. The payment method has no read-only CLI: the root user checks Billing, Payment preferences in the console |
| 1.8 | Region inventory for SCP 3 (before leaving `Transitional`, not before the move) | `aws ec2 describe-regions --profile aa365-admin --region us-west-1 --query "Regions[].RegionName" --output text \| tr '\t' '\n' \| xargs -I{} sh -c 'echo {} $(aws resourcegroupstaggingapi get-resources --region {} --profile aa365-admin --query "length(ResourceTagMappingList)" --output text)'` | Any count above 0 outside `us-west-1`, `us-east-1`, `us-west-2` is a resource SCP 3 would cut off: move or delete it first. Known: the us-east-2 EventBridge rule `aa-sec-dev-root-forward` (README §6 step 7). Untagged resources do not show here; the untagged report (`tools/finops/`) and Cost Explorer by region cover them (Cost Explorer API calls cost 0.01 USD each) |

## 2. What a member account cannot see

These calls are management-account (or delegated administrator) only. From the nonprod account they answer
`AccessDeniedException` ("You don't have permissions to access this resource"), whatever the admin role holds:

- `organizations list-policies-for-target`, `list-policies`, `describe-policy` (which SCPs exist, which apply here);
- `organizations list-parents`, `list-roots`, `list-organizational-units-for-parent` (where the account sits);
- `organizations describe-account`, `list-accounts` (its own entry as the reseller recorded it);
- `organizations describe-effective-policy` does not cover SCPs at all (only management policy types such as tag or
  backup policies);
- the reseller's billing settings: invoices, credits, the payer account's Cost and Usage Reports; cost allocation tag
  activation (`ce list-cost-allocation-tags` answers "Linked account doesn't have access to cost allocation tags").

So the exact SCP text, and the reseller-side billing setup, can only come from the reseller.

## 3. Questions for the reseller

The business owner or the tech lead sends them in writing; the answers go into the private session notes.

| # | Question | Why we need it | Status (29/11) |
|---|---|---|---|
| R1 | Which SCPs apply to our account? Does any of them deny `organizations:LeaveOrganization`? Do you agree to a direct transfer (our management account invites, our account accepts) with no remove action from your side? Is our account a delegated administrator of any service in your organization? | A direct transfer needs `LeaveOrganization` and `AcceptHandshake` to pass your SCPs (check 1.3); a delegated administrator cannot leave until it is deregistered | Answered: direct transfer on 02/12 confirmed by the reseller; check 1.3 allowed both actions. Delegated administrator: confirm in writing (a refusal at accept time changes nothing, but costs the day) |
| R2 | Does any SCP or permission boundary of yours deny IAM writes on a role named `OrganizationAccountAccessRole`, or on roles in general, in our account? | Whether the organization admin role could be created before the move (check 1.4) | Moot: check 1.4 allowed it; the role is created after the move |
| R3 | Which of your tools or access remain in the account after it leaves (Identity Center permission sets, StackSets, Config rules, delegated administrators, RAM shares, Marketplace subscriptions)? Will you remove them, or may we delete them from 03/12? | Clean-up list; nothing of theirs may keep a way in (check 1.6) | Open |
| R4 | Are the account's contact details, payment method and support plan set so it could stand alone? If you manage them centrally, who sets them? | **Only for the remove-account rollback** (README §9); the direct transfer does not need them | Contacts: `SECURITY` and `OPERATIONS` set 29/11, `BILLING` see check 1.7. Payment method: root user checks the console |
| R5 | Is the account's November usage, plus its hours from 01/12 00:00 UTC until the accept on 02/12, billed in full by your current organization? Can you send the July-November invoices and statements? | The final November figure and the old invoices can only come from you: a linked account never received the payer's invoices, and after the accept it no longer sees reseller-era Cost Explorer data (its own Bills page stays readable) | Order settled: Billing Transfer accepted 29/11 (start 2026-12-01 00:00 UTC), move 02/12. Invoices: open |
| R6 | Which Billing Conductor pricing plan is attached to the transfer (AWS-managed passthrough?), is any Billing Conductor fee passed on to us, and does the billing group cover an account that joins after the transfer started (pro forma visibility for our management and nonprod accounts)? | Who pays is settled by AWS (the bill-transfer account pays everything after the start); what we can **see** (pro forma Cost Explorer, budgets) depends on the billing group and the pricing plan. Pro forma hides credits and support charges and has daily or monthly granularity only | Tags activated in our management account 29/11 (`App`, `Component`, `Environment`, `Project`, `CostCenter`; not retroactive). Cost Anomaly Detection does not alert under the transfer (AWS docs), so budgets (e-mail only) are the spend alarm. Pricing plan and billing group: open |
| R7 | Do you accept AWS Marketplace charges on the transferred bill (Bedrock third-party models such as Cohere Embed v4 and Writer Palmyra X5), and do you restrict Bedrock or Marketplace for our organization? | The bill-transfer account pays the Marketplace invoices; Cohere Embed v4 is our only embedding model, and whether its agreement keeps working on the new billing path shows only after the move | Open |

## After the checks

Record the results (masked) in the session notes. The day of the move follows
[`org-move-day-of-checklist.md`](org-move-day-of-checklist.md); README §6 steps 2-3 (the organization admin role and
its test) run in the first session from 03/12, while the account sits in `Transitional`.
