"""AA-1496 (S330): db/scripts/aa1496_slow_read_plans.py (read-only plans of the tariff matrix and the reports cohort)."""

import asyncio
import contextlib
import importlib.util
import io
import json
import os
import subprocess
import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
PATH = "db/scripts/aa1496_slow_read_plans.py"
_spec = importlib.util.spec_from_file_location("aa1496_slow_read_plans", ROOT / PATH)
mod = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(mod)

BOOKING_DIR = os.environ.get("AA1496_BOOKING_DIR", "")
PARTNER_DIR = os.environ.get("AA1496_PARTNER_DIR", "")


def _module_strings(path):
    """The module-level string constants of a file whose imports are not installed here (f-strings rendered)."""
    lines = Path(path).read_text().splitlines()
    source = "\n".join(line for line in lines if not line.startswith(("from app", "import asyncpg")))
    names = {"RECEIVABLE": ("sent",)}
    exec(compile(source, str(path), "exec"), names)  # noqa: S102 -- a reviewed file of our own repo
    return names


class ShapeTest(unittest.TestCase):
    def test_runner_shape_check_accepts_it(self):
        out = subprocess.run([sys.executable, "db/run_migration.py", "--inspect-script", PATH], cwd=ROOT,
                             capture_output=True, text=True)
        self.assertEqual(out.returncode, 0, out.stdout + out.stderr)
        self.assertEqual(json.loads(out.stdout.strip().splitlines()[-1])["errors"], [])

    def test_read_only(self):
        self.assertIs(mod.READ_ONLY, True)


class SqlTest(unittest.TestCase):
    @unittest.skipUnless(PARTNER_DIR, "AA1496_PARTNER_DIR (an AA-Partner checkout) not set")
    def test_cohort_is_the_apps_statement(self):
        app = _module_strings(Path(PARTNER_DIR) / "api/app/reports/queries.py")
        self.assertEqual(mod.COHORT_SQL, app["COHORT_SQL"])
        self.assertEqual(mod.FORWARD_STAGES, app["FORWARD_STAGES"])

    @unittest.skipUnless(BOOKING_DIR, "AA1496_BOOKING_DIR (an AA-Booking checkout) not set")
    def test_rows_is_the_apps_statement(self):
        text = (Path(BOOKING_DIR) / "backend/app/b2b/tariff_rows.py").read_text()
        self.assertIn(f'ROWS_SQL = """{mod.ROWS_SQL}"""', text)
        self.assertIn(f"MAX_ROWS = {mod.ROWS_LIMIT - 1} ", (Path(BOOKING_DIR) / "backend/app/b2b/tariff.py").read_text())

    def test_controls_are_parts_of_the_statements(self):
        self.assertTrue(mod.ROWS_SQL.startswith(mod.A_PLANS_SQL.rsplit(")\n", 1)[0]))
        self.assertTrue(mod.ROWS_SQL.startswith(mod.A_PLANS_TOURS_SQL.rsplit(")\n", 1)[0]))
        self.assertNotIn("catalog.v_tour", mod.A_PLANS_SQL)
        self.assertIn("catalog.v_tour", mod.A_PLANS_TOURS_SQL)
        self.assertEqual(mod.COHORT_SQL.count(mod.UNDO_LINE), 1)
        self.assertNotIn("undo_of", mod.B_WITHOUT_UNDO_SQL)
        self.assertEqual(len(mod.B_WITHOUT_UNDO_SQL), len(mod.COHORT_SQL) - len(mod.UNDO_LINE))

    def test_modes_cover_both_plans_with_and_without_jit(self):
        self.assertEqual({(p, j) for _, p, j in mod.MODES},
                         {("force_custom_plan", None), ("force_generic_plan", None),
                          ("force_custom_plan", "off"), ("force_generic_plan", "off")})

    def test_literals(self):
        self.assertEqual(mod._lit(None), "NULL")
        self.assertEqual(mod._lit(3001), "3001")
        self.assertEqual(mod._lit(mod.dt.date(2027, 1, 1)), "'2027-01-01'")
        self.assertEqual(mod._lit("a'; DROP TABLE t; --"), "'a''; DROP TABLE t; --'")
        self.assertEqual(mod._lit(("x", "y")), "ARRAY['x', 'y']")
        with self.assertRaises(ValueError):
            mod._lit("a\\'")


class ExplainSummaryTest(unittest.TestCase):
    DOC = [{"Plan": {
        "Node Type": "Sort", "Actual Total Time": 10.0, "Actual Loops": 1, "Actual Rows": 3, "Plan Rows": 1,
        "Plans": [
            {"Node Type": "Nested Loop", "Subplan Name": "CTE tours", "Actual Total Time": 8.0, "Actual Loops": 1,
             "Actual Rows": 4, "Plans": [
                 {"Node Type": "Index Scan", "Relation Name": "raw_tours", "Schema": "silver_aa_internal",
                  "Index Name": "raw_idx", "Actual Total Time": 1.5, "Actual Loops": 4, "Actual Rows": 1,
                  "Filter": "(source_id = 'secret-tour')"}]},
            {"Node Type": "CTE Scan", "CTE Name": "tours", "Alias": "t", "Actual Total Time": 8.5, "Actual Loops": 1,
             "Actual Rows": 4}]},
        "Planning Time": 1.25, "Execution Time": 10.5, "Query Identifier": -7,
        "JIT": {"Functions": 9, "Timing": {"Total": 55.5}}}]

    def test_cte_time_is_counted_once(self):
        s = mod.explain_summary(self.DOC)
        self.assertEqual((s["exec_ms"], s["plan_ms"], s["jit_ms"], s["jit_functions"], s["query_id"]),
                         (10.5, 1.2, 55.5, 9, -7))
        self.assertEqual(s["ctes"], {"tours": {"ms": 8.0, "rows": 4, "loops": 1}})
        self.assertEqual([(n["node"], n["self_ms"]) for n in s["nodes"]],
                         [("Index_Scan", 6.0), ("Nested_Loop", 2.0), ("Sort", 1.5), ("CTE_Scan", 0.5)])
        self.assertEqual(s["tables"], {("silver_aa_internal", "raw_tours")})
        self.assertNotIn("secret-tour", str(s))


class Denied(Exception):
    sqlstate = "42501"


class RefusedConn:
    """A master that may SET ROLE to nothing, and a server without pg_stat_statements."""

    @contextlib.asynccontextmanager
    async def transaction(self):
        yield

    async def execute(self, sql, *args):
        raise Denied("permission denied: Invented Agency")

    async def fetch(self, sql, *args):
        raise Denied("permission denied: Invented Agency")

    async def fetchval(self, sql, *args):
        return "on"

    async def fetchrow(self, sql, *args):
        return None


class RefuseTest(unittest.TestCase):
    def test_refuses_each_role_and_returns_zero(self):
        buf = io.StringIO()
        with contextlib.redirect_stdout(buf):
            self.assertEqual(asyncio.run(mod.main(RefusedConn())), 0)
        text = buf.getvalue()
        for role in ("booking", "crm_app"):
            self.assertIn(f"SCRIPT refuse what=set_role role={role} error=Denied:42501", text)
        self.assertNotIn("SCRIPT timing", text)
        self.assertNotIn("Invented Agency", text)
        self.assertTrue(all(line.startswith("SCRIPT ") for line in text.splitlines()))


if __name__ == "__main__":
    unittest.main()
