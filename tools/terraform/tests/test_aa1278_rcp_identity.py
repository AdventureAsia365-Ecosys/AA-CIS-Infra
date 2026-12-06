"""Static tests of the org-identity RCP (AA-1278, S306).

What they hold (the exemptions of the S300 inventory, so a later edit cannot quietly cut CI, sign-in or log delivery):
  - STS in the identity statements is exactly sts:AssumeRole + sts:SetContext: never AssumeRoleWithWebIdentity
    (GitHub Actions OIDC), AssumeRoleWithSAML (Identity Center), TagSession or SetSourceIdentity.
  - Cognito user pools, Sign-In, SNS, Logs, ECR and the other newer services are not in the identity policy.
  - Both identity statements keep BoolIfExists aws:PrincipalIsAWSService = false; the confused-deputy statement is
    SourceOrgID + Null SourceAccount = false + Bool PrincipalIsAWSService = true.
  - The ELB log-delivery account is exempt on the S3 statement only, read from data.aws_elb_service_account for
    us-west-1; no other account is exempt.
  - The org ID comes from the organization resource; no account ID, org ID or e-mail in the files.
  - The identity RCP is attached to NonProd only (never the root, never Transitional), and the minified policy stays
    under the 5,120-character limit.
  - The README §7c CloudTrail watch pages through every event (no --max-results) and also runs in us-east-1.

Offline: reads the .tf and template files; no Terraform, no AWS. Run from the repo root:
python3 -m pytest -p no:cacheprovider -q tools/terraform/tests/test_aa1278_rcp_identity.py
"""
from __future__ import annotations

import json
import os
import re

HERE = os.path.dirname(os.path.abspath(__file__))
REPO_ROOT = os.path.abspath(os.path.join(HERE, "..", "..", ".."))
MGMT = os.path.join(REPO_ROOT, "accounts", "management")
TEMPLATE = os.path.join(MGMT, "policies", "rcp-org-identity.json.tftpl")

ACCOUNT_ID = re.compile(r"(?<![0-9])\d{12}(?![0-9])")
ORG_ID = re.compile(r"\bo-[a-z0-9]{10,32}\b")
EMAIL = re.compile(r"[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}")

# Invented placeholders of the real lengths, for rendering and the size check.
FAKE_ORG = "o-abcdefghij"
FAKE_ELB = "000000000000"

NEVER_IN_IDENTITY = {
    "sts:AssumeRoleWithWebIdentity", "sts:AssumeRoleWithSAML", "sts:TagSession", "sts:SetSourceIdentity", "sts:*",
}
SERVICES_KEPT_OUT = {"cognito-idp", "cognito-identity", "signin", "sns", "logs", "ecr", "events", "cloudwatch", "wafv2"}


def _read(path: str) -> str:
    with open(path, encoding="utf-8") as fh:
        return fh.read()


def _strip_comments(text: str) -> str:
    return "\n".join(line.split("#", 1)[0] for line in text.splitlines())


def _identity_block() -> str:
    rcp = _strip_comments(_read(os.path.join(MGMT, "rcp.tf")))
    start = rcp.index('"aa-rcp-org-identity" = {')
    depth = 0
    for i in range(rcp.index("{", start), len(rcp)):
        depth += {"{": 1, "}": -1}.get(rcp[i], 0)
        if depth == 0:
            return rcp[start:i + 1]
    raise AssertionError("unterminated aa-rcp-org-identity block")


def _template_args() -> dict[str, str]:
    block = _identity_block()
    args = dict(re.findall(r"^\s*([a-z0-9_]+)\s*=\s*jsonencode\((.+)\)\s*$", block, re.M))
    assert set(args) == {"org_id", "s3_actions", "s3_exempt_accounts", "identity_actions", "deputy_actions"}, args
    return args


def _render() -> dict:
    args = _template_args()
    values = {}
    for key, expr in args.items():
        if key == "org_id":
            assert expr == "aws_organizations_organization.this.id"
            values[key] = json.dumps(FAKE_ORG)
        elif key == "s3_exempt_accounts":
            assert expr == "[data.aws_elb_service_account.log_delivery_usw1.id]"
            values[key] = json.dumps([FAKE_ELB])
        else:
            values[key] = json.dumps(json.loads(expr))
    text = _read(TEMPLATE)
    for key, value in values.items():
        text = text.replace("${" + key + "}", value)
    assert "${" not in text, "unrendered template slot"
    return json.loads(text)


def _statements() -> dict[str, dict]:
    doc = _render()
    return {st["Sid"]: st for st in doc["Statement"]}


def _actions(st: dict) -> list[str]:
    a = st["Action"]
    return [a] if isinstance(a, str) else list(a)


def test_three_deny_statements():
    sts = _statements()
    assert set(sts) == {"EnforceOrgIdentitiesS3", "EnforceOrgIdentities", "EnforceConfusedDeputyProtection"}
    for st in sts.values():
        assert st["Effect"] == "Deny" and st["Principal"] == "*" and st["Resource"] == "*"


def test_sts_only_assume_role_and_set_context():
    sts = _statements()
    identity = _actions(sts["EnforceOrgIdentities"]) + _actions(sts["EnforceOrgIdentitiesS3"])
    assert sorted(a for a in identity if a.startswith("sts:")) == ["sts:AssumeRole", "sts:SetContext"]
    assert not NEVER_IN_IDENTITY & set(identity)


def test_identity_services_and_kept_out():
    sts = _statements()
    assert _actions(sts["EnforceOrgIdentitiesS3"]) == ["s3:*"]
    assert set(_actions(sts["EnforceOrgIdentities"])) == {
        "sqs:*", "kms:*", "secretsmanager:*", "sts:AssumeRole", "sts:SetContext",
    }
    for st in sts.values():
        prefixes = {a.split(":", 1)[0] for a in _actions(st)}
        assert not prefixes & SERVICES_KEPT_OUT, (st["Sid"], prefixes & SERVICES_KEPT_OUT)
        assert prefixes <= {"s3", "sqs", "kms", "secretsmanager", "sts"}
        assert "*" not in _actions(st)


def test_identity_conditions():
    sts = _statements()
    s3 = sts["EnforceOrgIdentitiesS3"]["Condition"]
    assert s3 == {
        "StringNotEqualsIfExists": {"aws:PrincipalOrgID": FAKE_ORG, "aws:PrincipalAccount": [FAKE_ELB]},
        "BoolIfExists": {"aws:PrincipalIsAWSService": "false"},
    }
    other = sts["EnforceOrgIdentities"]["Condition"]
    assert other == {
        "StringNotEqualsIfExists": {"aws:PrincipalOrgID": FAKE_ORG},
        "BoolIfExists": {"aws:PrincipalIsAWSService": "false"},
    }, "only the S3 statement exempts the ELB log-delivery account"


def test_confused_deputy_statement():
    st = _statements()["EnforceConfusedDeputyProtection"]
    assert set(_actions(st)) == {"s3:*", "sqs:*", "kms:*", "secretsmanager:*", "sts:*"}
    assert st["Condition"] == {
        "StringNotEqualsIfExists": {"aws:SourceOrgID": FAKE_ORG},
        "Null": {"aws:SourceAccount": "false"},
        "Bool": {"aws:PrincipalIsAWSService": "true"},
    }


def test_elb_account_from_the_provider_for_us_west_1():
    rcp = _strip_comments(_read(os.path.join(MGMT, "rcp.tf")))
    m = re.search(r'data "aws_elb_service_account" "log_delivery_usw1" \{([^}]*)\}', rcp)
    assert m, "data.aws_elb_service_account.log_delivery_usw1 not found"
    assert re.search(r'region\s*=\s*"us-west-1"', m.group(1))


def test_attached_to_nonprod_only():
    rcp = _strip_comments(_read(os.path.join(MGMT, "rcp.tf")))
    start = rcp.index("rcp_ou_policies = {")
    ou_map = rcp[start:rcp.index("}", start) + 1]
    carriers = [ou for ou, pols in re.findall(r"^\s*([a-z]+)\s*=\s*\[([^\]]*)\]", ou_map, re.M)
                if '"aa-rcp-org-identity"' in pols]
    assert carriers == ["nonprod"]
    assert "root_id" not in rcp


def test_minified_size_under_limit():
    minified = json.dumps(_render(), separators=(",", ":"))
    assert len(minified) < 5120
    # Head room for a later exemption or two.
    assert len(minified) < 2500, len(minified)


def test_no_ids_or_emails():
    for path in (os.path.join(MGMT, "rcp.tf"), TEMPLATE):
        text = _read(path)
        assert not ACCOUNT_ID.search(text), path
        assert not ORG_ID.search(text), path
        assert not EMAIL.search(text), path


def test_runbook_cloudtrail_watch_pages_and_covers_global_sts():
    """§7c check 3 must see every denial since the apply: no hand-set --max-results (it turns off CLI paging, so the
    filter sees one page only) and a us-east-1 run too (global-endpoint STS calls are logged there)."""
    readme = _read(os.path.join(MGMT, "README.md"))
    section = readme[readme.index("## 7c."):readme.index("## 8.")]
    lookups = [line for line in section.splitlines() if "aws cloudtrail lookup-events" in line]
    assert lookups, "§7c lost its CloudTrail watch"
    for line in lookups:
        assert "--max-results" not in line, line
        assert "resource control policy" in line, line
    assert "--region us-east-1" in section
