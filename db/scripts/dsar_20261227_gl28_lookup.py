"""DSAR lookup 2026-12-27 (AA-1443, go-live gate GL-28): ids and counts of every row that holds one person's data, for a
traveller of an AGENCY planner (B2B). Read-only, run as the master through DB Migrate mode=run-script. The same file is
run twice: before the erasure (runbook section 2 and section 3 step 1) and after it (section 3 step 7).

Why the 2026-12-12 lookup is not enough. It starts from the address only and keeps Booking cases of channel b2c. Since
bk-045 every new case is b2b; an agency planner lead has no tripplanner.customers row, its outbox payload is redacted at
delivery, Booking gets no traveller data with a hold, and the CRM stores the address encrypted with a per-agency blind
index the master cannot compute. So the address alone does not lead to the planner trip, the CRM client or the case.
The agency is the controller of its clients: it finds the client by the exact address in its own CRM and gives AA the
traveler_id. From there the chain is ids only:

  crm.form_submission (traveler_id)  idempotency_key 'tp-lead:<lead id>' = tripplanner.outbox.idempotency_key
      -> outbox.aggregate_id = the planner trip -> trip_drafts.id, trip_events.trip_id
  crm.trip_traveler -> crm.trip -> crm.proposal / crm.booking_line
      -> booking.trip_cases.source_id 'crm-proposal:<id>' / 'crm-line:<id>', b2b_holds.trip_case_id, bk_booking_id
      -> booking.subject_erase_scope(cases) -> notifications, audit_logs

Output: per tag the row count, an md5 pin of the sorted ids and the ids (row ids are not personal data); LEFT lines with
the number of rows that still hold personal data (0 after the erasure; kept rows stay found by the chain on purpose).
The hash is printed masked. No personal-data value leaves the database: such columns appear only in WHERE.
Lines start with SCRIPT. The last is `SCRIPT verdict lookup=OK|CHECK erased=YES|NO`; CHECK returns 1 (exit 13).
"""
from __future__ import annotations

import re

READ_ONLY = True

# 64 hex of the trimmed, lowercased address (runbook section 2 step 2). Never the address.
EMAIL_SHA256 = "225324451ec3c15b20999f596709cf1ef75b4729f12e38a4ccd0675b213dd3bf"
# The agency (CIS tenant id = CRM tenant id) and the client id(s) the agency found in its own CRM.
CRM_TENANT_ID = "41ea21ee-77ee-5474-bd6d-aa738d2da990"  # synthetic E2E agency
CRM_TRAVELER_IDS: tuple[str, ...] = ("09289e30-22c7-4522-bcc1-7692229afce0",)
# One synthetic traveller has a handful of rows per tag; more means a query may match other people.
MAX_IDS = 200

HEX64 = re.compile(r"^[0-9a-f]{64}$")
UUID = re.compile(r"^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$")
REDACTED = "[redacted]"
MARK = '\'{"redacted": "subject_erased"}\'::jsonb'

H = "encode(sha256(convert_to(lower(btrim({col})), 'UTF8')), 'hex') = $1::text"

# 1. From the address ($1 = the hash): the runbook tags, plus the agency-planner lead key payload.traveller.email.
TP_CUST = f"SELECT id FROM tripplanner.customers WHERE {H.format(col='email')}"
TP_SESS = f"SELECT id FROM tripplanner.sessions WHERE customer_id IN ({TP_CUST})"
TP_TRIP = (f"SELECT trip_id FROM tripplanner.trip_events WHERE session_id IN ({TP_SESS})"
           f" UNION SELECT id FROM tripplanner.trip_drafts WHERE session_id IN ({TP_SESS})")
BY_CUSTOMER = H.format(col="payload -> 'customer' ->> 'email'")
BY_TRAVELLER = H.format(col="payload -> 'traveller' ->> 'email'")
BK_INBOX = f"SELECT id FROM booking.inbox_events WHERE contract = 'inquiry.submitted' AND {BY_CUSTOMER}"
BK_B2C = (f"SELECT id FROM booking.trip_cases WHERE channel = 'b2c' AND (inbox_event_id IN ({BK_INBOX})"
          f" OR (source_system = 'tripplanner' AND source_id IN (SELECT t::text FROM ({TP_TRIP}) x(t))))")
BK_RET_INV = ("SELECT source_id FROM booking.retired_b2c_record WHERE source_table = 'invoices' AND ("
              + H.format(col="record ->> 'bill_to_email'")
              + f" OR record ->> 'trip_case_id' IN (SELECT id::text FROM ({BK_B2C}) c))")
BY_ADDRESS = {
    "tp_customers": TP_CUST,
    "tp_sessions": TP_SESS,
    "tp_trips": TP_TRIP,
    "tp_trip_drafts": f"SELECT id FROM tripplanner.trip_drafts WHERE session_id IN ({TP_SESS})",
    "tp_trip_events": f"SELECT id FROM tripplanner.trip_events WHERE session_id IN ({TP_SESS})",
    "tp_outbox": f"SELECT id FROM tripplanner.outbox WHERE {BY_CUSTOMER} OR {BY_TRAVELLER}",
    "tp_traveller_accounts": ("SELECT DISTINCT account_id FROM tripplanner.sessions"
                              f" WHERE id IN ({TP_SESS}) AND account_id IS NOT NULL"),
    "bk_inbox_events": BK_INBOX,
    "bk_trip_cases_b2c": BK_B2C,
    "bk_retired_invoices": BK_RET_INV,
    "bk_retired_invoice_rows": ("SELECT source_table || ':' || source_id::text FROM booking.retired_b2c_record"
                                " WHERE source_table <> 'invoices' AND record ->> 'invoice_id' IN"
                                f" (SELECT source_id::text FROM ({BK_RET_INV}) i)"),
}

# 2. The CRM chain ($1 = the client ids), read inside the agency's own row-level security context.
CRM_TRIPS = "SELECT trip_id FROM crm.trip_traveler WHERE traveler_id = ANY ($1::uuid[])"
CRM = {
    "crm_travelers": "SELECT traveler_id FROM crm.traveler WHERE traveler_id = ANY ($1::uuid[])",
    "crm_form_submissions": "SELECT submission_id FROM crm.form_submission WHERE traveler_id = ANY ($1::uuid[])",
    "crm_consents": "SELECT consent_id FROM crm.consent WHERE traveler_id = ANY ($1::uuid[])",
    "crm_trips": f"SELECT DISTINCT trip_id FROM ({CRM_TRIPS}) t",
    "crm_proposals": f"SELECT proposal_id FROM crm.proposal WHERE trip_id IN ({CRM_TRIPS})",
    "crm_booking_lines": f"SELECT booking_line_id FROM crm.booking_line WHERE trip_id IN ({CRM_TRIPS})",
}
LEAD_KEYS = ("SELECT DISTINCT idempotency_key AS k FROM crm.form_submission"
             " WHERE traveler_id = ANY ($1::uuid[]) AND idempotency_key LIKE 'tp-lead:%' ORDER BY 1")
SOURCE_REFS = (f"SELECT 'crm-proposal:' || proposal_id::text AS k FROM crm.proposal WHERE trip_id IN ({CRM_TRIPS})"
               " UNION SELECT 'crm-line:' || booking_line_id::text FROM crm.booking_line"
               f" WHERE trip_id IN ({CRM_TRIPS})")
BK_IDS = (f"SELECT DISTINCT bk_booking_id AS k FROM crm.booking_line WHERE trip_id IN ({CRM_TRIPS})"
          " AND bk_booking_id IS NOT NULL")
HOLD_IDS = (f"SELECT bk_hold_id AS k FROM crm.booking_line WHERE trip_id IN ({CRM_TRIPS}) AND bk_hold_id IS NOT NULL"
            f" UNION SELECT accepted_hold_id FROM crm.proposal WHERE trip_id IN ({CRM_TRIPS})"
            " AND accepted_hold_id IS NOT NULL")
CO_TRAVELLERS = (f"SELECT count(DISTINCT traveler_id)::int FROM crm.trip_traveler WHERE trip_id IN ({CRM_TRIPS})"
                 " AND NOT (traveler_id = ANY ($1::uuid[])) AND deleted_at IS NULL")
LEGAL_HOLDS = ("SELECT count(*)::int FROM crm.legal_hold WHERE status = 'active' AND (scope = 'tenant'"
               " OR (scope = 'traveler' AND subject_id = ANY ($1::uuid[]))"
               f" OR (scope = 'trip' AND subject_id IN ({CRM_TRIPS})))")

# 3. From the CRM keys to TripPlanner ($1 = lead keys) and Booking ($1 = source refs, $2 = booking ids, $3 = hold ids).
LEAD_OUTBOX = "SELECT id FROM tripplanner.outbox WHERE idempotency_key = ANY ($1::text[])"
LEFT_OUTBOX = ("SELECT count(*)::int FROM tripplanner.outbox WHERE idempotency_key = ANY ($1::text[])"
               " AND redacted_at IS NULL")
LEAD_TRIPS = "SELECT DISTINCT aggregate_id FROM tripplanner.outbox WHERE idempotency_key = ANY ($1::text[])"
LEAD = {
    "tp_lead_outbox": LEAD_OUTBOX,
    "tp_lead_trips": LEAD_TRIPS,
    "tp_lead_trip_drafts": f"SELECT id FROM tripplanner.trip_drafts WHERE id IN ({LEAD_TRIPS})",
    "tp_lead_trip_events": f"SELECT id FROM tripplanner.trip_events WHERE trip_id IN ({LEAD_TRIPS})",
}
B2B_CASE = ("SELECT c.id FROM booking.trip_cases c WHERE c.channel = 'b2b' AND ("
            "(c.source_system = 'crm' AND c.source_id = ANY ($1::text[])) OR c.id::text = ANY ($2::text[])"
            " OR c.id IN (SELECT h.trip_case_id FROM booking.b2b_holds h WHERE h.id::text = ANY ($3::text[])"
            " AND h.trip_case_id IS NOT NULL))")
SCOPE = "SELECT s.id FROM booking.subject_erase_scope($1::uuid[], '{}'::uuid[]) AS s(id)"
CASE = {
    "bk_case_notifications": f"SELECT id FROM booking.notifications WHERE entity_id IN ({SCOPE})",
    "bk_case_audit_logs": f"SELECT id FROM booking.audit_logs WHERE entity_id IN ({SCOPE})",
}
# Rows that still hold personal data; the same conditions as AA-Booking app/retention/subject_erase.py STEPS.
LEFT_CASE = {
    "bk_trip_cases": "SELECT count(*)::int FROM booking.trip_cases WHERE id = ANY ($1::uuid[])"
                     " AND (notes IS NOT NULL OR inquiry_snapshot IS NOT NULL)",
    "bk_status_history": "SELECT count(*)::int FROM booking.trip_case_status_history"
                         " WHERE trip_case_id = ANY ($1::uuid[]) AND note IS NOT NULL",
    "bk_supplier_bookings": "SELECT count(*)::int FROM booking.supplier_bookings WHERE trip_case_id = ANY ($1::uuid[])"
                            f" AND (notes IS NOT NULL OR voucher_note IS NOT NULL OR cancel_reason <> '{REDACTED}')",
    "bk_trip_case_checks": "SELECT count(*)::int FROM booking.trip_case_checks WHERE trip_case_id = ANY ($1::uuid[])"
                           " AND (note IS NOT NULL OR emergency_contact_name IS NOT NULL"
                           f" OR emergency_contact_phone IS NOT NULL OR (code = 'custom' AND title <> '{REDACTED}'))",
    "bk_notifications": f"SELECT count(*)::int FROM booking.notifications WHERE entity_id IN ({SCOPE})"
                        f" AND (title <> '{REDACTED}' OR message IS NOT NULL"
                        " OR data - 'reminder_key' <> '{}'::jsonb)",
    "bk_audit_logs": f"SELECT count(*)::int FROM booking.audit_logs WHERE entity_id IN ({SCOPE})"
                     f" AND ((before IS NOT NULL AND before <> {MARK}) OR (after IS NOT NULL AND after <> {MARK})"
                     f" OR entity_label IS NOT NULL OR (summary IS NOT NULL AND summary <> '{REDACTED}'))",
}
CASE_TENANTS = ("SELECT count(*)::int AS n, count(*) FILTER (WHERE c.party_tenant_id = $2::uuid)::int AS own"
                " FROM booking.trip_cases c WHERE c.id = ANY ($1::uuid[])")
TENANT = ("SELECT count(*)::int AS n, count(*) FILTER (WHERE is_pilot)::int AS pilot,"
          " count(*) FILTER (WHERE is_canary)::int AS canary FROM shared.tenants WHERE tenant_id = $1::uuid")
VISIBLE = ("SELECT (SELECT count(*) FROM tripplanner.sessions)::int AS sessions,"
           " (SELECT count(*) FROM tripplanner.outbox)::int AS outbox,"
           " (SELECT count(*) FROM booking.trip_cases)::int AS cases")
CIS_JOBS = "SELECT count(*)::int FROM shared.job WHERE kind = 'data_erasure' AND payload ->> 'email_sha256' = $1::text"
TAG_SQL = ("SELECT count(*)::int AS n, md5(coalesce(string_agg(k::text, ',' ORDER BY k::text), '')) AS pin,"
           " coalesce(string_agg(k::text, ',' ORDER BY k::text), '') AS ids FROM ({sql}) AS q(k)")


def _say(msg: str) -> None:
    print(f"SCRIPT {msg}", flush=True)


async def _tag(conn, tag: str, sql: str, *args) -> int:
    row = await conn.fetchrow(TAG_SQL.format(sql=sql), *args)
    ids = row["ids"] if row["n"] <= MAX_IDS else f"TOO_MANY n>{MAX_IDS}"
    _say(f"{tag} rows={row['n']} pin={row['pin']} ids=[{ids}]")
    return row["n"]


async def _keys(conn, sql: str, *args) -> list[str]:
    return [str(r["k"]) for r in await conn.fetch(sql, *args)]


async def main(conn):
    h, tenant, clients = EMAIL_SHA256, CRM_TENANT_ID, list(CRM_TRAVELER_IDS)
    if not (HEX64.match(h) and UUID.match(tenant) and clients and all(UUID.match(c) for c in clients)):
        _say("FAIL a constant is not filled in: EMAIL_SHA256, CRM_TENANT_ID and CRM_TRAVELER_IDS")
        return 1
    _say(f"subject email_sha256={h[:8]}... crm_tenant={tenant} crm_clients={len(clients)}")
    vis = await conn.fetchrow(VISIBLE)
    ten = await conn.fetchrow(TENANT, tenant)
    _say(f"visibility tripplanner.sessions={vis['sessions']} tripplanner.outbox={vis['outbox']}"
         f" booking.trip_cases={vis['cases']} (0 = blind: the zeros below prove nothing)")
    _say(f"tenant rows={ten['n']} pilot={ten['pilot']} canary={ten['canary']}")

    sizes, by_address = [], {}
    for tag, sql in BY_ADDRESS.items():
        by_address[tag] = await _tag(conn, tag, sql, h)
    sizes += by_address.values()

    crm = {}
    async with conn.transaction():  # the master is a member of crm_owner: exactly this agency's rows
        await conn.execute(f"SET LOCAL app.tenant_id = '{tenant}'")
        agency = await conn.fetchval("SELECT count(*)::int FROM crm.tenant WHERE tenant_id = $1::uuid", tenant)
        _say(f"visibility crm.tenant={agency} (0 = blind)")
        for tag, sql in CRM.items():
            crm[tag] = await _tag(conn, tag, sql, clients)
        lead_keys = await _keys(conn, LEAD_KEYS, clients)
        refs = await _keys(conn, SOURCE_REFS, clients)
        bk_ids = await _keys(conn, BK_IDS, clients)
        hold_ids = await _keys(conn, HOLD_IDS, clients)
        shared = await conn.fetchval(CO_TRAVELLERS, clients)
        holds = await conn.fetchval(LEGAL_HOLDS, clients)
    sizes += crm.values()
    _say(f"crm_keys tp_leads={len(lead_keys)} source_refs={len(refs)} booking_ids={len(bk_ids)} holds={len(hold_ids)}")
    _say(f"crm_co_travellers={shared} (above 0: a trip is shared, not this person's alone: ask the tech lead)")
    _say(f"crm_legal_holds_active={holds} (above 0: stop)")

    lead = {}
    for tag, sql in LEAD.items():
        lead[tag] = await _tag(conn, tag, sql, lead_keys)
    sizes += lead.values()
    n_cases = await _tag(conn, "bk_trip_cases_b2b", B2B_CASE, refs, bk_ids, hold_ids)
    cases = [str(r["id"]) for r in await conn.fetch(B2B_CASE, refs, bk_ids, hold_ids)]
    own = await conn.fetchrow(CASE_TENANTS, cases, tenant)
    _say(f"bk_case_agency rows={own['n']} of_this_agency={own['own']}")
    for tag, sql in CASE.items():
        sizes.append(await _tag(conn, tag, sql, cases))

    left = {tag: await conn.fetchval(sql, cases) for tag, sql in LEFT_CASE.items()}
    left["tp_lead_outbox"] = await conn.fetchval(LEFT_OUTBOX, lead_keys)
    left["tp_lead_trip_rows"] = lead["tp_lead_trip_drafts"] + lead["tp_lead_trip_events"]
    left["by_address"] = sum(by_address.values())
    for tag, n in left.items():
        _say(f"LEFT {tag}={n}")
    _say(f"cis_data_erasure_jobs_holding_hash={await conn.fetchval(CIS_JOBS, h)}")

    checks = {
        "visible": min(vis["sessions"], vis["outbox"], vis["cases"], agency) > 0,
        "synthetic_tenant": ten["n"] == 1 and ten["pilot"] == 0 and ten["canary"] == 1,
        "crm_client": crm["crm_travelers"] == len(clients),
        "tp_chain": len(lead_keys) > 0 and lead["tp_lead_outbox"] == len(lead_keys),
        "bk_chain": n_cases > 0 and own["n"] == n_cases and own["own"] == n_cases,
        "one_person": shared == 0,
        "no_legal_hold": holds == 0,
        "small_tags": max(sizes) <= MAX_IDS,
    }
    ok = all(checks.values())
    failed = ",".join(k for k, v in checks.items() if not v) or "-"
    erased = "YES" if sum(left.values()) == 0 else "NO"
    _say(f"verdict lookup={'OK' if ok else 'CHECK'} erased={erased} failed={failed}")
    return 0 if ok else 1
