"""AA-923 (S330): db/scripts/aa923_retired_tables_archive.py (DRY RUN + S3 export before CIS 590). No database, no AWS:
a fake connection and a fake S3 client. The SQL itself runs in test_aa923_retired_tables_archive_pg.py (local only).
Run: python3 -m unittest discover -s db/tests -v
"""
import asyncio
import base64
import contextlib
import datetime as dt
import gzip
import hashlib
import importlib.util
import io
import json
import re
import sys
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent))

import run_migration as rm  # noqa: E402

ROOT = HERE.parent.parent
PATH = "db/scripts/aa923_retired_tables_archive.py"
_spec = importlib.util.spec_from_file_location("aa923_retired_tables_archive", ROOT / PATH)
script = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(script)

BUCKET = "aa-cis-bronze-test"
URL = f"https://{BUCKET}.s3.us-west-1.amazonaws.com/db-migrate/1/payload?X-Amz-Signature=zzsecret"
ROW_TEXT = "zz row value"


def _lines(name, n):
    col = script.TABLES[name]["id"]
    return [json.dumps({col: i, "pattern": ROW_TEXT}) for i in range(1, n + 1)]


class FakeConn:
    def __init__(self, *, rows=None, age=60, registered=True, foreign=0, missing=(), deps=(), grants=(), short=False):
        self.rows = {n: s["rows"] for n, s in script.TABLES.items()} | (rows or {})
        self.age, self.registered, self.foreign, self.missing = age, registered, foreign, missing
        self.deps, self.grants, self.short = deps, grants, short
        self.executed, self.tx = [], None

    @contextlib.asynccontextmanager
    async def _tx(self):
        yield

    def transaction(self, **kw):
        self.tx = kw
        return self._tx()

    async def execute(self, sql):
        self.executed.append(sql)

    async def fetchval(self, sql, *args):
        name = args[0].removeprefix("retired.")
        return None if name in self.missing else list(script.TABLES).index(name) + 1

    async def fetchrow(self, sql, *args):
        if sql == script.QUARANTINE_SQL:
            at = dt.datetime(2026, 11, 2, tzinfo=dt.timezone.utc)
            return {"applied_at": at, "age_days": self.age} if self.registered else None
        name = next(n for n, s in script.TABLES.items() if s["summary"] == sql)
        ids = ",".join(str(i) for i in range(1, self.rows[name] + 1))
        return {"rows": self.rows[name], "ids_md5": hashlib.md5(ids.encode()).hexdigest(),
                "foreign_rows": self.foreign if name == "acp_output_rules" else None}

    async def fetch(self, sql, *args):
        if sql == script.DEPENDENTS_SQL:
            return [{"kind": k, "name": n} for k, n in self.deps] if args[0] == 1 else []
        if sql == script.GRANTS_SQL:
            return [{"object": "retired.pipeline_lessons", "grantee": g} for g in self.grants] if args[0] == 1 else []
        name = next(n for n, s in script.TABLES.items() if s["export"] == sql)
        return [{"line": x} for x in _lines(name, self.rows[name] - (1 if self.short else 0))]


class FakeS3:
    def __init__(self, error=None):
        self.puts, self.error = [], error

    def put_object(self, **kw):
        if self.error:
            raise self.error
        self.puts.append(kw)


def _run(conn, s3=None, url=URL):
    s3 = s3 or FakeS3()
    out = io.StringIO()
    with contextlib.redirect_stdout(out):
        rc = asyncio.run(script.run(conn, url, lambda: s3))
    return rc, out.getvalue().splitlines(), s3


class Shape(unittest.TestCase):
    def test_runner_accepts_the_script_as_read_only(self):
        source = (ROOT / PATH).read_text(encoding="utf-8")
        self.assertEqual(rm.script_errors(source, PATH), [])
        self.assertTrue(rm.script_is_read_only(source))

    def test_tables_and_counts_match_migration_590(self):
        sql = (ROOT / "db/migrations/cis/590_aa923_drop_retired_lesson_tables.sql").read_text(encoding="utf-8")
        guard = {n: int(r) for n, r in re.findall(r'"name": "(\w+)", "rows": (\d+)', sql)}
        self.assertEqual(guard, {n: s["rows"] for n, s in script.TABLES.items()})
        self.assertEqual(re.findall(r"^DROP TABLE IF EXISTS retired\.(\w+);$", sql, re.M), list(script.TABLES))

    def test_the_key_prefix_is_the_one_the_task_role_may_write(self):
        tf = (ROOT / "accounts/aa365/db_migrator.tf").read_text(encoding="utf-8")
        self.assertIn('"${module.s3.bronze_bucket_arn}/db-schema-dump/*"', tf)
        self.assertTrue(script.KEY_PREFIX.startswith("db-schema-dump/"))


class Ready(unittest.TestCase):
    def test_exports_both_tables_with_a_checksum_and_prints_no_value(self):
        conn = FakeConn()
        rc, lines, s3 = _run(conn)
        self.assertEqual(rc, 0)
        self.assertIn("SCRIPT verdict ready=true reasons=-", lines)
        self.assertEqual(lines[-1], "SCRIPT export done objects=2")
        self.assertEqual(conn.tx, {"isolation": "repeatable_read", "readonly": True})
        self.assertEqual(conn.executed, ["SET LOCAL ROLE cis_owner", "SET LOCAL row_security = off"])
        self.assertEqual([p["Key"] for p in s3.puts],
                         [f"db-schema-dump/retired-archive/{n}.jsonl.gz" for n in script.TABLES])
        for name, put in zip(script.TABLES, s3.puts):
            digest = hashlib.sha256(put["Body"])
            self.assertEqual(put["Bucket"], BUCKET)
            self.assertEqual(put["ChecksumSHA256"], base64.b64encode(digest.digest()).decode())
            self.assertEqual(gzip.decompress(put["Body"]).decode().splitlines(), _lines(name, conn.rows[name]))
            self.assertIn(f"SCRIPT export table=retired.{name} key={put['Key']} rows={conn.rows[name]} "
                          f"bytes={len(put['Body'])} sha256={digest.hexdigest()}", lines)
        text = "\n".join(lines)
        for hidden in (ROW_TEXT, BUCKET, "zzsecret"):
            self.assertNotIn(hidden, text)

    def test_a_second_run_writes_the_same_bytes(self):
        self.assertEqual([p["Body"] for p in _run(FakeConn())[2].puts], [p["Body"] for p in _run(FakeConn())[2].puts])


class NotReady(unittest.TestCase):
    def _refused(self, reason, **kw):
        rc, lines, s3 = _run(FakeConn(**kw))
        self.assertEqual((rc, s3.puts), (0, []))
        self.assertEqual(lines[-1], "SCRIPT export skipped (not ready)")
        self.assertTrue(lines[-2].startswith("SCRIPT verdict ready=false"), lines[-2])
        self.assertIn(reason, lines[-2])
        return lines

    def test_each_reason_stops_the_export(self):
        self._refused("316:not_registered", registered=False)
        self._refused("316:younger_than_14_days", age=13)
        self._refused("pipeline_lessons:rows=11", rows={"pipeline_lessons": 11})
        self._refused("acp_output_rules:rows=0", rows={"acp_output_rules": 0})
        self._refused("acp_output_rules:non_platform_tenant_rows=2", foreign=2)
        self._refused("pipeline_lessons:view=shared.v", deps=[("view", "shared.v")])
        self._refused("pipeline_lessons:grant_to=cis_app", grants=["cis_app"])

    def test_after_the_drop_it_is_the_verify(self):
        lines = self._refused("pipeline_lessons:missing,acp_output_rules:missing", missing=tuple(script.TABLES))
        self.assertEqual(sum(ln.endswith(" exists=f") for ln in lines), 2)


class Failures(unittest.TestCase):
    def test_a_short_read_uploads_nothing(self):
        s3 = FakeS3()
        with self.assertRaisesRegex(RuntimeError, "does not hold the counted rows"):
            _run(FakeConn(short=True), s3)
        self.assertEqual(s3.puts, [])

    def test_a_failed_put_returns_1_without_the_aws_text(self):
        err = RuntimeError("User: arn of the role is not authorized")
        err.response = {"Error": {"Code": "AccessDenied"}}
        rc, lines, _ = _run(FakeConn(), FakeS3(err))
        self.assertEqual(rc, 1)
        self.assertEqual(lines[-1], "SCRIPT export failed table=retired.pipeline_lessons error=RuntimeError "
                                    "code=AccessDenied")
        self.assertNotIn("not authorized", "\n".join(lines))

    def test_bucket_from_url(self):
        for url in (URL, f"https://{BUCKET}.s3.amazonaws.com/k?x=1", f"https://s3.us-west-1.amazonaws.com/{BUCKET}/k"):
            self.assertEqual(script.bucket_from_url(url), BUCKET)
        for url in (None, "", "https://example.com/aa-cis-bronze-test/k", "https://other.s3.amazonaws.com/k",
                    f"https://{BUCKET}.s3.amazonaws.com.evil.example/k"):
            with self.assertRaises(RuntimeError) as ei:
                script.bucket_from_url(url)
            self.assertNotIn("http", str(ei.exception))


if __name__ == "__main__":
    unittest.main()
