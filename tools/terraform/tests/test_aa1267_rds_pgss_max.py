"""AA-1267 (S305): offline guard for the RDS statement-statistics table size.

modules/rds parameter group: pg_stat_statements stays preloaded and pg_stat_statements.max is 20,000, applied
"pending-reboot" (the parameter is static: any other apply method fails the apply). The memory parameters the lane
looked at and left at the RDS defaults (work_mem, shared_buffers, max_connections) are not set in the group, so a later
change to them is a reviewed decision of its own, not a side effect.

Run: python3 -m pytest -q tools/terraform/tests/test_aa1267_rds_pgss_max.py
"""
import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
RDS_MAIN = (ROOT / "modules" / "rds" / "main.tf").read_text(encoding="utf-8")


def _code(text: str) -> str:
    """HCL without # comments."""
    return "\n".join(line.split("#", 1)[0] for line in text.splitlines())


def _parameters(text: str) -> dict[str, dict[str, str]]:
    """name -> {value, apply_method} for every parameter block of the module."""
    out: dict[str, dict[str, str]] = {}
    for body in re.findall(r"parameter\s*\{(.*?)\}", _code(text), flags=re.S):
        fields = dict(re.findall(r'(\w+)\s*=\s*"([^"]*)"', body))
        out[fields["name"]] = fields
    return out


class PgStatStatementsMax(unittest.TestCase):
    def setUp(self):
        self.params = _parameters(RDS_MAIN)

    def test_extension_is_preloaded(self):
        self.assertEqual(self.params["shared_preload_libraries"]["value"], "pg_stat_statements")

    def test_max_is_twenty_thousand_on_reboot(self):
        p = self.params["pg_stat_statements.max"]
        self.assertEqual(p["value"], "20000")
        self.assertEqual(p.get("apply_method"), "pending-reboot")

    def test_memory_parameters_stay_at_rds_defaults(self):
        for name in ("work_mem", "shared_buffers", "max_connections", "maintenance_work_mem"):
            self.assertNotIn(name, self.params, f"{name} is set in the parameter group; see AA-1267 notes")


if __name__ == "__main__":
    unittest.main()
