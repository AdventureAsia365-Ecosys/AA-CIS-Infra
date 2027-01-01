"""AA-923 (S330): DRY RUN and S3 export of the two quarantined learning tables before CIS 590 drops them (read-only).

`retired.pipeline_lessons` and `retired.acp_output_rules` have sat in schema `retired` since CIS 316. This is step 1
(DRY RUN) and the archive half of step 2 of skill aa-cis-schema `references/destructive-ops.md`, in one run.

DB Migrate, mode=run-script, script=db/scripts/aa923_retired_tables_archive.py. In one REPEATABLE READ snapshot, as
`cis_owner` (the owner of both tables since CIS 245; the master is a member, as in aa1002_dev_anthropic_road.py), with
row_security off so that a row hidden by RLS is an error and never a short archive:

  SCRIPT quarantine version=316 applied_at=<ts|-> age_days=<n|->
  SCRIPT table name=<t> exists=t rows=<n> expected=<n> non_platform_tenant_rows=<n|-> ids_md5=<md5|->
  SCRIPT dependent table=<t> kind=<view|function|fk_in> name=<object>
  SCRIPT grant table=<t> object=<table, column or sequence> grantee=<role>
  SCRIPT verdict ready=<true|false> reasons=<...|->
  SCRIPT export table=<t> key=<key> rows=<n> bytes=<n> sha256=<hex>      (only when ready=true)
  SCRIPT export done objects=2   |   SCRIPT export skipped (not ready)

ready = 316 registered at least 14 days ago, both tables present with exactly the counts CIS 590 verifies, no
acp_output_rules row of a tenant other than the platform (NULL = a system rule), no view, function or inbound foreign
key on either, no privilege of a role other than the owner.

Export: gzipped JSON Lines, one row_to_json object per row ordered by id, one object per table, in the bronze bucket
under db-schema-dump/retired-archive/ (the migrator task role may put only db-schema-dump/*). Both files are built and
checked (row count, id set) before the first upload; S3 verifies the SHA-256 sent with each PutObject, since the role
cannot read the object back. The bytes depend on the rows only, so a second run writes the same objects; after the drop
the script is not ready and never overwrites them. The operator copies them to archive/<table>/2027/01/ afterwards.

Bucket: a run-script task gets no bucket variable (DUMP_BUCKET exists only in DB Schema Dump). It is read from the
presigned URL of this script (MIGRATION_URL), which DB Migrate uploads to the same bucket, and is never printed.

The log is public: counts, hashes, object and role names only, never a row value. After the drop, a second dispatch is
the independent check (`exists=f` twice).
"""
import base64
import gzip
import hashlib
import json
import os
import re
from urllib.parse import urlsplit

READ_ONLY = True

OWNER = "cis_owner"
REGION = "us-west-1"
BUCKET_RE = re.compile(r"aa-cis-bronze-[a-z0-9-]+")
KEY_PREFIX = "db-schema-dump/retired-archive/"
PLATFORM_TENANT_ID = "00000000-0000-0000-0000-000000000001"
MIN_AGE_DAYS = 14

# rows: the counts CIS 590 verifies (db/tests/test_aa923_retired_tables_archive.py keeps the two files equal).
TABLES = {
    "pipeline_lessons": {
        "rows": 10,
        "id": "id",
        "summary": "SELECT count(*) AS rows, NULL::bigint AS foreign_rows, "
                   "md5(string_agg(id::text, ',' ORDER BY id)) AS ids_md5 FROM retired.pipeline_lessons",
        "export": "SELECT row_to_json(t)::text AS line FROM retired.pipeline_lessons t ORDER BY t.id",
    },
    "acp_output_rules": {
        "rows": 47,
        "id": "rule_id",
        "summary": "SELECT count(*) AS rows, count(*) FILTER (WHERE tenant_id IS NOT NULL AND tenant_id <> "
                   f"'{PLATFORM_TENANT_ID}') AS foreign_rows, "
                   "md5(string_agg(rule_id::text, ',' ORDER BY rule_id)) AS ids_md5 FROM retired.acp_output_rules",
        "export": "SELECT row_to_json(t)::text AS line FROM retired.acp_output_rules t ORDER BY t.rule_id",
    },
}

QUARANTINE_SQL = """
SELECT applied_at, floor(extract(epoch FROM now() - applied_at) / 86400)::int AS age_days
  FROM shared.schema_versions WHERE version = '316'
"""

# $1 = oid of the table. Functions: a recorded dependency, or a body that names the table.
DEPENDENTS_SQL = r"""
SELECT 'view' AS kind, v.oid::regclass::text AS name
  FROM pg_depend d JOIN pg_rewrite r ON r.oid = d.objid JOIN pg_class v ON v.oid = r.ev_class
 WHERE d.classid = 'pg_rewrite'::regclass AND d.refclassid = 'pg_class'::regclass AND d.refobjid = $1::bigint::oid
   AND v.oid <> d.refobjid
UNION
SELECT 'fk_in', c.conrelid::regclass::text || '.' || c.conname
  FROM pg_constraint c WHERE c.contype = 'f' AND c.confrelid = $1::bigint::oid AND c.conrelid <> c.confrelid
UNION
SELECT 'function', p.oid::regprocedure::text
  FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
 WHERE n.nspname NOT IN ('pg_catalog', 'information_schema')
   AND (p.prosrc ~* ('\m' || (SELECT relname FROM pg_class WHERE oid = $1::bigint::oid) || '\M')
        OR EXISTS (SELECT 1 FROM pg_depend d WHERE d.classid = 'pg_proc'::regclass AND d.objid = p.oid
                      AND d.refclassid = 'pg_class'::regclass AND d.refobjid = $1::bigint::oid))
 ORDER BY 1, 2
"""

# $1 = oid of the table: privileges of a non-owner on the table, one of its columns or a sequence it owns.
GRANTS_SQL = """
WITH rel AS (
    SELECT c.oid, c.relacl, c.relowner FROM pg_class c
     WHERE c.oid = $1::bigint::oid
        OR (c.relkind = 'S' AND c.oid IN (SELECT d.objid FROM pg_depend d WHERE d.classid = 'pg_class'::regclass
                                             AND d.refclassid = 'pg_class'::regclass
                                             AND d.refobjid = $1::bigint::oid AND d.deptype IN ('a', 'i')))
), acl AS (
    SELECT rel.oid::regclass::text AS object, rel.relowner, a.grantee
      FROM rel CROSS JOIN LATERAL aclexplode(rel.relacl) a
    UNION
    SELECT rel.oid::regclass::text || '.' || att.attname, rel.relowner, a.grantee
      FROM rel JOIN pg_attribute att ON att.attrelid = rel.oid AND att.attnum > 0
     CROSS JOIN LATERAL aclexplode(att.attacl) a
)
SELECT DISTINCT object, CASE WHEN grantee = 0 THEN 'PUBLIC' ELSE pg_get_userbyid(grantee)::text END AS grantee
  FROM acl WHERE grantee <> relowner ORDER BY 1, 2
"""


def bucket_from_url(url):
    """The bucket of a presigned S3 URL, virtual-hosted or path style. The URL is a credential: it is never printed,
    nor is the bucket name (it carries the account id)."""
    parts = urlsplit(url or "")
    host = parts.hostname or ""
    if re.fullmatch(r"s3[.-][a-z0-9.-]*amazonaws\.com", host):
        bucket = parts.path.lstrip("/").split("/", 1)[0]
    else:
        m = re.fullmatch(r"(.+?)\.s3[.-][a-z0-9.-]*amazonaws\.com", host)
        bucket = m.group(1) if m else ""
    if not BUCKET_RE.fullmatch(bucket):
        raise RuntimeError("the script's own URL does not name the bronze bucket: nothing exported")
    return bucket


def build_object(name, lines, ids_md5):
    """(gzip bytes, sha256 digest) of a table's JSON Lines, checked against the DRY RUN's count and id hash."""
    spec = TABLES[name]
    ids = [str(json.loads(line)[spec["id"]]) for line in lines]
    if len(ids) != spec["rows"] or hashlib.md5(",".join(ids).encode()).hexdigest() != ids_md5:
        raise RuntimeError(f"{name}: the export does not hold the counted rows: nothing exported")
    body = gzip.compress("".join(line + "\n" for line in lines).encode("utf-8"), mtime=0)
    return body, hashlib.sha256(body).digest()


async def dry_run(conn):
    """Prints the DRY RUN lines; returns (reasons, {table: ids_md5})."""
    reasons, pins = [], {}
    q = await conn.fetchrow(QUARANTINE_SQL)
    print(f"SCRIPT quarantine version=316 applied_at={q['applied_at'].isoformat(timespec='seconds') if q else '-'} "
          f"age_days={q['age_days'] if q else '-'}", flush=True)
    if not q:
        reasons.append("316:not_registered")
    elif q["age_days"] < MIN_AGE_DAYS:
        reasons.append(f"316:younger_than_{MIN_AGE_DAYS}_days")
    for name, spec in TABLES.items():
        oid = await conn.fetchval("SELECT to_regclass($1)::oid::bigint", f"retired.{name}")
        if oid is None:
            print(f"SCRIPT table name=retired.{name} exists=f", flush=True)
            reasons.append(f"{name}:missing")
            continue
        s = await conn.fetchrow(spec["summary"])
        foreign = s["foreign_rows"]
        pins[name] = s["ids_md5"]
        print(f"SCRIPT table name=retired.{name} exists=t rows={s['rows']} expected={spec['rows']} "
              f"non_platform_tenant_rows={'-' if foreign is None else foreign} ids_md5={s['ids_md5'] or '-'}",
              flush=True)
        if s["rows"] != spec["rows"]:
            reasons.append(f"{name}:rows={s['rows']}")
        if foreign:
            reasons.append(f"{name}:non_platform_tenant_rows={foreign}")
        for d in await conn.fetch(DEPENDENTS_SQL, oid):
            print(f"SCRIPT dependent table=retired.{name} kind={d['kind']} name={d['name']}", flush=True)
            reasons.append(f"{name}:{d['kind']}={d['name']}")
        for g in await conn.fetch(GRANTS_SQL, oid):
            print(f"SCRIPT grant table=retired.{name} object={g['object']} grantee={g['grantee']}", flush=True)
            reasons.append(f"{name}:grant_to={g['grantee']}")
    return reasons, pins


def _s3():
    import boto3   # only inside the task
    return boto3.client("s3", region_name=REGION)


async def run(conn, url, s3_client):
    async with conn.transaction(isolation="repeatable_read", readonly=True):
        await conn.execute(f"SET LOCAL ROLE {OWNER}")
        await conn.execute("SET LOCAL row_security = off")
        reasons, pins = await dry_run(conn)
        ready = not reasons
        print(f"SCRIPT verdict ready={'true' if ready else 'false'} reasons={','.join(reasons) or '-'}", flush=True)
        if not ready:
            print("SCRIPT export skipped (not ready)", flush=True)
            return 0
        objects = {name: build_object(name, [r["line"] for r in await conn.fetch(spec["export"])], pins[name])
                   for name, spec in TABLES.items()}
    bucket = bucket_from_url(url)
    s3 = s3_client()
    for name, (body, digest) in objects.items():
        key = f"{KEY_PREFIX}{name}.jsonl.gz"
        try:
            s3.put_object(Bucket=bucket, Key=key, Body=body, ContentType="application/gzip",
                          ChecksumSHA256=base64.b64encode(digest).decode("ascii"))
        except Exception as e:  # noqa: BLE001 — class and code only: an AWS error text names the role and the bucket
            code = (getattr(e, "response", None) or {}).get("Error", {}).get("Code", "-")
            print(f"SCRIPT export failed table=retired.{name} error={type(e).__name__} code={code}", flush=True)
            return 1
        print(f"SCRIPT export table=retired.{name} key={key} rows={TABLES[name]['rows']} bytes={len(body)} "
              f"sha256={digest.hex()}", flush=True)
    print(f"SCRIPT export done objects={len(objects)}", flush=True)
    return 0


async def main(conn):
    return await run(conn, os.environ.get("MIGRATION_URL"), _s3)
