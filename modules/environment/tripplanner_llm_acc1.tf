# =============================================================================
# AA-1280 (S306, ecosystem audit S300 §7.1 item X1) — TripPlanner's Bedrock hop on acc1, so the planning chat and the
# narration still answer when acc3 refuses a model.
#
# Why: acc3 refuses seven chat models at account level (since 29/10); acc1's AA1-Bedrock-Invoker serves every gateway
# chat model (root ADR 0001a, Note S278). CIS (since AA-1095) and the CRM (since AA-1138) already assume it; TripPlanner
# called only acc3, so a refusal there left its chat without an answer.
#
#   Resources (only when var.tripplanner_llm_acc1_enabled AND the acc1 ID input is set):
#     - inline policy aa-tripplanner-<env>-lambda-llm-acc1 on the TripPlanner Lambda role: sts:AssumeRole on exactly
#       acc1's AA1-Bedrock-Invoker. The model grant lives on acc1 (the invoker role's own policy); the acc1 root's trust
#       names this role with its own ExternalId (statement AllowAcc2TripPlannerLambdaAssume).
#     - assembly Lambda env (tripplanner.tf): BEDROCK_ACCT_PAYER (the env var the CIS connection row `acc1` names, CIS
#       migration 406; local.tp_llm_acc1_account, empty when off), BEDROCK_ROLE_NAME_PAYER and BEDROCK_EXTERNAL_ID_PAYER,
#       read by AA-TripPlanner-Web backend/config.py for a deployment on that connection. The browse Lambda gets nothing:
#       it only embeds, and acc1 has no embedding deployment.
#   Off = no policy and an empty BEDROCK_ACCT_PAYER: the TripPlanner gateway leaves the acc1 deployments out of the route
#   ("no TripPlanner credentials for this connection"), as before.
#
# Geography (review S306): root ADR 0009 decision 10 keeps TripPlanner stages off global. inference profiles until the
# terms cover them. The TripPlanner gateway therefore calls the us. twin of each CIS deployment's global. wire id
# (AA-TripPlanner-Web backend/shared/inference_geo.py), and the acc1 invoker grants those us. profiles
# (accounts/acc1-bedrock local.tp_us_models). Apply the acc1 root first: its grant and the trust go together.
#
# The acc1 ID is never committed here (public repo): it is var.bedrock_acct_payer, the root's local.bedrock_acct_payer
# (repo secret BEDROCK_ACCT_PAYER_ID, bedrock_satellite_assume.tf). The ExternalId is not a secret (the acc1 root
# carries it in clear, like the CIS and CRM ones); it pins the trust to TripPlanner's own assume call.
#
# Order: (1) the acc1 root apply (the trust statement); (2) this apply; (3) the AA-TripPlanner-Web deploy that reads
# the env (the running code before it ignores the three variables). TripPlanner's spend on acc1 is its own share of the
# connection budget (CIS AI gateway > Budgets, AA-CIS-App migration of AA-1280), enforced fail closed under the dev
# spend rules. Cost: IAM $0.
# =============================================================================

variable "tripplanner_llm_acc1_enabled" {
  description = "AA-1280: let the TripPlanner assembly Lambda assume acc1's AA1-Bedrock-Invoker (CIS connection acc1): sts:AssumeRole on that role only and the Lambda env BEDROCK_ACCT_PAYER / BEDROCK_ROLE_NAME_PAYER / BEDROCK_EXTERNAL_ID_PAYER. Needs the acc1 ID (repo secret BEDROCK_ACCT_PAYER_ID). Apply the acc1 root's trust statement first."
  type        = bool
  default     = false
}

locals {
  tp_llm_acc1_on = var.tripplanner_llm_acc1_enabled && var.bedrock_acct_payer != ""

  tp_llm_acc1_role_name = "AA1-Bedrock-Invoker"
  tp_llm_acc1_role_arn  = "arn:aws:iam::${var.bedrock_acct_payer}:role/${local.tp_llm_acc1_role_name}"
  # The same value as local.tp_external_id of accounts/acc1-bedrock/main.tf (tools/terraform/tests checks both).
  tp_llm_acc1_external_id = "aa1280-tripplanner-bedrock-acc1"

  # The assembly Lambda's BEDROCK_ACCT_PAYER (tripplanner.tf): empty when off, so the app never tries acc1.
  tp_llm_acc1_account = local.tp_llm_acc1_on ? var.bedrock_acct_payer : ""
}

resource "aws_iam_role_policy" "tripplanner_lambda_llm_acc1" {
  count = local.tp_llm_acc1_on ? 1 : 0

  name = "${local.tp_name_prefix}-lambda-llm-acc1"
  role = aws_iam_role.tripplanner_lambda_exec.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      # AA-1280: TripPlanner's acc1 hop (AA-TripPlanner-Web backend/shared/llm_gateway.py, connection acc1).
      Sid      = "TripPlannerAssumeAcc1BedrockInvoker"
      Effect   = "Allow"
      Action   = "sts:AssumeRole"
      Resource = local.tp_llm_acc1_role_arn
    }]
  })
}
