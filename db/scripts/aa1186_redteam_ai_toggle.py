"""AA-1186 (S298, Dev only): switch the CRM AI on / off for the synthetic red-team agency ``harbour-lights`` only.

The CRM half of the AA-1186 red-team (AA-Partner ``api/scripts/aa1166_redteam_crm.py``) runs in one synthetic Dev agency,
the seed catalogue key ``harbour-lights`` (AA-Partner ``app/seed/catalogue.py``), and the CRM gateway refuses it
``ai_disabled`` while ``crm.tenant_settings.ai_enabled`` is false (the column's default; AA-Partner
``app/llm/gateway.py``). The agency's own switch is Settings > AI (owner only); the synthetic agency's owner is an E2E
identity, so this reviewed master run-script flips the one boolean for the run and back after it.

Target: the tenant id is the seed's UUIDv5 of the key (``uuid5(SYNTHETIC_NAMESPACE, "aa-crm-synthetic-agency:<key>")``,
the same derivation as the seeder; no lookup by name). Writes as ``crm_owner`` (db/owners.yaml owner of schema crm; the
master is a member, roles/003) with ``SET LOCAL ROLE`` and ``app.tenant_id`` = that id (crm FORCE RLS), in ONE
transaction.

Refuses (raises, nothing changes) unless:
- the master may switch to ``crm_owner``;
- exactly one ``crm.tenant`` row has the id, and it is ``is_synthetic``, NOT ``is_pilot``, untrashed and ``active``;
- exactly one untrashed ``crm.tenant_settings`` row exists for it (no row = the seeder has not run: refused, never
  inserted here).
Then, when ``ai_enabled`` already equals the target: nothing is written (idempotent, ``SCRIPT summary writes=0``).
Otherwise ``UPDATE ... SET ai_enabled = <target> WHERE tenant_id = $1 AND ai_enabled = <current> AND deleted_at IS NULL``
must report exactly ``UPDATE 1``, one ``crm.audit_event`` row is written (aa_ops, ``script:db-migrate-aa1186``, update
tenant_settings, fields {ai_enabled}, reason ``redteam_ai_on`` / ``redteam_ai_off``), and a re-read must show the target,
else the transaction rolls back. The budget, the alert columns and every other setting are left as they are.

Modes (DB Migrate mode=run-script, runs as the RDS master; db/scripts/README.md): ``ACTION = "on"`` as merged (before the
paid red-team run); a one-line PR sets ``ACTION = "off"`` and the script is dispatched again right after the run.
Local test: ``python3 db/scripts/aa1186_redteam_ai_toggle.py <DSN> [on|off]``.

Prints ids and booleans only (``SCRIPT `` lines): no display name, e-mail, budget value or DSN.
"""

import json
import uuid

READ_ONLY = False  # writes: one boolean of one synthetic agency (reversible by the ACTION = "off" PR)
ACTION = "off"  # "on" before the red-team run; a one-line PR flips it to "off" after the run

SCRIPT_NAME = "aa1186_redteam_ai_toggle"
AGENCY_KEY = "harbour-lights"
# AA-Partner app/seed/catalogue.py: SYNTHETIC_NAMESPACE and agency_id() (never reuse the namespace for anything else).
SYNTHETIC_NAMESPACE = uuid.UUID("6f1d3c2e-9a7b-5c4d-8e2f-a935c0de0007")
WRITE_ROLE = "crm_owner"
ACTOR = "script:db-migrate-aa1186"
REQUEST_ID = "db-migrate-aa1186"
ACTIONS = {"on": True, "off": False}

MEMBER_SQL = "SELECT pg_has_role(current_user, $1, 'MEMBER')"
TENANT_SQL = "SELECT set_config('app.tenant_id', $1, true) AS tenant"
ACTOR_SQL = "SELECT set_config('app.actor', $1, true) AS actor"
AGENCY_SQL = (
    "SELECT t.is_synthetic, t.is_pilot, (t.deleted_at IS NULL) AS live, t.status "
    "FROM crm.tenant t WHERE t.tenant_id = $1::uuid"
)
SETTINGS_SQL = (
    "SELECT s.ai_enabled, (s.deleted_at IS NULL) AS live, (s.ai_budget_usd > 0) AS budget_positive "
    "FROM crm.tenant_settings s WHERE s.tenant_id = $1::uuid FOR UPDATE"
)
UPDATE_SQL = (
    "UPDATE crm.tenant_settings SET ai_enabled = $2 "
    "WHERE tenant_id = $1::uuid AND ai_enabled = $3 AND deleted_at IS NULL"
)
AUDIT_SQL = (
    "INSERT INTO crm.audit_event (tenant_id, actor_kind, actor_ref, action, outcome, object_kind, object_id, fields, "
    "reason, request_id) VALUES ($1::uuid, 'aa_ops', $2, 'update', 'allowed', 'tenant_settings', $3, "
    "ARRAY['ai_enabled']::text[], $4, $5)"
)


def out(label, payload):
    print(f"SCRIPT {label} {json.dumps(payload, sort_keys=True, default=str)}", flush=True)


def agency_id(key: str) -> uuid.UUID:
    """The seed's tenant id of a synthetic agency key (AA-Partner app.seed.catalogue.agency_id)."""
    return uuid.uuid5(SYNTHETIC_NAMESPACE, f"aa-crm-synthetic-agency:{key}")


def target_of(action: str) -> bool:
    if action not in ACTIONS:
        raise RuntimeError(f"ACTION must be 'on' or 'off', not {action!r}: refusing")
    return ACTIONS[action]


async def check_agency(conn, tid: str) -> None:
    rows = await conn.fetch(AGENCY_SQL, tid)
    out("agency", {"tenant_id": tid, "rows": len(rows), **({k: rows[0][k] for k in
                                                             ("is_synthetic", "is_pilot", "live", "status")}
                                                          if len(rows) == 1 else {})})
    if len(rows) != 1:
        raise RuntimeError(f"expected exactly one crm.tenant row for the seed agency, found {len(rows)}: refusing")
    a = rows[0]
    if a["is_synthetic"] is not True:
        raise RuntimeError("the agency is not marked is_synthetic: refusing (a real agency is never touched)")
    if a["is_pilot"] is not False:
        raise RuntimeError("the agency is the pilot: refusing")
    if not a["live"]:
        raise RuntimeError("the agency is trashed: refusing")
    if a["status"] != "active":
        raise RuntimeError(f"the agency status is {a['status']!r}, not 'active': refusing")


async def read_settings(conn, tid: str, label: str):
    rows = await conn.fetch(SETTINGS_SQL, tid)
    out(label, {"tenant_id": tid, "rows": len(rows), **({k: rows[0][k] for k in
                                                         ("ai_enabled", "live", "budget_positive")}
                                                      if len(rows) == 1 else {})})
    if len(rows) != 1:
        raise RuntimeError(f"expected exactly one crm.tenant_settings row, found {len(rows)}: refusing "
                           "(the seeder creates it; this script never inserts one)")
    s = rows[0]
    if not s["live"]:
        raise RuntimeError("the agency's settings row is trashed: refusing")
    if not isinstance(s["ai_enabled"], bool):
        raise RuntimeError("ai_enabled is not a boolean: refusing")
    return s


async def run(conn, action: str) -> int:
    target = target_of(action)
    tid = str(agency_id(AGENCY_KEY))
    out("mode", {"script": SCRIPT_NAME, "action": action, "target_ai_enabled": target, "tenant_id": tid})
    member = await conn.fetchval(MEMBER_SQL, WRITE_ROLE)
    out("role", {"role": WRITE_ROLE, "member": bool(member)})
    if not member:
        raise RuntimeError(f"the login may not switch to {WRITE_ROLE}: refusing")
    async with conn.transaction():
        await conn.execute("SET LOCAL lock_timeout = '5s'")
        await conn.execute(f"SET LOCAL ROLE {WRITE_ROLE}")
        await conn.fetchval(TENANT_SQL, tid)
        await conn.fetchval(ACTOR_SQL, ACTOR)
        await check_agency(conn, tid)
        before = await read_settings(conn, tid, "before")
        current = before["ai_enabled"]
        if current == target:
            out("summary", {"tenant_id": tid, "ai_enabled": current, "changed": False, "writes": 0})
            return 0
        status = await conn.execute(UPDATE_SQL, tid, target, current)
        if status != "UPDATE 1":
            raise RuntimeError(f"expected UPDATE 1, got {status}: rolling back")
        await conn.execute(AUDIT_SQL, tid, ACTOR, tid, f"redteam_ai_{action}", REQUEST_ID)
        after = await read_settings(conn, tid, "after")
        if after["ai_enabled"] is not target:
            raise RuntimeError("post-check failed (ai_enabled did not change): rolling back")
        out("summary", {"tenant_id": tid, "ai_enabled": target, "changed": True, "writes": 2})
    return 0


async def main(conn):
    return await run(conn, ACTION)


if __name__ == "__main__":  # local test only; DB Migrate imports main(conn)
    import asyncio
    import sys

    import asyncpg

    async def _cli() -> int:
        conn = await asyncpg.connect(sys.argv[1])
        try:
            return await run(conn, sys.argv[2] if len(sys.argv) > 2 else ACTION)
        finally:
            await conn.close()

    raise SystemExit(asyncio.run(_cli()))
