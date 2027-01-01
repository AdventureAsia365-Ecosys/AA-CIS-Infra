"""AA-1496 (S330): db/scripts/aa1496_slow_read_plans.py against a real PostgreSQL (roles, FORCE RLS, the PII guard).

Skipped unless AA1496_TEST_PG_DSN names a throw-away server's superuser DSN (and asyncpg is importable): the CI job of
db/tests has neither, so this file runs locally only. It creates the database `aa1496_plans_test` (dropped first), the
tables the two statements read (docs/architecture/db-schema-reference.md, trimmed to the columns that matter), a simple
stand-in for catalog.v_tour, and a NON-superuser login that may SET ROLE to booking and crm_app, then runs main() in a
read-only session through the run-script PII guard, as DB Migrate does. Start the server with
`-c shared_preload_libraries=pg_stat_statements`.

  AA1496_TEST_PG_DSN=postgresql://postgres@127.0.0.1:55496/postgres python3 -m unittest db.tests.test_aa1496_slow_read_plans_pg
"""
import asyncio
import contextlib
import importlib.util
import io
import os
import re
import sys
import unittest
from pathlib import Path
from urllib.parse import urlsplit, urlunsplit

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent))

import run_migration as rm  # noqa: E402

ROOT = HERE.parent.parent
DSN = os.environ.get("AA1496_TEST_PG_DSN", "")
try:
    import asyncpg
except ImportError:  # CI image of db/tests: standard library + pyyaml only
    asyncpg = None

_spec = importlib.util.spec_from_file_location("aa1496_slow_read_plans", ROOT / "db/scripts/aa1496_slow_read_plans.py")
script = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(script)

DB = "aa1496_plans_test"
LOGIN = "aa1496_master_login"
ROLES = ("booking", "crm_app")
# Live trips per agency (the last digit of its id): 1 = 400, 2 = 60, 3 = 10 (and one in the trash), 4 = none,
# 5 = locked with 900, 6 = 700 and no CIS tenant.

SCHEMA = """
CREATE EXTENSION pg_stat_statements;
CREATE SCHEMA booking; CREATE SCHEMA catalog; CREATE SCHEMA shared; CREATE SCHEMA crm;
CREATE TABLE shared.tenants (tenant_id uuid PRIMARY KEY);
CREATE TABLE booking.trip_plans (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), source_system text NOT NULL,
    source_id text NOT NULL, sellable boolean NOT NULL, UNIQUE (source_system, source_id));
CREATE TABLE booking.trip_plan_prices (trip_plan_id uuid NOT NULL, channel text NOT NULL, season text,
    peak boolean NOT NULL DEFAULT false, valid_from date NOT NULL, valid_to date NOT NULL, pax_min smallint NOT NULL,
    pax_max smallint, currency character(3) NOT NULL, rrp_amount numeric(12,2), computed boolean NOT NULL DEFAULT true,
    overridden boolean NOT NULL DEFAULT false);
CREATE INDEX trip_plan_prices_plan_idx ON booking.trip_plan_prices (trip_plan_id, channel, currency, valid_from);
CREATE TABLE booking.trip_plan_components (trip_plan_id uuid NOT NULL);
CREATE TABLE catalog.tour (source_id text PRIMARY KEY, title text, country text, duration_days int);
CREATE VIEW catalog.v_tour WITH (security_barrier = true) AS
    SELECT 'cis'::text AS source_system, t.source_id, t.title, t.country, t.duration_days FROM catalog.tour t;
INSERT INTO booking.trip_plans (source_system, source_id, sellable)
    SELECT 'cis', 'invented-tour-' || i, i <= 50 FROM generate_series(1, 120) i;
INSERT INTO catalog.tour SELECT source_id, 'Invented Lantern Walk', 'Nowhere', 5 FROM booking.trip_plans;
INSERT INTO booking.trip_plan_prices (trip_plan_id, channel, valid_from, valid_to, pax_min, pax_max, currency, rrp_amount)
    SELECT p.id, 'b2b', current_date - 10, current_date + 100, n, n, 'USD', 100
      FROM booking.trip_plans p, generate_series(1, 4) n WHERE p.sellable;

CREATE TABLE crm.tenant (tenant_id uuid PRIMARY KEY, status text NOT NULL, display_name text, deleted_at timestamptz);
CREATE TABLE crm.tenant_settings (tenant_id uuid PRIMARY KEY, timezone text NOT NULL, deleted_at timestamptz);
CREATE TABLE crm.member (member_id uuid PRIMARY KEY DEFAULT gen_random_uuid(), tenant_id uuid NOT NULL,
    role text NOT NULL, status text NOT NULL, created_at timestamptz NOT NULL DEFAULT now(), deleted_at timestamptz);
CREATE TABLE crm.trip (trip_id uuid PRIMARY KEY DEFAULT gen_random_uuid(), tenant_id uuid NOT NULL, title text,
    stage text NOT NULL, owner_member_id uuid, lead_source text, budget_band text, created_at timestamptz NOT NULL,
    deleted_at timestamptz);
COMMENT ON COLUMN crm.trip.title IS 'pii:travel';
CREATE TABLE crm.trip_stage_history (history_id uuid PRIMARY KEY DEFAULT gen_random_uuid(), tenant_id uuid NOT NULL,
    trip_id uuid NOT NULL, to_stage text NOT NULL, at timestamptz NOT NULL DEFAULT now(), undo_of uuid);
CREATE INDEX trip_stage_history_trip_idx ON crm.trip_stage_history (trip_id, at);
-- crm-007: the agency registry, filled by a trigger, read by crm_app through a SECURITY DEFINER function
CREATE TABLE crm.audit_export_tenant (tenant_id uuid PRIMARY KEY);
ALTER TABLE crm.audit_export_tenant ENABLE ROW LEVEL SECURITY;
CREATE FUNCTION crm.audit_register_tenant() RETURNS trigger LANGUAGE plpgsql SET search_path = pg_catalog AS $$
BEGIN
    INSERT INTO crm.audit_export_tenant VALUES (NEW.tenant_id) ON CONFLICT (tenant_id) DO NOTHING;
    RETURN NULL;
END $$;
CREATE TRIGGER tenant_audit_register AFTER INSERT ON crm.tenant
    FOR EACH ROW EXECUTE FUNCTION crm.audit_register_tenant();
CREATE FUNCTION crm.audit_export_agencies() RETURNS TABLE (tenant_id uuid) LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path = pg_catalog AS $$ SELECT x.tenant_id FROM crm.audit_export_tenant x ORDER BY x.tenant_id $$;
REVOKE ALL ON FUNCTION crm.audit_export_agencies() FROM PUBLIC;
INSERT INTO shared.tenants SELECT ('00000000-0000-4000-8000-00000000000' || i)::uuid FROM generate_series(1, 5) i;
INSERT INTO crm.tenant SELECT tenant_id, CASE WHEN tenant_id::text LIKE '%5' THEN 'locked' ELSE 'active' END,
    'Invented Agency' FROM shared.tenants;
INSERT INTO crm.tenant VALUES ('00000000-0000-4000-8000-000000000006', 'active', 'Invented Agency');
INSERT INTO crm.tenant_settings SELECT tenant_id, 'Asia/Ho_Chi_Minh' FROM crm.tenant;
INSERT INTO crm.member (tenant_id, role, status) SELECT tenant_id, 'owner', 'active' FROM crm.tenant;
INSERT INTO crm.trip (tenant_id, title, stage, created_at)
    SELECT ('00000000-0000-4000-8000-00000000000' || x.t)::uuid, 'Invented Trip', 'proposal', now() - interval '1 hour' * i
      FROM (VALUES (1, 400), (2, 60), (3, 10), (5, 900), (6, 700)) x(t, n), generate_series(1, x.n) i;
INSERT INTO crm.trip (tenant_id, title, stage, created_at, deleted_at)
    VALUES ('00000000-0000-4000-8000-000000000003', 'Invented Trip', 'inquiry', now(), now());
INSERT INTO crm.trip_stage_history (tenant_id, trip_id, to_stage)
    SELECT t.tenant_id, t.trip_id, s FROM crm.trip t, unnest(ARRAY['inquiry', 'qualifying', 'booked']) s;
INSERT INTO crm.trip_stage_history (tenant_id, trip_id, to_stage, undo_of)
    SELECT h.tenant_id, h.trip_id, 'qualifying', h.history_id FROM crm.trip_stage_history h
     WHERE h.to_stage = 'booked' AND h.tenant_id::text LIKE '%6';
DO $$
DECLARE t text;
BEGIN
    FOREACH t IN ARRAY ARRAY['tenant', 'tenant_settings', 'member', 'trip', 'trip_stage_history'] LOOP
        EXECUTE format('ALTER TABLE crm.%I ENABLE ROW LEVEL SECURITY', t);
        EXECUTE format('ALTER TABLE crm.%I FORCE ROW LEVEL SECURITY', t);
        EXECUTE format('CREATE POLICY tenant_isolation ON crm.%I TO crm_app USING (tenant_id = '
                       '(NULLIF(current_setting(''app.tenant_id'', true), ''''))::uuid)', t);
    END LOOP;
END $$;
GRANT USAGE ON SCHEMA booking, catalog TO booking;
GRANT SELECT ON ALL TABLES IN SCHEMA booking TO booking;
GRANT SELECT ON catalog.v_tour TO booking;
GRANT USAGE ON SCHEMA crm TO crm_app;
GRANT SELECT ON ALL TABLES IN SCHEMA crm TO crm_app;
REVOKE ALL ON crm.audit_export_tenant FROM crm_app;
GRANT EXECUTE ON FUNCTION crm.audit_export_agencies() TO crm_app;
GRANT USAGE ON SCHEMA shared, booking, catalog, crm TO aa1496_master_login;
GRANT SELECT ON shared.tenants TO aa1496_master_login;
ANALYZE;
"""


def _dsn(db, user=None):
    parts = urlsplit(DSN)
    netloc = parts.netloc
    if user:
        netloc = f"{user}@{netloc.split('@', 1)[-1]}"
    return urlunsplit((parts.scheme, netloc, f"/{db}", parts.query, parts.fragment))


@unittest.skipUnless(DSN and asyncpg is not None, "AA1496_TEST_PG_DSN not set or asyncpg missing (local only)")
class RealPostgresTest(unittest.TestCase):
    def setUp(self):
        self.addCleanup(setattr, rm, "PII_MIN_COLUMNS", rm.PII_MIN_COLUMNS)
        rm.PII_MIN_COLUMNS = 1  # one tagged column here, not the real catalogue

        async def setup():
            admin = await asyncpg.connect(DSN)
            try:
                await admin.execute(f"DROP DATABASE IF EXISTS {DB}")
                for role in (LOGIN, *ROLES):
                    await admin.execute(f"DROP ROLE IF EXISTS {role}")
                    await admin.execute(f"CREATE ROLE {role} LOGIN NOSUPERUSER")
                await admin.execute(f"GRANT booking, crm_app, pg_read_all_stats TO {LOGIN}")
                await admin.execute(f"CREATE DATABASE {DB}")
            finally:
                await admin.close()
            db = await asyncpg.connect(_dsn(DB))
            try:
                await db.execute(SCHEMA)
            finally:
                await db.close()

        asyncio.run(setup())

    def _run(self):
        async def go():
            conn = await asyncpg.connect(_dsn(DB, LOGIN), server_settings={"default_transaction_read_only": "on"})
            try:
                protected = await rm.load_pii_columns(conn)
                buf = io.StringIO()
                with contextlib.redirect_stdout(buf):
                    code = await script.main(rm.PiiGuardedConnection(conn, protected))
                left = await conn.fetchval("SELECT count(*) FROM pg_prepared_statements WHERE name LIKE 'aa1496%'")
                return code, buf.getvalue(), left
            finally:
                await conn.close()

        return asyncio.run(go())

    def test_measures_both_statements_as_their_roles(self):
        code, text, left = self._run()
        if os.environ.get("AA1496_SHOW"):
            sys.stderr.write(text)
        self.assertEqual((code, left), (0, 0), text)
        self.assertNotRegex(text, r"SCRIPT (error|refuse|truncated|skip)|=error:| error=")
        self.assertIn("SCRIPT rows stmt=a plans=120 sellable_plans=50 priced_sellable_plans=50 price_rows=200 "
                      "b2b_price_rows=200 b2b_price_rows_in_force=200 component_rows=0 result_rows=200 result_tours=50",
                      text)
        # the locked agency is left out, the median is the lower middle of the agencies with a trip (10, 60, 400, 700);
        # `top` is the agency that shared.tenants does not know
        self.assertIn("registered_agencies=6 active_agencies=5 agencies_with_trips=4 trips_of_active_agencies=1170 "
                      "trips_scanned=2071 trips_est=2071", text)
        self.assertIn("SCRIPT rows stmt=b agency=top trips=700 trips_with_trash=700 history_rows=2800 undo_rows=700", text)
        self.assertIn("SCRIPT rows stmt=b agency=median trips=60 trips_with_trash=60 history_rows=180 undo_rows=0", text)
        timings = re.findall(r"SCRIPT timing stmt=(\S+) set=(\S+) mode=(\S+) rows=(\d+) ", text)
        modes = {m[0] for m in script.MODES}
        for stmt, arg_set in [("a", "all"), ("a", "one_tour"), ("b", "top_30d"), ("b", "top_365d"),
                              ("b", "median_30d"), ("b", "median_365d")]:
            self.assertEqual({m for s, a, m, _ in timings if (s, a) == (stmt, arg_set)}, modes)
        self.assertEqual({r for s, a, _, r in timings if (s, a) == ("a", "one_tour")}, {"4"})
        self.assertEqual({r for s, a, _, r in timings if (s, a) == ("b_undo_list", "top")}, {"700"})
        # every timed run was found in pg_stat_statements under the role that ran it
        self.assertEqual(set(re.findall(r"stat_calls=(\S+)", text)), {str(script.REPEATS)})
        self.assertIn("name=tours ", text)
        self.assertIn("name=reached ", text)
        self.assertIn("SCRIPT table name=catalog.tour ", text)  # a table found in a plan, under the view
        for secret in ("Invented", "invented-tour", "00000000-0000", "Nowhere", "Ho_Chi_Minh"):
            self.assertNotIn(secret, text)
        self.assertTrue(all(line.startswith("SCRIPT ") for line in text.splitlines()))

        _, again, _ = self._run()  # the statements are in pg_stat_statements now: today's text is recognised
        self.assertRegex(again, r"SCRIPT pgss stmt=a variant=1 role=booking calls=\d+")
        self.assertRegex(again, r"SCRIPT pgss_current stmt=a variant=\d")
        self.assertRegex(again, r"SCRIPT pgss_current stmt=b variant=\d")


if __name__ == "__main__":
    unittest.main()
