"""AA-923 (S330): db/scripts/aa923_retired_tables_archive.py and CIS 590 against a real PostgreSQL.

Skipped unless AA923_TEST_PG_DSN names a throw-away server's superuser DSN (and asyncpg is importable); CI has neither.
Creates the database `aa923_archive_test` (dropped first), the role cis_owner and a NON-superuser login that is its
member (the RDS master's relation to it), the two tables with the live columns (docs/architecture/
db-schema-reference.md, RLS on acp_output_rules with the cis_app policy), and runs the script as that login with a
read-only session through the run-script PII guard, as DB Migrate does.

  AA923_TEST_PG_DSN=postgresql://postgres@127.0.0.1:55590/postgres python3 -m unittest db.tests.test_aa923_retired_tables_archive_pg
"""
import asyncio
import contextlib
import gzip
import io
import json
import os
import sys
import unittest
from pathlib import Path
from urllib.parse import urlsplit, urlunsplit

HERE = Path(__file__).resolve().parent
sys.path[:0] = [str(HERE.parent), str(HERE)]

import run_migration as rm  # noqa: E402
from test_aa923_retired_tables_archive import URL, FakeS3, script  # noqa: E402

DSN = os.environ.get("AA923_TEST_PG_DSN", "")
try:
    import asyncpg
except ImportError:  # CI image of db/tests: standard library + pyyaml only
    asyncpg = None

DB, LOGIN = "aa923_archive_test", "aa923_master_login"
SQL_590 = HERE.parent / "migrations/cis/590_aa923_drop_retired_lesson_tables.sql"
VALUE = "zz row \"value\"\nsecond line é"
SCHEMA = f"""
CREATE SCHEMA retired AUTHORIZATION cis_owner;
CREATE SCHEMA shared AUTHORIZATION cis_owner;
SET ROLE cis_owner;
CREATE TABLE shared.schema_versions (version varchar(20) PRIMARY KEY, applied_at timestamptz NOT NULL, description text);
INSERT INTO shared.schema_versions VALUES ('316', now() - interval '60 days', 'x');
CREATE TABLE retired.pipeline_lessons (
    id serial PRIMARY KEY, batch varchar(100), country varchar(100), stage varchar(30) NOT NULL, field varchar(50),
    pattern text NOT NULL, why_it_matters text, what_to_do text NOT NULL, example_before text, example_after text,
    is_active boolean DEFAULT true, version integer DEFAULT 1, created_at timestamptz DEFAULT now());
CREATE TABLE retired.acp_output_rules (
    rule_id uuid PRIMARY KEY DEFAULT gen_random_uuid(), tenant_id varchar(50), stage smallint,
    rule_type varchar(20) NOT NULL, pattern varchar(500) NOT NULL, action_value text, error_message varchar(500),
    source_type varchar(20) NOT NULL, source_hitl_id uuid, run_count integer, is_active boolean,
    created_at timestamptz DEFAULT now(), confidence_score numeric(5,4));
ALTER TABLE retired.acp_output_rules ENABLE ROW LEVEL SECURITY;
CREATE POLICY acp_output_rules_cis_app_all ON retired.acp_output_rules TO cis_app USING (true) WITH CHECK (true);
INSERT INTO retired.pipeline_lessons (stage, pattern, what_to_do)
SELECT 'audit', $v${VALUE}$v$, 'x' FROM generate_series(1, 10);
INSERT INTO retired.acp_output_rules (tenant_id, rule_type, pattern, source_type, confidence_score)
SELECT CASE WHEN i > 40 THEN '{script.PLATFORM_TENANT_ID}' END, 'block', $v${VALUE}$v$, 'system', 0.9000
  FROM generate_series(1, 47) i;
RESET ROLE;
"""


def _dsn(db, user=None):
    p = urlsplit(DSN)
    netloc = f"{user}@{p.netloc.split('@', 1)[-1]}" if user else p.netloc
    return urlunsplit((p.scheme, netloc, f"/{db}", p.query, p.fragment))


@unittest.skipUnless(DSN and asyncpg is not None, "AA923_TEST_PG_DSN not set or asyncpg missing (local only)")
class RealPostgresTest(unittest.TestCase):
    def setUp(self):
        async def setup():
            admin = await asyncpg.connect(DSN)
            try:
                await admin.execute(f"DROP DATABASE IF EXISTS {DB}")
                for role in (LOGIN, "cis_owner", "cis_app"):
                    await admin.execute(f"DROP ROLE IF EXISTS {role}")
                await admin.execute("CREATE ROLE cis_owner NOLOGIN; CREATE ROLE cis_app NOLOGIN")
                await admin.execute(f"CREATE ROLE {LOGIN} LOGIN NOSUPERUSER IN ROLE cis_owner")
                await admin.execute(f"CREATE DATABASE {DB}")
            finally:
                await admin.close()
            await self._sql(SCHEMA)
        asyncio.run(setup())

    async def _sql(self, sql):
        db = await asyncpg.connect(_dsn(DB))
        try:
            await db.execute(sql)
        finally:
            await db.close()

    def sql(self, sql):
        asyncio.run(self._sql(sql))

    def run_script(self):
        s3, out = FakeS3(), io.StringIO()

        async def go():
            conn = await asyncpg.connect(_dsn(DB, LOGIN), server_settings={"default_transaction_read_only": "on"})
            try:
                # a plausible catalogue of protected columns on a table that is not here: every statement is planned
                protected = {("crm", "traveler"): {f"col{i}" for i in range(rm.PII_MIN_COLUMNS)}}
                guarded = rm.PiiGuardedConnection(conn, protected)
                return await script.run(guarded, URL, lambda: s3)
            finally:
                await conn.close()
        with contextlib.redirect_stdout(out):
            rc = asyncio.run(go())
        return rc, out.getvalue(), s3.puts

    def test_exports_every_row_once_and_590_then_drops_both(self):
        rc, text, puts = self.run_script()
        self.assertEqual(rc, 0, text)
        self.assertIn("SCRIPT verdict ready=true reasons=-", text)
        self.assertNotIn("zz row", text)
        rows = [[json.loads(x) for x in gzip.decompress(p["Body"]).decode().splitlines()] for p in puts]
        self.assertEqual([len(r) for r in rows], [10, 47])
        self.assertTrue(all(r["pattern"] == VALUE for t in rows for r in t))
        self.assertEqual([len(r[0]) for r in rows], [13, 13])                # every column
        self.assertEqual([p["Body"] for p in self.run_script()[2]], [p["Body"] for p in puts])
        self.sql("SET ROLE cis_owner;" + SQL_590.read_text(encoding="utf-8"))
        rc, text, puts = self.run_script()
        self.assertEqual((rc, puts, text.count(" exists=f")), (0, [], 2), text)

    def test_dependents_grants_and_tenant_rows_are_found(self):
        self.sql("""
            CREATE VIEW shared.zz_v AS SELECT id FROM retired.pipeline_lessons;
            CREATE TABLE shared.zz_child (r uuid REFERENCES retired.acp_output_rules (rule_id));
            CREATE FUNCTION shared.zz_body() RETURNS bigint LANGUAGE plpgsql AS
                $f$ BEGIN RETURN (SELECT count(*) FROM shared.pipeline_lessons); END $f$;
            CREATE FUNCTION shared.zz_dep() RETURNS bigint LANGUAGE sql
                BEGIN ATOMIC SELECT count(*) FROM retired.acp_output_rules; END;
            GRANT USAGE ON SEQUENCE retired.pipeline_lessons_id_seq TO cis_app;
            GRANT SELECT (pattern) ON retired.acp_output_rules TO PUBLIC;
            UPDATE retired.acp_output_rules SET tenant_id = 'other' WHERE tenant_id IS NOT NULL;""")
        rc, text, puts = self.run_script()
        self.assertEqual((rc, puts), (0, []))
        for needle in ("pipeline_lessons:view=shared.zz_v", "acp_output_rules:fk_in=shared.zz_child.zz_child_r_fkey",
                       "pipeline_lessons:function=shared.zz_body()", "acp_output_rules:function=shared.zz_dep()",
                       "object=retired.pipeline_lessons_id_seq grantee=cis_app",
                       "object=retired.acp_output_rules.pattern grantee=PUBLIC",
                       "acp_output_rules:non_platform_tenant_rows=7", "ready=false"):
            self.assertIn(needle, text)


if __name__ == "__main__":
    unittest.main()
