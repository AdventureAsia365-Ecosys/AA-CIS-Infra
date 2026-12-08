-- Migration bk-091: AA-1322 (B2B desk inbox, UI/UX audit of 01/12/2026 §7.4) — the pricing policy parameter that
-- says when an agency's hold counts as "ending soon" on the B2B desk inbox.
--
-- Owner: AA-Booking (key bk-NNN). AA-CIS-Infra Migration Sync copies it byte for byte to
-- db/migrations/booking/091_desk_hold_ends_soon_policy.sql and Migration Apply applies it on Dev as bk_owner once
-- every job table is idle (root ADR 0017a). Never run it from a laptop.
--
-- Why: the B2B desk inbox lists, in one place, every case where the next move is AA's and the agency waits. One row
-- kind is a live agency hold that ends soon (the agency loses its price and seats unless AA gets the open supplier
-- answers, or reminds the agency to confirm, before it ends). How soon is a policy choice (tech lead S279: every
-- threshold is an admin-edited value, never a code literal), so it is a parameter of Pricing > Policy, section "desk",
-- next to b2b_on_request_due_soon_hours:
--   b2b_desk_hold_ends_soon_hours  24  (hours) a live agency hold whose end is at most this far away is listed on the
--                                      B2B desk inbox as "Hold ends soon".
-- Key, type, bounds and approver group: backend/app/pricing/policy_params_supplier_requests.py (section desk, approved
-- by the pricing group like the on-request due-soon hours).
--
-- What: one version 1, made by the migration ('seed:bk-091'), submitted and approved by another actor.
-- Class: contract (root ADR 0017 d3): config rows into existing tables. Migration-only PR first (MIG-4), then the code
-- PR raises readiness to bk-091. On Dev: Infra Migration Apply once every job table is idle (root ADR 0017a). The
-- running code before the code PR does not read this key (app.pricing.policy_values ignores a key the code does not
-- know), so nothing changes here.
-- DM-6.1: no personal data (a number of hours). DM-7.1: no new table.
-- Locks: row inserts only; lock_timeout 5s.
-- Re-runnable (the Integration Tests replay every file): ON CONFLICT DO NOTHING.
-- Number: bk-091, right after bk-090 (the voucher migration of another S308 lane, merged first; bk-089 is on main).
-- Renumbered from bk-094 so the bk- keys stay contiguous. If it moves again, renumber: file name, this header, the
-- post-check, the registration, the ids (…b91000…) and the tests that name it (git grep '091_' and 'bk-091').
-- Undo (a later bk- file, after the code is reverted): DELETE the seed:bk-091 events, then the version.

BEGIN;

SET LOCAL lock_timeout = '5s';

-- ── 1. The parameter, version 1 ──────────────────────────────────────────────────────────────────────────────────

INSERT INTO booking.pricing_policy (id, param_key, version_no, value, unit, effective_from, reason, created_by)
VALUES
    ('00000000-0000-4000-8000-0000b9100000', 'b2b_desk_hold_ends_soon_hours', 1, '24'::jsonb, 'hours',
     DATE '2026-01-01',
     'UI/UX audit 01/12/2026: the B2B desk inbox lists a live agency hold that ends within 24 hours.',
     'seed:bk-091')
ON CONFLICT DO NOTHING;

INSERT INTO booking.pricing_policy_events (id, policy_id, maker, event, actor)
SELECT (substr(p.id::text, 1, 35) || '1')::uuid, p.id, p.created_by, 'submitted', p.created_by
FROM booking.pricing_policy p
WHERE p.created_by = 'seed:bk-091' AND p.version_no = 1
ON CONFLICT DO NOTHING;

INSERT INTO booking.pricing_policy_events (id, policy_id, maker, event, actor)
SELECT (substr(p.id::text, 1, 35) || '2')::uuid, p.id, p.created_by, 'approved',
       'tech lead S279 (thresholds rule: seeded defaults, editable on Pricing > Policy)'
FROM booking.pricing_policy p
WHERE p.created_by = 'seed:bk-091' AND p.version_no = 1
ON CONFLICT DO NOTHING;

-- ── 2. Post-check: the parameter has an approved version 1 ───────────────────────────────────────────────────────

DO $$
DECLARE
    n integer;
BEGIN
    SELECT count(DISTINCT p.param_key) INTO n
    FROM booking.pricing_policy p
    JOIN booking.pricing_policy_events a ON a.policy_id = p.id AND a.event = 'approved'
    WHERE p.version_no = 1 AND p.param_key IN ('b2b_desk_hold_ends_soon_hours');
    IF n <> 1 THEN
        RAISE EXCEPTION 'bk-091: % of the 1 seeded parameter has an approved version 1', n
            USING HINT = 'The key already had a version 1 made by someone else; the seed must not overwrite it.';
    END IF;
END
$$;

INSERT INTO shared.schema_versions (version, applied_at, description)
VALUES ('bk-091', now(), 'AA-1322: b2b_desk_hold_ends_soon_hours, when a live agency hold is listed as ending soon on the B2B desk inbox')
ON CONFLICT (version) DO NOTHING;

COMMIT;
