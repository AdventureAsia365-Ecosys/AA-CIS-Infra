"""S304 (AA-1004): every accounts/aa365 resource fits the organization region SCP (SCP 3).

The nonprod account sits in the NonProd OU since 04/12/2026, where SCP 3 denies every call outside
accounts/management var.allowed_regions. A resource that accounts/aa365 manages in another region makes every
plan and apply of that root fail (AccessDenied on refresh). The only exception is EventBridge in
var.events_extra_regions (the us-east-2 root sign-in forwarder, S274). This test reads the provider aliases and
fails when a resource lands outside those rules.
"""

import json
import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
AA365 = ROOT / "accounts" / "aa365"
MGMT = ROOT / "accounts" / "management"


def _list_default(text: str, var: str) -> list:
    m = re.search(r'variable "%s"\s*\{.*?default\s*=\s*(\[[^\]]*\])' % re.escape(var), text, re.S)
    if not m:
        raise AssertionError(f"no list default for {var}")
    return json.loads(m.group(1))


def _alias_regions() -> dict:
    text = (AA365 / "versions.tf").read_text(encoding="utf-8")
    out = {}
    for block in re.findall(r'provider "aws" \{(.*?)\n\}', text, re.S):
        alias = re.search(r'alias\s*=\s*"([^"]+)"', block)
        region = re.search(r'region\s*=\s*"([^"]+)"', block)
        if alias:
            if not region:
                raise AssertionError(f"provider alias {alias.group(1)} has no literal region: this test cannot check it")
            out[alias.group(1)] = region.group(1)
    return out


def _aliased_resources():
    """(type, name, alias) for every resource or module block that sets provider(s) to an aliased aws provider."""
    out = []
    for path in sorted(AA365.glob("*.tf")):
        text = path.read_text(encoding="utf-8")
        for m in re.finditer(r'^(resource|data|module) "([^"]+)"(?: "([^"]+)")? \{(.*?)^\}', text, re.S | re.M):
            kind, a, b, body = m.groups()
            rtype = {"resource": a, "data": f"data.{a}", "module": f"module.{a}"}[kind]
            refs = re.findall(r'provider\s*=\s*[^\n]+|providers\s*=\s*\{[^}]*\}', body)
            for alias in re.findall(r'aws\.([a-z0-9_]+)', " ".join(refs)):
                out.append((rtype, b or a, alias, path.name))
    return out


class ScpRegionFitTest(unittest.TestCase):
    def setUp(self):
        mvars = (MGMT / "variables.tf").read_text(encoding="utf-8")
        self.allowed = _list_default(mvars, "allowed_regions")
        self.events_extra = _list_default(mvars, "events_extra_regions")
        self.aliases = _alias_regions()

    def test_aliases_parsed(self):
        self.assertEqual(self.aliases.get("us_east_2"), "us-east-2")
        self.assertIn("us-west-1", self.allowed)

    def test_every_aliased_resource_fits_scp3(self):
        bad = []
        for rtype, name, alias, fname in _aliased_resources():
            region = self.aliases.get(alias)
            if region is None or region in self.allowed:
                continue
            if region in self.events_extra and rtype.startswith("aws_cloudwatch_event_"):
                continue
            bad.append(f"{fname}: {rtype}.{name} in {region}")
        self.assertEqual(bad, [], "outside SCP 3: add the region to accounts/management, or move the resource")

    def test_events_exception_is_wired(self):
        scp = (MGMT / "scp.tf").read_text(encoding="utf-8")
        tpl = (MGMT / "policies" / "scp-region-allowlist.json.tftpl").read_text(encoding="utf-8")
        self.assertIn("concat(var.allowed_regions, var.events_extra_regions)", scp)
        self.assertIn('"aws:RequestedRegion": ${events_regions}', tpl)
        self.assertIn('"aws:RequestedRegion": ${events_extra_regions}', tpl)  # rule + target actions only there
        self.assertIn('"events:*",', tpl)  # out of the main statement, so only the events statement decides
        self.assertEqual(self.events_extra, ["us-east-2"])


    def test_only_the_bedrock_statement_decides_bedrock(self):
        """S306 (AA-1280): a "us." cross-Region inference request is authorized again in the region it is routed to
        (us-east-2 among them). Any statement other than the Bedrock one that denied bedrock:* in a region refused every
        acc2 chat model through its us. profile from 05/12 (statement 3, events exception). Render the policy and
        check that every other Deny leaves bedrock:* out."""
        tpl = (MGMT / "policies" / "scp-region-allowlist.json.tftpl").read_text(encoding="utf-8")
        events_regions = list(dict.fromkeys(self.allowed + self.events_extra))
        rendered = (
            tpl.replace("${allowed_regions}", json.dumps(self.allowed))
            .replace("${events_regions}", json.dumps(events_regions))
            .replace("${events_extra_regions}", json.dumps(self.events_extra))
        )
        policy = json.loads(rendered)
        bedrock_sid = "DenyBedrockOutsideRegionsExceptInferenceProfiles"
        sids = [st["Sid"] for st in policy["Statement"]]
        self.assertIn(bedrock_sid, sids)
        for st in policy["Statement"]:
            if st["Effect"] != "Deny" or st["Sid"] == bedrock_sid:
                continue
            if "NotAction" in st:
                self.assertIn("bedrock:*", st["NotAction"], f"{st['Sid']} denies Bedrock: leave it to {bedrock_sid}")
            else:
                actions = st["Action"] if isinstance(st["Action"], list) else [st["Action"]]
                self.assertFalse(
                    any(a == "*" or a.startswith("bedrock:") for a in actions),
                    f"{st['Sid']} denies Bedrock: leave it to {bedrock_sid}",
                )
        bedrock = next(st for st in policy["Statement"] if st["Sid"] == bedrock_sid)
        self.assertEqual(bedrock["Condition"]["Null"], {"bedrock:InferenceProfileArn": "true"})


if __name__ == "__main__":
    unittest.main()
