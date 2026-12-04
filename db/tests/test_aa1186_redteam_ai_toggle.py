"""AA-1186 (S298): db/scripts/aa1186_redteam_ai_toggle.py (the CRM AI switch of the synthetic red-team agency) against an
in-memory stand-in of crm.tenant / crm.tenant_settings / crm.audit_event.

The stand-in answers the script's SQL by its exact text (a changed statement fails the test) and honours the
transaction (a raise rolls every change back). Covered: the shape check (a write script, ACTION "on" or "off"), the
seed id derivation, on / off / idempotence, the one-row update guard, every refusal, and that no name is printed.
Run: python3 -m unittest discover -s db/tests -v
"""
import asyncio
import copy
import importlib.util
import io
import json
import sys
import unittest
import uuid
from contextlib import asynccontextmanager, redirect_stdout
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent))

import run_migration as rm  # noqa: E402

ROOT = HERE.parent.parent
PATH = "db/scripts/aa1186_redteam_ai_toggle.py"
# AA-Partner app.seed.catalogue AGENCIES["harbour-lights"].tenant_id (UUIDv5 of the key, pinned).
HARBOUR_LIGHTS = "c3b8585f-9728-50c7-90d8-6f71e2591c89"
NAME = "Harbour Lights Travel Co."


def load():
    spec = importlib.util.spec_from_file_location("aa1186_redteam_ai_toggle", ROOT / PATH)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


script = load()


class FakeDB:
    def __init__(self, *, member=True, tenant=None, settings=None, update_status=None):
        self.member = member
        self.tenants = {HARBOUR_LIGHTS: {"is_synthetic": True, "is_pilot": False, "deleted_at": None,
                                         "status": "active", "display_name": NAME, **(tenant or {})}}
        self.settings = {HARBOUR_LIGHTS: {"ai_enabled": False, "deleted_at": None, "ai_budget_usd": 5,
                                          **(settings or {})}}
        self.audit = []
        self.config = {}
        self.role = None
        self.update_status = update_status
        self.writes = 0
        self.in_tx = False

    def state(self):
        return json.dumps([self.tenants, self.settings, self.audit], sort_keys=True, default=str)

    @asynccontextmanager
    async def transaction(self):
        snap = copy.deepcopy((self.tenants, self.settings, self.audit))
        self.in_tx = True
        try:
            yield
        except BaseException:
            self.tenants, self.settings, self.audit = snap
            raise
        finally:
            self.in_tx, self.role, self.config = False, None, {}

    def _visible(self, table, tid):
        """crm FORCE RLS: only as crm_owner and only the app.tenant_id rows."""
        if self.role != "crm_owner" or self.config.get("app.tenant_id") != tid:
            return []
        row = table.get(tid)
        return [row] if row is not None else []

    async def fetchval(self, sql, *args):
        if sql == script.MEMBER_SQL:
            assert args == ("crm_owner",)
            return self.member
        if sql in (script.TENANT_SQL, script.ACTOR_SQL):
            assert self.in_tx
            self.config["app.tenant_id" if sql == script.TENANT_SQL else "app.actor"] = args[0]
            return args[0]
        raise AssertionError(f"unexpected fetchval: {sql}")

    async def fetch(self, sql, *args):
        if sql == script.AGENCY_SQL:
            return [{"is_synthetic": r["is_synthetic"], "is_pilot": r["is_pilot"], "live": r["deleted_at"] is None,
                     "status": r["status"]} for r in self._visible(self.tenants, args[0])]
        if sql == script.SETTINGS_SQL:
            assert self.in_tx
            return [{"ai_enabled": r["ai_enabled"], "live": r["deleted_at"] is None,
                     "budget_positive": r["ai_budget_usd"] > 0} for r in self._visible(self.settings, args[0])]
        raise AssertionError(f"unexpected fetch: {sql}")

    async def execute(self, sql, *args):
        if sql == "SET LOCAL lock_timeout = '5s'":
            return "SET"
        if sql == "SET LOCAL ROLE crm_owner":
            assert self.in_tx
            self.role = "crm_owner"
            return "SET"
        self.writes += 1
        if sql == script.UPDATE_SQL:
            tid, target, current = args
            hit = [r for r in self._visible(self.settings, tid) if r["ai_enabled"] == current and r["deleted_at"] is None]
            for r in hit:
                r["ai_enabled"] = target
            return self.update_status or f"UPDATE {len(hit)}"
        if sql == script.AUDIT_SQL:
            tid, actor, object_id, reason, request_id = args
            assert self.role == "crm_owner" and self.config["app.tenant_id"] == tid
            self.audit.append({"tenant_id": tid, "actor": actor, "object_id": object_id, "reason": reason,
                               "request_id": request_id, "app_actor": self.config.get("app.actor")})
            return "INSERT 0 1"
        raise AssertionError(f"unexpected execute: {sql}")


def run(db, action="on"):
    buf = io.StringIO()
    with redirect_stdout(buf):
        result = asyncio.run(script.run(db, action))
    return result, buf.getvalue()


def lines(text, label):
    return [json.loads(line.split(" ", 2)[2]) for line in text.splitlines() if line.startswith(f"SCRIPT {label} ")]


class Shape(unittest.TestCase):
    def test_merged_as_a_write_script_with_action_on(self):
        source = (ROOT / PATH).read_text()
        self.assertEqual(rm.script_errors(source, PATH), [])
        self.assertFalse(rm.script_is_read_only(source))
        self.assertIn(script.ACTION, ("on", "off"))   # "on" for a run, a one-line PR flips it to "off" after
        self.assertEqual(sum(1 for line in source.splitlines() if line.startswith("ACTION = ")), 1)

    def test_seed_id_and_owner_role(self):
        self.assertEqual(str(script.agency_id(script.AGENCY_KEY)), HARBOUR_LIGHTS)
        self.assertEqual(script.AGENCY_KEY, "harbour-lights")
        owners = (ROOT / "db/owners.yaml").read_text()
        crm_entry = owners[owners.index("\n  crm:\n"):]
        first_owner_role = crm_entry[crm_entry.index("owner_role:"):].split("\n", 1)[0]
        self.assertEqual(first_owner_role.split("#", 1)[0].strip(), f"owner_role: {script.WRITE_ROLE}")

    def test_sql_scope(self):
        self.assertIn("WHERE tenant_id = $1::uuid AND ai_enabled = $3 AND deleted_at IS NULL", script.UPDATE_SQL)
        self.assertNotIn("display_name", script.AGENCY_SQL)
        for sql in (script.AGENCY_SQL, script.SETTINGS_SQL):
            self.assertNotIn("*", sql)
            self.assertNotIn("data_request_contact", sql)   # the one pii: column of crm.tenant_settings


class Toggle(unittest.TestCase):
    def test_on_then_idempotent_then_off(self):
        db = FakeDB()
        result, text = run(db, "on")
        self.assertEqual(result, 0)
        self.assertIs(db.settings[HARBOUR_LIGHTS]["ai_enabled"], True)
        self.assertEqual(lines(text, "summary")[-1],
                         {"tenant_id": HARBOUR_LIGHTS, "ai_enabled": True, "changed": True, "writes": 2})
        self.assertEqual(lines(text, "before")[-1]["ai_enabled"], False)
        self.assertEqual(lines(text, "after")[-1]["ai_enabled"], True)
        self.assertEqual(db.audit, [{"tenant_id": HARBOUR_LIGHTS, "actor": "script:db-migrate-aa1186",
                                     "object_id": HARBOUR_LIGHTS, "reason": "redteam_ai_on",
                                     "request_id": "db-migrate-aa1186", "app_actor": "script:db-migrate-aa1186"}])
        self.assertNotIn(NAME, text)

        writes = db.writes
        _, again = run(db, "on")
        self.assertEqual(db.writes, writes)
        self.assertEqual(lines(again, "summary")[-1]["writes"], 0)
        self.assertEqual(len(db.audit), 1)

        _, off = run(db, "off")
        self.assertIs(db.settings[HARBOUR_LIGHTS]["ai_enabled"], False)
        self.assertEqual(lines(off, "summary")[-1]["changed"], True)
        self.assertEqual(db.audit[-1]["reason"], "redteam_ai_off")
        self.assertEqual(db.settings[HARBOUR_LIGHTS]["ai_budget_usd"], 5)   # nothing else changes

    def test_main_uses_the_module_action(self):
        db = FakeDB()
        buf = io.StringIO()
        with redirect_stdout(buf):
            self.assertEqual(asyncio.run(script.main(db)), 0)
        self.assertIs(db.settings[HARBOUR_LIGHTS]["ai_enabled"], script.ACTION == "on")

    def refused(self, db, needle, action="on"):
        before = db.state()
        with self.assertRaises(RuntimeError) as err:
            run(db, action)
        self.assertIn(needle, str(err.exception))
        self.assertEqual(db.state(), before)

    def test_refusals(self):
        cases = [
            (dict(member=False), "may not switch"),
            (dict(tenant={"is_synthetic": False}), "is_synthetic"),
            (dict(tenant={"is_pilot": True}), "pilot"),
            (dict(tenant={"deleted_at": "2026-11-01"}), "trashed"),
            (dict(tenant={"status": "locked"}), "not 'active'"),
            (dict(settings={"deleted_at": "2026-11-01"}), "settings row is trashed"),
            (dict(update_status="UPDATE 0"), "expected UPDATE 1"),
            (dict(update_status="UPDATE 2"), "expected UPDATE 1"),
        ]
        for kwargs, needle in cases:
            with self.subTest(**{k: str(v) for k, v in kwargs.items()}):
                self.refused(FakeDB(**kwargs), needle)

    def test_missing_rows_refuse(self):
        db = FakeDB()
        db.tenants.clear()
        self.refused(db, "exactly one crm.tenant row")
        db = FakeDB()
        db.settings.clear()
        self.refused(db, "never inserts one")

    def test_bad_action_refuses_before_any_statement(self):
        db = FakeDB()
        with self.assertRaises(RuntimeError):
            run(db, "maybe")
        self.assertEqual(db.writes, 0)

    def test_other_agencies_are_never_touched(self):
        db = FakeDB()
        other = str(uuid.uuid4())
        db.settings[other] = {"ai_enabled": False, "deleted_at": None, "ai_budget_usd": 5}
        run(db, "on")
        self.assertIs(db.settings[other]["ai_enabled"], False)


if __name__ == "__main__":
    unittest.main()
