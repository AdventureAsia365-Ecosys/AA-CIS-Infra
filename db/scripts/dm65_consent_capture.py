"""DM-6.5 consent capture check (AA-886; AA-1046 B2C retirement; AA-1061 after Booking bk-076): consent value, time
and source in tripplanner.customers and in its hand-off to Booking (booking.inbox_events, inquiry.submitted).
Read-only; prints ids, booleans, timestamps and counts only (no name, email or phone).
Query text: AA-Ecosys docs/legal/consent-capture-query.md.

AA-1046 (root ADR 0019) retired the B2C half: Booking creates no traveller record and takes no consent of its own any
more. Booking bk-076 (AA-1061, applied on Dev 2026-11-29) dropped its customer master and the consent columns with it,
without an archive: the archive table it created holds the customer money rows only, which carry no consent. The
chain check reads every inquiry.submitted hand-off row, redacted or not: DM-6.6 redaction (Booking
app/retention/redact.py) keeps customer.customer_id, consent and consent_at, which is all the chain joins on and
compares; `handoffs_redacted` says how many of the checked rows were redacted. Only the test-inquiry trail (Q4)
needs unredacted rows, because it matches on the e-mail that redaction nulls. Booking pulls no new hand-off since the
intake was retired. Consent of an agency's travellers lives in crm.consent (RLS per tenant): the CRM part of the
page, not this master script.
"""

READ_ONLY = True

TEST_EMAIL_PATTERN = "aa886-consent-test%@example.com"

Q1 = """
SELECT 'tripplanner' AS app, 'tripplanner_form' AS source, contact_consent,
       (contact_consent_at IS NOT NULL) AS has_time, count(*) AS n
FROM tripplanner.customers GROUP BY 1, 2, 3, 4
ORDER BY 1, 2, 3, 4
"""

Q2 = """
SELECT 'tripplanner' AS app,
       count(*) FILTER (WHERE contact_consent AND contact_consent_at IS NULL) AS consent_without_time,
       count(*) FILTER (WHERE NOT contact_consent AND contact_consent_at IS NOT NULL) AS time_without_consent
FROM tripplanner.customers
"""

Q3 = """
SELECT count(DISTINCT t.id) AS tp_customers,
       count(DISTINCT t.id) FILTER (WHERE i.id IS NOT NULL) AS tp_customers_handed_off,
       count(i.id) AS handoffs,
       count(i.id) FILTER (WHERE i.redacted_at IS NOT NULL) AS handoffs_redacted,
       count(i.id) FILTER (WHERE (i.payload -> 'customer' ->> 'consent')::boolean
                                 IS DISTINCT FROM t.contact_consent) AS value_mismatch,
       count(i.id) FILTER (WHERE (i.payload -> 'customer' ->> 'consent_at')::timestamptz
                                 IS DISTINCT FROM t.contact_consent_at) AS time_mismatch,
       count(i.id) FILTER (WHERE i.source <> 'tripplanner') AS wrong_source
FROM tripplanner.customers t
LEFT JOIN booking.inbox_events i ON i.contract = 'inquiry.submitted'
     AND i.payload -> 'customer' ->> 'customer_id' = t.id::text
"""

Q4 = """
SELECT 'tripplanner.customers' AS step, t.id::text AS id, NULL::text AS source,
       t.contact_consent AS consent, t.contact_consent_at AS consent_at, t.created_at AS at
FROM tripplanner.customers t WHERE lower(t.email) LIKE $1
UNION ALL
SELECT 'booking.inbox_events', i.id::text, i.source,
       (i.payload -> 'customer' ->> 'consent')::boolean,
       (i.payload -> 'customer' ->> 'consent_at')::timestamptz, i.received_at
FROM booking.inbox_events i
WHERE i.contract = 'inquiry.submitted' AND i.redacted_at IS NULL
  AND lower(i.payload -> 'customer' ->> 'email') LIKE $1
ORDER BY at
"""


def _line(tag, row):
    print(f"SCRIPT {tag} " + " ".join(f"{k}={row[k]}" for k in row.keys()), flush=True)


async def main(conn):
    for row in await conn.fetch(Q1):
        _line("coverage", row)
    for row in await conn.fetch(Q2):
        _line("integrity", row)
    _line("chain", await conn.fetchrow(Q3))
    rows = await conn.fetch(Q4, TEST_EMAIL_PATTERN)
    print(f"SCRIPT test_inquiry rows={len(rows)}", flush=True)
    for row in rows:
        _line("test_inquiry", row)
