"""Static tests of the organization RCP and tag policy (AA-1004, S300).

What they hold:
  - organization.tf enables SERVICE_CONTROL_POLICY, RESOURCE_CONTROL_POLICY and TAG_POLICY, and declares the
    trusted access that enabling TAG_POLICY turns on (tagpolicies.tag.amazonaws.com).
  - rcp.tf: the TLS RCP is attached to the OUs Transitional and NonProd only (never the root), lists the nine
    services of AA-1278 (the five RCPs launched with + ecr, logs, sns, cognito-idp), and its template is a single Deny
    on aws:SecureTransport = false. The org-identity RCP of AA-1278 has its own test (test_aa1278_rcp_identity.py).
  - tag_policy.tf: report only (no enforced_for anywhere), generated from tools/terraform/tag_policy.json (every
    mandatory key is in it), attached to the organization root.
  - no account ID, organization ID or e-mail address in the new files.

Offline: reads the .tf and template files; no Terraform, no AWS. Run from the repo root:
python3 -m pytest -p no:cacheprovider -q tools/terraform/tests/test_aa1004_rcp_tag_policy.py
"""
from __future__ import annotations

import json
import os
import re

HERE = os.path.dirname(os.path.abspath(__file__))
REPO_ROOT = os.path.abspath(os.path.join(HERE, "..", "..", ".."))
MGMT = os.path.join(REPO_ROOT, "accounts", "management")
TAG_STANDARD = os.path.join(REPO_ROOT, "tools", "terraform", "tag_policy.json")

ACCOUNT_ID = re.compile(r"(?<![0-9])\d{12}(?![0-9])")
ORG_ID = re.compile(r"\bo-[a-z0-9]{10,32}\b")
EMAIL = re.compile(r"[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}")


def _read(*parts: str) -> str:
    with open(os.path.join(*parts), encoding="utf-8") as fh:
        return fh.read()


def _strip_comments(text: str) -> str:
    return "\n".join(line.split("#", 1)[0] for line in text.splitlines())


def _locals_map(text: str, name: str) -> str:
    start = text.index(f"{name} = {{")
    depth = 0
    for i in range(text.index("{", start), len(text)):
        depth += {"{": 1, "}": -1}.get(text[i], 0)
        if depth == 0:
            return text[start:i + 1]
    raise AssertionError(f"unterminated map {name}")


def test_policy_types_enabled():
    org = _strip_comments(_read(MGMT, "organization.tf"))
    m = re.search(r"enabled_policy_types\s*=\s*\[([^\]]*)\]", org)
    assert m, "enabled_policy_types not found"
    types = set(re.findall(r'"([A-Z_]+)"', m.group(1)))
    # AISERVICES_OPT_OUT_POLICY since S303 (OC-027, tools/terraform/tests/test_aa1111_ai_opt_out.py).
    assert types == {"SERVICE_CONTROL_POLICY", "RESOURCE_CONTROL_POLICY", "TAG_POLICY", "AISERVICES_OPT_OUT_POLICY"}


def test_tag_policy_trusted_access_declared():
    # Enabling TAG_POLICY turns on trusted access for tag policies by itself; without it in the declared list the
    # next plan would switch it off (aws_service_access_principals replaces the whole list), and the plan guard
    # would refuse every later apply of this root.
    org = _strip_comments(_read(MGMT, "organization.tf"))
    m = re.search(r"aws_service_access_principals\s*=\s*distinct\(concat\(\s*\[([^\]]*)\]", org)
    assert m, "base list of aws_service_access_principals not found"
    assert '"tagpolicies.tag.amazonaws.com"' in m.group(1)


def test_rcp_attached_to_transitional_and_nonprod_only():
    rcp = _strip_comments(_read(MGMT, "rcp.tf"))
    ou_map = _locals_map(rcp, "rcp_ou_policies")
    ous = set(re.findall(r"^\s*([a-z]+)\s*=", ou_map, re.M)) - {"rcp_ou_policies"}
    assert ous == {"transitional", "nonprod"}
    for ou in ("transitional", "nonprod"):
        m = re.search(rf"^\s*{ou}\s*=\s*\[([^\]]*)\]", ou_map, re.M)
        assert m and '"aa-rcp-enforce-tls"' in m.group(1), ou
    assert "root_id" not in rcp, "no RCP is attached to the organization root"
    assert 'type        = "RESOURCE_CONTROL_POLICY"' in rcp


def test_rcp_services_and_template():
    rcp = _strip_comments(_read(MGMT, "rcp.tf"))
    services = re.search(r"actions\s*=\s*jsonencode\(\[([^\]]*)\]\)", rcp)
    assert services, "action list not found"
    assert set(re.findall(r'"([a-z0-9-]+):\*"', services.group(1))) == {
        "s3", "sts", "kms", "secretsmanager", "sqs", "ecr", "logs", "sns", "cognito-idp",
    }

    doc = json.loads(_read(MGMT, "policies", "rcp-enforce-tls.json.tftpl").replace("${actions}", '["s3:*"]'))
    assert len(doc["Statement"]) == 1
    st = doc["Statement"][0]
    assert st["Effect"] == "Deny" and st["Principal"] == "*" and st["Resource"] == "*"
    # AA-1278: "Bool", not "BoolIfExists": the same plain-HTTP requests match, and a request without the key (a
    # service-internal path of the newer services) is not denied.
    assert st["Condition"] == {"Bool": {"aws:SecureTransport": "false"}}


def test_tag_policy_report_only_from_the_standard_at_root():
    tp = _read(MGMT, "tag_policy.tf")
    code = _strip_comments(tp)
    assert "enforced_for" not in code, "the tag policy is report only"
    assert "tools/terraform/tag_policy.json" in code
    assert 'type        = "TAG_POLICY"' in code
    assert "target_id = local.root_id" in code

    standard = json.loads(_read(TAG_STANDARD))
    assert set(standard["mandatory"]) == {
        "Environment", "Project", "App", "Component", "Owner", "ManagedBy", "CostCenter", "DataClassification",
    }
    for rule in standard["mandatory"].values():
        assert rule["values"], "every mandatory key has a closed value list"
        assert all("*" not in v for v in rule["values"])


def test_no_ids_or_emails_in_new_files():
    for parts in (("rcp.tf",), ("tag_policy.tf",), ("policies", "rcp-enforce-tls.json.tftpl")):
        text = _read(MGMT, *parts)
        assert not ACCOUNT_ID.search(text), parts
        assert not ORG_ID.search(text), parts
        assert not EMAIL.search(text), parts
