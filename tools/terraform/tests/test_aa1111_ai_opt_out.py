"""Static tests of the organization AI services opt-out policy (AA-1004 OC-027, S303; batch AA-1111).

What they hold:
  - organization.tf enables AISERVICES_OPT_OUT_POLICY on the root and keeps the three earlier types (the plan guard
    refuses dropping one), and no new trusted access principal comes with it;
  - ai_opt_out.tf: one policy of that type whose document opts out "default" (every AI service, also future ones) with
    no child override, created after the organization (the type must be enabled first), attached to the root only;
  - the cost-anomaly switch for the per-App monitors stays off (Cost Anomaly Detection does not alert for a bill-source
    organization under the Billing Transfer, README §7b);
  - no account ID, organization ID or e-mail address in the new file.

Offline: reads the .tf files; no Terraform, no AWS. Run from the repo root:
python3 -m pytest -p no:cacheprovider -q tools/terraform/tests/test_aa1111_ai_opt_out.py
"""
from __future__ import annotations

import os
import re

HERE = os.path.dirname(os.path.abspath(__file__))
REPO_ROOT = os.path.abspath(os.path.join(HERE, "..", "..", ".."))
MGMT = os.path.join(REPO_ROOT, "accounts", "management")

ACCOUNT_ID = re.compile(r"(?<![0-9])\d{12}(?![0-9])")
ORG_ID = re.compile(r"\bo-[a-z0-9]{10,32}\b")
EMAIL = re.compile(r"[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}")


def _read(name: str) -> str:
    with open(os.path.join(MGMT, name), encoding="utf-8") as fh:
        return fh.read()


def _code(name: str) -> str:
    """The file without comments (a comment quoting a setting never satisfies a check)."""
    return "\n".join(line.split("#", 1)[0] for line in _read(name).splitlines())


def _block(text: str, header: str) -> str:
    start = text.index(header)
    depth = 0
    for i in range(text.index("{", start), len(text)):
        depth += {"{": 1, "}": -1}.get(text[i], 0)
        if depth == 0:
            return text[start:i + 1]
    raise AssertionError(f"unterminated block {header}")


def test_the_policy_type_is_enabled_on_the_root_next_to_the_others():
    m = re.search(r"enabled_policy_types\s*=\s*\[([^\]]*)\]", _code("organization.tf"))
    assert m, "enabled_policy_types not found"
    types = re.findall(r'"([A-Z_]+)"', m.group(1))
    assert "AISERVICES_OPT_OUT_POLICY" in types
    assert {"SERVICE_CONTROL_POLICY", "RESOURCE_CONTROL_POLICY", "TAG_POLICY"} <= set(types)
    assert len(types) == len(set(types))


def test_no_trusted_access_is_added_for_it():
    m = re.search(r"aws_service_access_principals\s*=\s*distinct\(concat\(\s*\[([^\]]*)\]", _code("organization.tf"))
    assert m, "base list of aws_service_access_principals not found"
    principals = set(re.findall(r'"([a-z0-9.-]+)"', m.group(1)))
    assert principals == {"cloudtrail.amazonaws.com", "account.amazonaws.com", "iam.amazonaws.com",
                          "tagpolicies.tag.amazonaws.com"}


def test_the_document_opts_every_service_out_with_no_child_override():
    code = _code("ai_opt_out.tf")
    doc = _block(code, "ai_services_opt_out_document = {")
    services = _block(doc, "services = {")
    keys = re.findall(r"^\s*([a-z_]+)\s*=\s*\{", services, re.M)
    assert keys == ["services", "default", "opt_out_policy"], "only the default entry: every service, also future ones"
    assert re.search(r'"@@assign"\s*=\s*"optOut"', services)
    assert re.search(r'"@@operators_allowed_for_child_policies"\s*=\s*\["@@none"\]', services)
    assert "optIn" not in code


def test_one_policy_of_the_type_created_after_the_organization_and_attached_to_the_root_only():
    code = _code("ai_opt_out.tf")
    policy = _block(code, 'resource "aws_organizations_policy" "ai_opt_out"')
    assert 'type        = "AISERVICES_OPT_OUT_POLICY"' in policy
    assert "jsonencode(local.ai_services_opt_out_document)" in policy
    assert "depends_on = [aws_organizations_organization.this]" in policy
    attachments = re.findall(r'resource "aws_organizations_policy_attachment" "([a-z_]+)"', code)
    assert attachments == ["ai_opt_out_root"]
    attachment = _block(code, 'resource "aws_organizations_policy_attachment" "ai_opt_out_root"')
    assert "policy_id = aws_organizations_policy.ai_opt_out.id" in attachment
    assert "target_id = local.root_id" in attachment
    assert len(re.findall(r'"AISERVICES_OPT_OUT_POLICY"', _code("ai_opt_out.tf"))) == 1


def test_the_per_app_anomaly_monitors_stay_off_under_the_billing_transfer():
    variables = _code("variables.tf")
    block = _block(variables, 'variable "app_tag_anomaly_monitors_enabled"')
    assert re.search(r"default\s*=\s*false", block)


def test_no_identifier_in_the_new_file():
    text = _read("ai_opt_out.tf")
    assert not ACCOUNT_ID.search(text)
    assert not ORG_ID.search(text)
    assert not EMAIL.search(text)
