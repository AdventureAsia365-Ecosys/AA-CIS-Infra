"""AA-1390: the AA-Partner CRM web task knows the two admin hosts its staff console opens (modules/environment/crm_web.tf).

The CIS host is written from the zone name; this keeps it equal to the host the staff edge serves
(accounts/aa365/staff_web_edge.tf), so a rename there cannot leave the CRM menu on a dead address.

Run: python3 -m pytest -q tools/terraform/tests/test_aa1390_crm_web_admin_urls.py
"""
import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
WEB = (ROOT / "modules" / "environment" / "crm_web.tf").read_text(encoding="utf-8")
EDGE = (ROOT / "accounts" / "aa365" / "staff_web_edge.tf").read_text(encoding="utf-8")


def _env(name: str) -> str:
    found = re.findall(rf'\{{ name = "{name}", value = (.+?) \}}', WEB)
    assert len(found) == 1, f"{name}: {found}"
    return found[0]


class CrmWebAdminUrlsTest(unittest.TestCase):
    def test_cis_is_the_host_the_staff_edge_serves(self):
        host = re.search(r'^\s*cis\s*=\s*"([^"]+)"', EDGE, re.M)
        self.assertIsNotNone(host, "staff_web_hosts.cis not found")
        self.assertEqual(_env("STAFF_CIS_ADMIN_URL"), f'"https://{host.group(1)}"')

    def test_booking_is_the_variable_the_crm_api_uses(self):
        self.assertEqual(_env("STAFF_BOOKING_ADMIN_URL"), "var.crm_booking_admin_url")


if __name__ == "__main__":
    unittest.main()
