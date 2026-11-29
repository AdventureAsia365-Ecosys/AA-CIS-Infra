# AA-1197 (S299, lane L5): read-only cost roles on acc1 and the management account

## Decisions

- acc1 `AA1-CostExplorer-Reader` trusts the acc2 CIS ECS task role by literal ARN, like `AA1-Bedrock-Invoker` and
  acc3's reader: the static trust inventory cannot read an expression, and acc2's ID is the one ID the acc1 root may
  hold (`test_aa1095_acc1_no_id.py`). ExternalId `aa1197-cost-reader-acc1`.
- The management root writes no account ID, so `AA4-CostExplorer-Reader` takes the caller account from a new input
  `cost_reader_caller_account_id` (default null = no role). No fallback to `member_accounts["nonprod"]`: that would
  make a CI plan want an IAM role write the CI apply boundary denies as soon as the nonprod entry is added. The role is
  a bootstrap object, applied locally like `cicd.tf` and `org_member_access.tf`.
- acc2's grant reuses the account ID inputs that already reach aa365: `local.bedrock_acct_payer` (secret
  `BEDROCK_ACCT_PAYER_ID`) for acc1 and `var.org_management_account_id` (secret `MGMT_ACCOUNT_ID`) for the management
  account. Each statement is left out while its ID is unset. No new task env: the CIS app already gets both IDs
  (`BEDROCK_ACCT_PAYER`, `AWS_MGMT_ACCOUNT_ID`, `modules/ecs`) and builds the role ARN with the ExternalId in code, as
  it does for acc3 (`shared/aws_client/cost_explorer.py`).

## Changed

- acc1 permissions add `aws-portal:ViewBilling` next to the two `invoicing:` actions the brief listed: the service
  authorization reference says `ListInvoiceSummaries` and `GetInvoicePDF` also authorize it
  (https://docs.aws.amazon.com/service-authorization/latest/reference/list_invoicing.html). It is a read.

## Tradeoffs

- One tagged role per account rather than a cross-account Cost Explorer setup in the management account: acc1 is not
  in the AA organization (it pays its own organization of acc1 + acc3), so only a role in acc1 sees acc1 and acc3 from
  the payer side.

## Should know

- Cost: 0 USD for the roles; 0.01 USD per Cost Explorer request (about 0.30 USD a month for the monthly bill job).
- The management input must also go into the `MGMT_TFVARS` secret, or a CI plan or drift run of that root wants to
  destroy the role.
- The CIS side (the Cost Explorer client fetching acc1 / management months) is a separate change in AA-CIS-App.
