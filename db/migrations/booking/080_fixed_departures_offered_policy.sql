-- Migration bk-080: AA-1356 (S302; Jira PR-33 rule R1 "AA tours are FIT: no group price, no quantity conditions") —
-- the switch that offers AA's fixed departures to agencies, as a pricing policy parameter (Pricing > Policy, section
-- departures), seeded off.
--
-- Owner: AA-Booking (key bk-NNN). AA-CIS-Infra Migration Sync copies it byte for byte to
-- db/migrations/booking/080_fixed_departures_offered_policy.sql and Migration Apply applies it on Dev as bk_owner once
-- every job table is idle (root ADR 0017a). Never run it from a laptop.
--
-- Why: PR-33 R1 sells every AA tour as a private (FIT) tour. A fixed departure is a shared-group product (seats, a
-- minimum to operate, a go / cancel day), so the B2B catalog stops offering it: GET /products answers
-- has_fixed_departures false, GET /departures lists none and a quote or hold line that names a departure is refused.
-- The departure code stays (staff pages, existing holds), dormant behind this switch, so the business can offer fixed
-- departures again without a release (business owner question 2 of the S302 gap analysis, default "no" in the B2B
-- pilot). The tech lead's rule (S279) makes such a switch an admin-edited parameter, never a code literal or an env var.
-- Key, type and approver group: backend/app/pricing/policy_params.py (boolean, section departures, approved by the
-- pricing group). The code PR that follows reads it (readiness bk-080).
--
-- What: one version 1 of b2b_fixed_departures_offered = false, made by the migration ('seed:bk-080'), submitted and
-- approved by another actor.
-- Class: contract (root ADR 0017 d3): config rows into existing tables. Migration-only PR first (MIG-4), then the code
-- PR raises readiness to bk-080. On Dev: Infra Migration Apply once every job table is idle (root ADR 0017a). The
-- running code before the code PR does not read this key (app.pricing.policy_values ignores a key the code does not
-- know), so nothing changes here.
-- The parameters the code PR retires (the party size quoted on request, the default free place per N travellers, the
-- group deposit and its due days) keep their rows as history; the code no longer lists or reads them.
-- DM-6.1: no personal data (policy values). DM-7.1: no new table.
-- Locks: row inserts only; lock_timeout 5s.
-- Re-runnable (the Integration Tests replay every file): ON CONFLICT DO NOTHING.
-- Number: owner main max + 1 (bk-079 on main). If it moves, renumber: file name, this header, the post-check, the
-- registration, the ids (…b80000…) and the tests that name it (git grep '080_' and 'bk-080').
-- Undo (a later bk- file, after the code is reverted): DELETE the seed:bk-080 events, then the version.

BEGIN;

SET LOCAL lock_timeout = '5s';

-- ── 1. The parameter, version 1 (off) ────────────────────────────────────────────────────────────────────────────

INSERT INTO booking.pricing_policy (id, param_key, version_no, value, unit, effective_from, reason, created_by)
VALUES
    ('00000000-0000-4000-8000-0000b8000000', 'b2b_fixed_departures_offered', 1, 'false'::jsonb, NULL,
     DATE '2026-01-01',
     'PR-33 R1: AA tours are sold as private (FIT) tours; fixed departures are not offered to agencies.',
     'seed:bk-080')
ON CONFLICT DO NOTHING;

INSERT INTO booking.pricing_policy_events (id, policy_id, maker, event, actor)
SELECT (substr(p.id::text, 1, 35) || '1')::uuid, p.id, p.created_by, 'submitted', p.created_by
FROM booking.pricing_policy p
WHERE p.created_by = 'seed:bk-080' AND p.version_no = 1
ON CONFLICT DO NOTHING;

INSERT INTO booking.pricing_policy_events (id, policy_id, maker, event, actor)
SELECT (substr(p.id::text, 1, 35) || '2')::uuid, p.id, p.created_by, 'approved',
       'tech lead S302 (PR-33 R1, FIT only; business owner question 2 default)'
FROM booking.pricing_policy p
WHERE p.created_by = 'seed:bk-080' AND p.version_no = 1
ON CONFLICT DO NOTHING;

-- ── 2. Post-check: the parameter has an approved version 1 ───────────────────────────────────────────────────────

DO $$
DECLARE
    n integer;
BEGIN
    SELECT count(*) INTO n
    FROM booking.pricing_policy p
    JOIN booking.pricing_policy_events a ON a.policy_id = p.id AND a.event = 'approved'
    WHERE p.version_no = 1 AND p.param_key IN ('b2b_fixed_departures_offered');
    IF n <> 1 THEN
        RAISE EXCEPTION 'bk-080: % approved version 1 of b2b_fixed_departures_offered (1 expected)', n
            USING HINT = 'The key already had a version 1 made by someone else; the seed must not overwrite it.';
    END IF;
END
$$;

INSERT INTO shared.schema_versions (version, applied_at, description)
VALUES ('bk-080', now(), 'AA-1356: b2b_fixed_departures_offered (fixed departures offered to agencies) as a pricing policy parameter, seeded off')
ON CONFLICT (version) DO NOTHING;

COMMIT;
