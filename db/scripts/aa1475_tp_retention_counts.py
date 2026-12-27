"""AA-1475: how many TripPlanner rows the proposed retention windows would reach (DRY RUN counts).

Dispatch: DB Migrate, mode=run-script, script=db/scripts/aa1475_tp_retention_counts.py. Prints counts only: no
id, no personal data. READ_ONLY = True: the session cannot write and the idle check only reports.
Windows are the proposal under decision: guest trips 90 days, sent trips 180, unused accounts 730, outbox 90.
Sent trips count from the last activity only; the number of trips that store an end date is printed beside it.
Guest = a session with no account and no stored contact. Sent trips are guest sent trips: those of signed-in travellers
go with the account. trips_distinct below trips_total means a trip has rows under two sessions. The outbox count is every
row the existing redaction job would reach, not only rows that hold personal data.
"""

READ_ONLY = True

QUERIES = (
    """WITH acts AS (
  SELECT id AS trip_id, session_id, updated_at AS ts, (status = 'sent') AS sent,
         (date_end IS NOT NULL) AS has_end FROM tripplanner.trip_drafts
  UNION ALL
  SELECT trip_id, session_id, created_at, (event_type = 'sent'), false FROM tripplanner.trip_events),
trips AS (
  SELECT a.trip_id, a.session_id, max(a.ts) AS last_at, bool_or(a.sent) AS sent, bool_or(a.has_end) AS has_end
    FROM acts a GROUP BY 1, 2),
j AS (SELECT t.*, s.customer_id, s.account_id
        FROM trips t JOIN tripplanner.sessions s ON s.id = t.session_id)
SELECT count(*) AS trips_total, count(DISTINCT trip_id) AS trips_distinct,
       count(*) FILTER (WHERE has_end) AS trips_with_end_date,
       count(*) FILTER (WHERE account_id IS NULL AND customer_id IS NULL AND NOT sent
         AND last_at < now() - interval '90 days') AS r8_unsent_trips_due,
       count(*) FILTER (WHERE account_id IS NULL AND sent
         AND last_at < now() - interval '180 days') AS r9_sent_trips_due
  FROM j""",
    """SELECT count(*) AS sessions_total,
       count(*) FILTER (WHERE s.expires_at IS NULL) AS sessions_no_expiry,
       count(*) FILTER (WHERE s.account_id IS NULL AND s.customer_id IS NULL
         AND s.created_at < now() - interval '90 days'
         AND NOT EXISTS (SELECT 1 FROM tripplanner.trip_drafts d
                          WHERE d.session_id = s.id AND d.updated_at >= now() - interval '90 days')
         AND NOT EXISTS (SELECT 1 FROM tripplanner.trip_events e WHERE e.session_id = s.id
                          AND (e.event_type = 'sent' OR e.created_at >= now() - interval '90 days'))
       ) AS r8_guest_sessions_due
  FROM tripplanner.sessions s""",
    """SELECT 'r9_customers' AS grp, count(*) AS total,
       count(*) FILTER (WHERE c.created_at < now() - interval '180 days' AND NOT EXISTS (
         SELECT 1 FROM tripplanner.sessions s WHERE s.customer_id = c.id
            AND (s.account_id IS NOT NULL
              OR s.created_at >= now() - interval '180 days'
              OR EXISTS (SELECT 1 FROM tripplanner.trip_drafts d WHERE d.session_id = s.id
                          AND d.updated_at >= now() - interval '180 days')
              OR EXISTS (SELECT 1 FROM tripplanner.trip_events e WHERE e.session_id = s.id
                          AND e.created_at >= now() - interval '180 days')))) AS due
  FROM tripplanner.customers c
UNION ALL
SELECT 'r10_accounts', count(*),
       count(*) FILTER (WHERE sub NOT LIKE 'erased:%'
         AND coalesce(last_sign_in_at, created_at) < now() - interval '730 days')
  FROM tripplanner.traveller_accounts
UNION ALL
SELECT 'r11_outbox', count(*),
       count(*) FILTER (WHERE redacted_at IS NULL AND created_at < now() - interval '90 days')
  FROM tripplanner.outbox""",
)


async def main(conn):
    async with conn.transaction(readonly=True):
        await conn.execute("SELECT set_config('app.tenant_scope', 'system', true)")
        for query in QUERIES:
            for row in await conn.fetch(query):
                print("SCRIPT " + " ".join(f"{key}={value}" for key, value in dict(row).items()), flush=True)
