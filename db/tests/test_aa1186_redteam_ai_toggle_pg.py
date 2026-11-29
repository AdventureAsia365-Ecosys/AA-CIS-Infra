"""AA-1186 (S298): db/scripts/aa1186_redteam_ai_toggle.py against a real PostgreSQL (the SQL, FORCE RLS and the PII guard).

Skipped unless AA1186_TEST_PG_DSN names a throw-away server's superuser DSN (and asyncpg is importable): the CI job of
db/tests has neither, so this file runs locally only. It creates the database `aa1186_toggle_test` (dropped first), the
three tables the script touches with the column names, owner, FORCE RLS policy and defaults of
docs/architecture/db-schema-reference.md (Verified 2026-11-28, CRM crm-090; trimmed to the columns that matter, the
`pii:contact` comment on tenant_settings.data_request_contact kept), the role `crm_owner` (NOLOGIN, owner) and a
NON-superuser login that is a member of crm_owner (the RDS master's relation to it, roles/003), seeds the synthetic seed
agency plus a real and a pilot agency, and runs the script as that login through the run-script PII guard
(run_migration.PiiGuardedConnection), exactly as DB Migrate does.

  AA1186_TEST_PG_DSN=postgresql://postgres@127.0.0.1:55486/postgres python3 -m unittest db.tests.test_aa1186_redteam_ai_toggle_pg
"""
import asyncio
import contextlib
import importlib.util
import io
import os
import sys
import unittest
from pathlib import Path
from urllib.parse import urlsplit, urlunsplit

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent))

import run_migration as rm  # noqa: E402

ROOT = HERE.parent.parent
DSN = os.environ.get("AA1186_TEST_PG_DSN", "")
try:
    import asyncpg
except ImportError:  # CI image of db/tests: standard library + pyyaml only
    asyncpg = None

_spec = importlib.util.spec_from_file_location("aa1186_redteam_ai_toggle", ROOT / "db/scripts/aa1186_redteam_ai_toggle.py")
script = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(script)

DB = "aa1186_toggle_test"
LOGIN = "aa1186_master_login"
SEED = "c3b8585f-9728-50c7-90d8-6f71e2591c89"   # harbour-lights
REAL = "11111111-1111-4111-8111-111111111111"
PILOT = "22222222-2222-4222-8222-222222222222"

SCHEMA = """
CREATE SCHEMA crm AUTHORIZATION crm_owner;
SET ROLE crm_owner;
CREATE TABLE crm.tenant (
    tenant_id uuid PRIMARY KEY, status text NOT NULL CHECK (status IN ('active', 'locked', 'offboarding', 'offboarded')),
    is_synthetic boolean NOT NULL DEFAULT false, is_pilot boolean NOT NULL DEFAULT false,
    display_name text NOT NULL, deleted_at timestamptz);
CREATE UNIQUE INDEX tenant_one_pilot_uq ON crm.tenant (is_pilot) WHERE is_pilot;
CREATE TABLE crm.tenant_settings (
    tenant_id uuid PRIMARY KEY DEFAULT NULLIF(current_setting('app.tenant_id', true), '')::uuid
        REFERENCES crm.tenant (tenant_id),
    ai_enabled boolean NOT NULL DEFAULT false,
    ai_budget_usd numeric(10,2) NOT NULL DEFAULT 5 CHECK (ai_budget_usd >= 0 AND ai_budget_usd <= 10000),
    updated_at timestamptz NOT NULL DEFAULT now(), deleted_at timestamptz, data_request_contact text);
COMMENT ON COLUMN crm.tenant_settings.data_request_contact IS 'pii:contact — the agency data-request contact';
CREATE TABLE crm.audit_event (
    event_id uuid NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
    tenant_id uuid NOT NULL DEFAULT NULLIF(current_setting('app.tenant_id', true), '')::uuid
        REFERENCES crm.tenant (tenant_id),
    at timestamptz NOT NULL DEFAULT clock_timestamp(),
    actor_kind text NOT NULL CHECK (actor_kind IN ('user', 'traveler', 'ai_agent', 'aa_ops', 'aa_staff', 'support',
                                                   'breakglass', 'system')),
    actor_ref text NOT NULL CHECK (actor_ref ~ '^[A-Za-z0-9:_-]{1,80}$'),
    action text NOT NULL CHECK (action ~ '^[a-z][a-z0-9_]{0,39}$'),
    outcome text NOT NULL CHECK (outcome IN ('allowed', 'denied')),
    object_kind text NOT NULL CHECK (object_kind ~ '^[a-z][a-z0-9_]{0,39}$'),
    object_id text CHECK (object_id IS NULL OR object_id ~ '^[A-Za-z0-9:_-]{1,80}$'),
    fields text[] NOT NULL DEFAULT '{}',
    reason text CHECK (reason IS NULL OR reason ~ '^[a-z][a-z0-9_]{0,63}$'),
    request_id text CHECK (request_id IS NULL OR request_id ~ '^[A-Za-z0-9._:-]{1,128}$'),
    created_by text NOT NULL DEFAULT COALESCE(NULLIF(current_setting('app.actor', true), ''), current_user::text),
    object_ids text[] NOT NULL DEFAULT '{}');
DO $$
DECLARE t text;
BEGIN
    FOREACH t IN ARRAY ARRAY['tenant', 'tenant_settings', 'audit_event'] LOOP
        EXECUTE format('ALTER TABLE crm.%I ENABLE ROW LEVEL SECURITY', t);
        EXECUTE format('ALTER TABLE crm.%I FORCE ROW LEVEL SECURITY', t);
        EXECUTE format('CREATE POLICY tenant_isolation ON crm.%I TO crm_owner USING (tenant_id = '
                       '(NULLIF(current_setting(''app.tenant_id'', true), ''''))::uuid) WITH CHECK (tenant_id = '
                       '(NULLIF(current_setting(''app.tenant_id'', true), ''''))::uuid)', t);
    END LOOP;
END $$;
RESET ROLE;
"""


def _dsn(db: str, user: str = None) -> str:
    parts = urlsplit(DSN)
    netloc = parts.netloc
    if user:
        netloc = f"{user}@{netloc.split('@', 1)[-1]}"
    return urlunsplit((parts.scheme, netloc, f"/{db}", parts.query, parts.fragment))


@unittest.skipUnless(DSN and asyncpg is not None, "AA1186_TEST_PG_DSN not set or asyncpg missing (local only)")
class RealPostgresTest(unittest.TestCase):
    def setUp(self):
        saved = rm.PII_MIN_COLUMNS
        self.addCleanup(setattr, rm, "PII_MIN_COLUMNS", saved)   # never weaken later guard tests in this process
        rm.PII_MIN_COLUMNS = 0          # a handful of tagged columns here, not the real catalogue

        async def setup():
            admin = await asyncpg.connect(DSN)
            try:
                await admin.execute(f"DROP DATABASE IF EXISTS {DB}")
                for role in (LOGIN, "crm_owner"):
                    await admin.execute(f"DROP ROLE IF EXISTS {role}")
                await admin.execute("CREATE ROLE crm_owner NOLOGIN")
                await admin.execute(f"CREATE ROLE {LOGIN} LOGIN NOSUPERUSER IN ROLE crm_owner")
                await admin.execute(f"CREATE DATABASE {DB}")
            finally:
                await admin.close()
            db = await asyncpg.connect(_dsn(DB))
            try:
                await db.execute(SCHEMA)
                # seed as superuser (RLS does not apply to it)
                await db.execute(
                    "INSERT INTO crm.tenant (tenant_id, status, is_synthetic, is_pilot, display_name) VALUES "
                    f"('{SEED}', 'active', true, false, 'Harbour Lights Travel Co.'), "
                    f"('{REAL}', 'active', false, false, 'Real Agency'), "
                    f"('{PILOT}', 'active', false, true, 'Pilot Agency')")
                await db.execute(
                    "INSERT INTO crm.tenant_settings (tenant_id, data_request_contact) VALUES "
                    f"('{SEED}', 'privacy@harbour.example'), ('{REAL}', NULL), ('{PILOT}', NULL)")
            finally:
                await db.close()

        asyncio.run(setup())

    def _run(self, action):
        async def go():
            conn = await asyncpg.connect(_dsn(DB, LOGIN))
            try:
                protected = await rm.load_pii_columns(conn)
                buf = io.StringIO()
                with contextlib.redirect_stdout(buf):
                    code = await script.run(rm.PiiGuardedConnection(conn, protected), action)
                return code, buf.getvalue()
            finally:
                await conn.close()

        return asyncio.run(go())

    def _fetch(self, sql):
        async def go():
            conn = await asyncpg.connect(_dsn(DB))
            try:
                return [dict(r) for r in await conn.fetch(sql)]
            finally:
                await conn.close()

        return asyncio.run(go())

    def enabled(self):
        return {str(r["tenant_id"]): r["ai_enabled"]
                for r in self._fetch("SELECT tenant_id, ai_enabled FROM crm.tenant_settings")}

    def audit(self):
        return self._fetch("SELECT tenant_id::text AS tenant_id, actor_kind, actor_ref, action, object_kind, object_id,"
                           " fields, reason, request_id, created_by FROM crm.audit_event ORDER BY at")

    def test_on_idempotent_off(self):
        code, text = self._run("on")
        self.assertEqual(code, 0, text)
        self.assertEqual(self.enabled(), {SEED: True, REAL: False, PILOT: False})
        self.assertIn('SCRIPT summary {"ai_enabled": true, "changed": true, "tenant_id": "%s", "writes": 2}' % SEED,
                      text)
        self.assertNotIn("Harbour Lights", text)
        self.assertNotIn("privacy@", text)
        (event,) = self.audit()
        self.assertEqual(event, {"tenant_id": SEED, "actor_kind": "aa_ops", "actor_ref": "script:db-migrate-aa1186",
                                 "action": "update", "object_kind": "tenant_settings", "object_id": SEED,
                                 "fields": ["ai_enabled"], "reason": "redteam_ai_on",
                                 "request_id": "db-migrate-aa1186", "created_by": "script:db-migrate-aa1186"})

        code, text = self._run("on")
        self.assertEqual(code, 0, text)
        self.assertIn('"writes": 0', text)
        self.assertEqual(len(self.audit()), 1)

        code, text = self._run("off")
        self.assertEqual(code, 0, text)
        self.assertEqual(self.enabled(), {SEED: False, REAL: False, PILOT: False})
        self.assertEqual([e["reason"] for e in self.audit()], ["redteam_ai_on", "redteam_ai_off"])

    def test_refuses_a_seed_row_that_is_not_synthetic(self):
        async def unmark():
            conn = await asyncpg.connect(_dsn(DB))
            try:
                await conn.execute(f"UPDATE crm.tenant SET is_synthetic = false WHERE tenant_id = '{SEED}'")
            finally:
                await conn.close()

        asyncio.run(unmark())
        with self.assertRaises(RuntimeError) as err:
            self._run("on")
        self.assertIn("is_synthetic", str(err.exception))
        self.assertEqual(self.enabled(), {SEED: False, REAL: False, PILOT: False})
        self.assertEqual(self.audit(), [])

    def test_refuses_without_crm_owner_membership(self):
        async def revoke():
            conn = await asyncpg.connect(DSN)
            try:
                await conn.execute(f"REVOKE crm_owner FROM {LOGIN}")
            finally:
                await conn.close()

        asyncio.run(revoke())
        with self.assertRaises(RuntimeError) as err:
            self._run("on")
        self.assertIn("may not switch", str(err.exception))
        self.assertEqual(self.enabled()[SEED], False)


if __name__ == "__main__":
    unittest.main()
