"""DSAR drill lookup 2026-12-12 (AA-839, go-live gate GL-20): the read-only DRY RUN of the root DSAR runbook section 2
for the SYNTHETIC traveller of the drill, run as the master because no runtime role can read tripplanner.* (the CIS
api role cis_app has no table grant there, the Booking role has no schema USAGE, the TripPlanner web task has no
DATABASE_URL and ECS exec off) and booking.retired_b2c_record is owner-only.

Subject: the reserved test address of the DM-6.5 consent check of 2026-10-20 (AA-886, `@example.com`, the same public
pattern dm65_consent_capture.py filters on), whose TripPlanner customer row id starts with 08c1831a (root
docs/legal/retention-log.md "Test data kept for the erasure test"). The exact suffix of that address was not
recorded, so the script hashes the possible suffixes in Python and keeps the one whose hash matches that row
(count only). A real request never does this: it sets EMAIL_SHA256 to the hash computed at the hidden prompt of
runbook section 2 step 2. Set EMAIL_SHA256 here (64 hex) to skip the candidate search (e.g. the verify re-run).

Output, per runbook tag: the row count, an md5 pin of the sorted ids and the full ids (row ids are not personal data;
runbook section 2: the work item records the counts and full ids per tag). The subject hash is printed masked (first
8 hex + '…') everywhere except ONE line tagged SUBJECT_HASH_FOR_ORCHESTRATOR: the orchestrator copies that value to
the Linear work item only and drops the line from any committed evidence. No row value of a personal-data column
leaves the database: those columns appear only in WHERE / count FILTER (db/scripts/README.md "Personal data").
Also checks that no session / outbox row of the subject belongs to the pilot tenant (shared.tenants.is_pilot).
Lines start with SCRIPT; the last one is `SCRIPT verdict ...`. main() returns 1 (exit 13) when no candidate matches
or the verdict is CHECK, so a green run means the lookup is usable.
"""
from __future__ import annotations

import hashlib
import re
import string

READ_ONLY = True

# 64 hex of the trimmed, lowercased address; "" = search the synthetic candidates below.
EMAIL_SHA256 = ""
# Synthetic subject of the drill (AA-886 test inquiry of 2026-10-20) and the id prefixes the retention log names.
CANDIDATE_LOCAL = "aa886-consent-test"
CANDIDATE_DOMAIN = "example.com"
CANDIDATE_DATES = ("20261020", "20261019", "20261021")
TP_CUSTOMER_PREFIX = "08c1831a"
BK_INBOX_PREFIX = "a939e12a"
# A single synthetic test inquiry has a handful of rows per tag; more means the query may match real travellers.
MAX_IDS = 50

HEX64 = re.compile(r"^[0-9a-f]{64}$")

H = "encode(sha256(convert_to(lower(btrim({col})), 'UTF8')), 'hex') = $1"
BY_EMAIL = H.format(col="email")
BY_PAYLOAD = H.format(col="payload -> 'customer' ->> 'email'")
TP_CUST = f"SELECT id FROM tripplanner.customers WHERE {BY_EMAIL}"
TP_SESS = f"SELECT id FROM tripplanner.sessions WHERE customer_id IN ({TP_CUST})"
TP_TRIP = f"SELECT trip_id::text FROM tripplanner.trip_events WHERE session_id IN ({TP_SESS})"
TP_OUTBOX = f"SELECT id FROM tripplanner.outbox WHERE {BY_PAYLOAD}"
BK_INBOX = f"SELECT id FROM booking.inbox_events WHERE contract = 'inquiry.submitted' AND {BY_PAYLOAD}"
# The hand-off rows of the TripPlanner customer by its FULL id (survives the DM-6.6 redaction, which keeps
# customer.customer_id): the cross-check of the Booking script's bk_inbox_events_by_tp_customer_link tag.
BK_INBOX_LINK = ("SELECT id FROM booking.inbox_events WHERE contract = 'inquiry.submitted'"
                 f" AND payload -> 'customer' ->> 'customer_id' IN (SELECT id::text FROM ({TP_CUST}) c)")
BK_CASE = (f"SELECT id FROM booking.trip_cases WHERE channel = 'b2c' AND (inbox_event_id IN ({BK_INBOX})"
           f" OR (source_system = 'tripplanner' AND source_id IN ({TP_TRIP})))")
BK_CASE_INBOX_ONLY = f"SELECT id FROM booking.trip_cases WHERE channel = 'b2c' AND inbox_event_id IN ({BK_INBOX})"
BK_RET_INV = ("SELECT source_id FROM booking.retired_b2c_record WHERE source_table = 'invoices' AND ("
              + H.format(col="record ->> 'bill_to_email'")
              + f" OR record ->> 'trip_case_id' IN (SELECT id::text FROM ({BK_CASE}) c))")

# Runbook section 2 step 3 tags, same queries; each yields one id column named k.
TAGS = {
    "tp_customers": TP_CUST,
    "tp_sessions": TP_SESS,
    "tp_trip_drafts": f"SELECT id FROM tripplanner.trip_drafts WHERE session_id IN ({TP_SESS})",
    "tp_trip_events": f"SELECT id FROM tripplanner.trip_events WHERE session_id IN ({TP_SESS})",
    "tp_outbox": TP_OUTBOX,
    "tp_traveller_accounts": ("SELECT DISTINCT account_id FROM tripplanner.sessions"
                              f" WHERE id IN ({TP_SESS}) AND account_id IS NOT NULL"),
    "bk_inbox_events": BK_INBOX,
    "bk_trip_cases": BK_CASE,
    "bk_notifications": f"SELECT id FROM booking.notifications WHERE entity_id IN ({BK_CASE})",
    "bk_audit_logs": f"SELECT id FROM booking.audit_logs WHERE entity_id IN ({BK_CASE})",
    "bk_retired_invoices": BK_RET_INV,
    # Key = '<source_table>:<full source_id>' (the table's primary key), so every id printed is a whole row key.
    "bk_retired_invoice_rows": ("SELECT source_table || ':' || source_id::text FROM booking.retired_b2c_record"
                                " WHERE source_table <> 'invoices' AND record ->> 'invoice_id' IN"
                                f" (SELECT source_id::text FROM ({BK_RET_INV}) i)"),
}
# Cross-check tags for the Booking-role run (step 7); not runbook tags, not in the total.
CROSS_TAGS = {
    "xc_bk_inbox_events_by_tp_customer_link": BK_INBOX_LINK,
    "xc_bk_trip_cases_inbox_path_only": BK_CASE_INBOX_ONLY,
}

# Anchors: the rows the retention log names, found by id prefix and checked against the hash (counts only).
ANCHOR_TP = ("SELECT count(*)::int FROM tripplanner.customers"
             f" WHERE id::text LIKE $2 AND {BY_EMAIL}")
ANCHOR_BK = ("SELECT count(*)::int AS n,"
             " count(*) FILTER (WHERE redacted_at IS NOT NULL)::int AS redacted,"
             f" count(*) FILTER (WHERE {BY_PAYLOAD})::int AS hash_match,"
             " count(*) FILTER (WHERE payload -> 'customer' ->> 'customer_id' IN"
             f" (SELECT id::text FROM ({TP_CUST}) c))::int AS tp_link"
             " FROM booking.inbox_events WHERE id::text LIKE $2")
OUTBOX_STATE = ("SELECT count(*)::int AS n, count(*) FILTER (WHERE redacted_at IS NOT NULL)::int AS redacted"
                f" FROM tripplanner.outbox WHERE {BY_PAYLOAD}")
VISIBLE = "SELECT (SELECT count(*) FROM tripplanner.sessions)::int AS sessions, (SELECT count(*) FROM tripplanner.outbox)::int AS outbox"
# ADR 0019 d16: the drill must not touch the pilot agency's rows (expected 0 for both).
PILOT = ("SELECT (SELECT count(*) FROM tripplanner.sessions s JOIN shared.tenants t ON t.tenant_id = s.tenant_id"
         f" WHERE s.id IN ({TP_SESS}) AND t.is_pilot)::int AS sessions,"
         " (SELECT count(*) FROM tripplanner.outbox o JOIN shared.tenants t ON t.tenant_id = o.tenant_id"
         f" WHERE o.id IN ({TP_OUTBOX}) AND t.is_pilot)::int AS outbox")
# CIS DRY RUN jobs that still hold the hash (runbook section 3 step 8 check; information before the apply).
CIS_JOBS = ("SELECT count(*)::int FROM shared.job WHERE kind = 'data_erasure'"
            " AND payload ->> 'email_sha256' = $1")
TAG_SQL = ("SELECT count(*)::int AS n, md5(coalesce(string_agg(k::text, ',' ORDER BY k::text), '')) AS pin,"
           " coalesce(string_agg(k::text, ',' ORDER BY k::text), '') AS ids"
           " FROM ({sql}) AS q(k)")


def _say(msg: str) -> None:
    print(f"SCRIPT {msg}", flush=True)


def _mask(h: str) -> str:
    return h[:8] + "…"


def _sha(address: str) -> str:
    return hashlib.sha256(address.strip().lower().encode()).hexdigest()


def _candidates():
    yield _sha(f"{CANDIDATE_LOCAL}@{CANDIDATE_DOMAIN}")
    for d in CANDIDATE_DATES:
        yield _sha(f"{CANDIDATE_LOCAL}+{d}@{CANDIDATE_DOMAIN}")
        for letter in string.ascii_lowercase:
            yield _sha(f"{CANDIDATE_LOCAL}+{d}{letter}@{CANDIDATE_DOMAIN}")


async def _resolve(conn) -> str:
    fixed = EMAIL_SHA256.strip().lower()
    if fixed:
        return fixed if HEX64.match(fixed) else ""
    pattern = TP_CUSTOMER_PREFIX + "%"
    for h in _candidates():
        if await conn.fetchval(ANCHOR_TP, h, pattern) == 1:
            return h
    return ""


async def _tag(conn, tag: str, sql: str, h: str) -> int:
    row = await conn.fetchrow(TAG_SQL.format(sql=sql), h)
    ids = row["ids"] if row["n"] <= MAX_IDS else f"TOO_MANY n>{MAX_IDS}"
    _say(f"{tag} rows={row['n']} pin={row['pin']} ids=[{ids}]")
    return row["n"]


async def main(conn):
    h = await _resolve(conn)
    if not h:
        _say("FAIL no subject hash: EMAIL_SHA256 malformed, or no synthetic candidate matches tripplanner.customers "
             f"{TP_CUSTOMER_PREFIX}… (set EMAIL_SHA256 from the hidden-prompt hash and re-run)")
        return 1
    _say(f"subject email_sha256={_mask(h)} source={'constant' if EMAIL_SHA256.strip() else 'synthetic-candidate'}")
    _say(f"SUBJECT_HASH_FOR_ORCHESTRATOR email_sha256={h} (copy to the Linear work item only; never commit this line)")
    vis = await conn.fetchrow(VISIBLE)
    _say(f"visibility tripplanner.sessions={vis['sessions']} tripplanner.outbox={vis['outbox']}"
         " (0 sessions = RLS blind: the tp_* zeros below prove nothing)")
    a = await conn.fetchval(ANCHOR_TP, h, TP_CUSTOMER_PREFIX + "%")
    _say(f"anchor tripplanner.customers prefix={TP_CUSTOMER_PREFIX} hash_match={a} (expected 1)")
    b = await conn.fetchrow(ANCHOR_BK, h, BK_INBOX_PREFIX + "%")
    _say(f"anchor booking.inbox_events prefix={BK_INBOX_PREFIX} rows={b['n']} redacted={b['redacted']} "
         f"hash_match={b['hash_match']} tp_customer_link={b['tp_link']} (expected rows=1 tp_customer_link=1, "
         "matched on the full customer id; hash_match=0 only if redacted)")
    p = await conn.fetchrow(PILOT, h)
    _say(f"pilot_tenant tripplanner.sessions={p['sessions']} tripplanner.outbox={p['outbox']} (expected 0 and 0)")
    total, largest = 0, 0
    for tag, sql in TAGS.items():
        n = await _tag(conn, tag, sql, h)
        total, largest = total + n, max(largest, n)
    for tag, sql in CROSS_TAGS.items():
        largest = max(largest, await _tag(conn, tag, sql, h))
    o = await conn.fetchrow(OUTBOX_STATE, h)
    _say(f"tp_outbox_state rows={o['n']} redacted={o['redacted']}")
    _say(f"cis_data_erasure_jobs_holding_hash={await conn.fetchval(CIS_JOBS, h)}")
    checks = {
        "rls_visible": vis["sessions"] > 0,
        "tp_anchor": a == 1,
        "bk_anchor": b["n"] == 1 and b["tp_link"] == 1,
        "no_pilot": p["sessions"] == 0 and p["outbox"] == 0,
        "small_tags": largest <= MAX_IDS,
    }
    ok = all(checks.values())
    failed = ",".join(k for k, v in checks.items() if not v) or "-"
    _say(f"verdict lookup={'OK' if ok else 'CHECK'} failed={failed} tagged_rows_total={total} subject_found={a == 1}")
    return 0 if ok else 1
