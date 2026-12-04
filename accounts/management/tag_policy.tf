# =============================================================================
# AA-1004 (S300) — the organization tag policy, REPORT ONLY.
#
# One tag policy, aa-tag-policy-core, generated from tools/terraform/tag_policy.json (the machine copy of the root
# tagging standard, FIN-03; the same file the Terraform tag guard reads), so the standard has one source:
#   - every mandatory key (Environment, Project, App, Component, Owner, ManagedBy, CostCenter, DataClassification)
#     with its key spelling and its closed list of allowed values;
#   - the optional keys with the spelling, plus allowed values where the standard closes the set (Severity,
#     Mutable) or a prefix the policy syntax can express (Issue = AA-*). An optional key added to the standard later
#     gets its spelling only until tag_policy_optional_values below maps it.
#
# No enforced_for anywhere: the policy blocks nothing. It only makes non-compliant resources show in the tag
# compliance views (README "Resource control and tag policies"). The Terraform tag guard stays the gate that refuses
# an untagged or mis-tagged resource in a plan.
#
# Attached to the organization root, so it covers every account, the management account included (unlike SCPs and
# RCPs, tag policies apply there too) and whatever OU the nonprod account sits in. Report only, so the root attachment
# cannot break anything. Limit: 10,000 characters per tag policy (this one: about 1.3k minified).
# =============================================================================

locals {
  tag_standard = jsondecode(file("${path.module}/../../tools/terraform/tag_policy.json"))

  # Optional keys of the standard are written as regular expressions there; a tag policy takes a list of values with
  # at most a trailing "*". This map is the translation; an unmapped optional key gets its spelling only.
  tag_policy_optional_values = {
    Issue    = ["AA-*"]
    Severity = ["page", "ticket"]
    Mutable  = ["true", "false"]
  }

  tag_policy_document = {
    tags = merge(
      {
        for key, rule in local.tag_standard.mandatory : key => {
          tag_key   = { "@@assign" = key }
          tag_value = { "@@assign" = rule.values }
        }
      },
      {
        for key, rule in local.tag_standard.optional : key => merge(
          { tag_key = { "@@assign" = key } },
          contains(keys(local.tag_policy_optional_values), key) ? {
            tag_value = { "@@assign" = local.tag_policy_optional_values[key] }
          } : {},
        )
      },
    )
  }
}

resource "aws_organizations_policy" "tag" {
  name        = "aa-tag-policy-core"
  description = "Tag key spelling and allowed values of the tagging standard; report only, nothing enforced (AA-1004)."
  type        = "TAG_POLICY"
  content     = jsonencode(local.tag_policy_document)

  # Tag policies exist only once the policy type is enabled on the root (organization.tf).
  depends_on = [aws_organizations_organization.this]
}

resource "aws_organizations_policy_attachment" "tag_root" {
  policy_id = aws_organizations_policy.tag.id
  target_id = local.root_id
}
