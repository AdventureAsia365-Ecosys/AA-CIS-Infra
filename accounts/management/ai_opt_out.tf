# =============================================================================
# AA-1004 OC-027 (S303) — the organization AI services opt-out policy.
#
# One policy, aa-ai-services-opt-out, attached to the organization root: every AWS AI service (the "default" key also
# covers services AWS adds later) stops storing and using content it processes for the development and improvement of
# AWS AI services, in every account of the organization (the management account included: unlike SCPs and RCPs, this
# policy type applies there) and in every Region. @@operators_allowed_for_child_policies = @@none: no OU or account
# policy can opt back in.
#
# It changes no permission and blocks no call: services keep answering exactly as before (it is a data-use choice, not
# an access control). Amazon Bedrock does not use prompts or completions to train models in the first place; the policy
# is the organization-wide statement for the services that would (Rekognition, Comprehend, Transcribe, Lex, Q ...).
# Opting out also deletes the content those services had already stored for improvement; nothing of ours depends on it.
#
# The policy type must be enabled on the root first: AISERVICES_OPT_OUT_POLICY is in enabled_policy_types
# (organization.tf), and the policy depends on the organization so the type is enabled before the policy is created.
# No trusted access is needed for this type (unlike tag policies).
#
# Cost: 0 USD (Organizations policies are free). Checks after the apply: README §7b.
# =============================================================================

locals {
  ai_services_opt_out_document = {
    services = {
      default = {
        opt_out_policy = {
          "@@operators_allowed_for_child_policies" = ["@@none"]
          "@@assign"                               = "optOut"
        }
      }
    }
  }
}

resource "aws_organizations_policy" "ai_opt_out" {
  name        = "aa-ai-services-opt-out"
  description = "Opt every account out of AWS AI services content use for service improvement, no child override (AA-1004)."
  type        = "AISERVICES_OPT_OUT_POLICY"
  content     = jsonencode(local.ai_services_opt_out_document)

  # The policy type exists only once it is enabled on the root (organization.tf enabled_policy_types).
  depends_on = [aws_organizations_organization.this]
}

resource "aws_organizations_policy_attachment" "ai_opt_out_root" {
  policy_id = aws_organizations_policy.ai_opt_out.id
  target_id = local.root_id
}
