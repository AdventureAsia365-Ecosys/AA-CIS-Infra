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


if __name__ == "__main__":
    unittest.main()
