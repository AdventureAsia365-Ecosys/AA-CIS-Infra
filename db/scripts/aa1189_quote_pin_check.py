"""AA-1189 D3 live proof (S300): the agency quotes of the SYNTHETIC hand-priced tour pin the price list version.

Read only. Dispatch: DB Migrate, mode=run-script, script=db/scripts/aa1189_quote_pin_check.py, after the E2E rehearsal
agency quoted the tour (CRM "Add AA item" on a rehearsal trip). The tour has no components, so Booking prices its line
from the published b2b row of the version (booking.b2b.v1 1.9 ``price_version_id`` / ``provisional``).

Output (ids, statuses, counts and the synthetic prices only; no personal data, no staff identity):
  SCRIPT plan id=<uuid> components=<n>
  SCRIPT version id=<uuid> no=<n> status=<status> source=<source> owner_self_approved=<t|f>
  SCRIPT quote_lines partner_quotes=<n> lines=<n> pinned=<n> pinned_to_version=<n> provisional=<n>
  SCRIPT line quote=<uuid> service_date=<date> availability=<a> b2b_price=<amount> price_version_id=<uuid|-> provisional=<t|f>
  SCRIPT verdict pinned=<true|false>
pinned: every quote line of the rehearsal agency on the plan names the version. Exit 1 when no line exists or one
line does not name it.
"""

READ_ONLY = True

TOUR_REF = "f63c3ce9-be66-457b-a3c4-e562a06c030a"  # SYNTHETIC hand price, Laos 4-day tour (no components)
VERSION_ID = "7104eff6-81e0-43d8-9b03-b39c6bd5081f"  # "SYNTHETIC S300 AA-1189 hand price (live proof)"
PARTNER_ID = "b47e17be-6e4a-4258-99f8-456f9ece7428"  # E2E Pilot Rehearsal Travel (synthetic agency)
SHOWN = 10

PLAN_SQL = """
SELECT p.id::text AS id,
       (SELECT count(*) FROM booking.trip_plan_components c WHERE c.trip_plan_id = p.id) AS components
  FROM booking.trip_plans p WHERE p.source_system = 'cis' AND p.source_id = $1
"""
VERSION_SQL = """
SELECT id::text AS id, version_no, status, source, owner_self_approved
  FROM booking.price_list_versions WHERE id = $1::uuid
"""
LINES_SQL = """
SELECT q.id::text AS quote_id, l.service_date, l.availability, l.b2b_price::text AS b2b_price,
       l.price_version_id::text AS price_version_id, l.provisional
  FROM booking.b2b_quote_lines l JOIN booking.b2b_quotes q ON q.id = l.quote_id
 WHERE q.partner_id = $1::uuid AND l.component_id = 'tp:' || $2
 ORDER BY q.created_at DESC
"""


async def main(conn):
    plan = await conn.fetchrow(PLAN_SQL, TOUR_REF)
    if plan is None:
        print("SCRIPT plan missing")
        return 1
    print(f"SCRIPT plan id={plan['id']} components={plan['components']}")
    version = await conn.fetchrow(VERSION_SQL, VERSION_ID)
    if version is None:
        print("SCRIPT version missing")
        return 1
    print(
        f"SCRIPT version id={version['id']} no={version['version_no']} status={version['status']}"
        f" source={version['source']} owner_self_approved={'t' if version['owner_self_approved'] else 'f'}"
    )
    lines = await conn.fetch(LINES_SQL, PARTNER_ID, plan["id"])
    pinned = [r for r in lines if r["price_version_id"]]
    to_version = [r for r in pinned if r["price_version_id"] == VERSION_ID]
    print(
        f"SCRIPT quote_lines partner_quotes={len({r['quote_id'] for r in lines})} lines={len(lines)}"
        f" pinned={len(pinned)} pinned_to_version={len(to_version)} provisional={sum(1 for r in lines if r['provisional'])}"
    )
    for r in lines[:SHOWN]:
        print(
            f"SCRIPT line quote={r['quote_id']} service_date={r['service_date']} availability={r['availability']}"
            f" b2b_price={r['b2b_price']} price_version_id={r['price_version_id'] or '-'}"
            f" provisional={'t' if r['provisional'] else 'f'}"
        )
    ok = bool(lines) and len(to_version) == len(lines)
    print(f"SCRIPT verdict pinned={'true' if ok else 'false'}")
    return 0 if ok else 1
