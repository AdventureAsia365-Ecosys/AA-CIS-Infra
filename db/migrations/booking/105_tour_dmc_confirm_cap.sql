-- Migration bk-105: AA-1438 — the bulk confirm cap of the suggested tour DMCs (the CIS tour-supplier link).
--
-- Owner: AA-Booking (key bk-NNN). AA-CIS-Infra Migration Sync copies it byte for byte to
-- db/migrations/booking/ and Migration Apply applies it on Dev as bk_owner once every job table is idle (root ADR
-- 0017a). Never run it from a laptop.
--
-- Why: CIS knows the AA supplier of most live tours (catalog.v_tour_supplier_v1, CIS 557, contract
-- catalog.tour_supplier.v1), but only one Booking trip plan names its operating DMC. Booking now suggests the DMC of
-- each plan from that link and staff confirm the suggestions in bulk (POST /booking/pricing/tour-dmc-suggestions/
-- confirm). How many plans one confirm may change is a limit an administrator sets on Pricing > Policy (tech lead
-- S279: every limit is a setting, versioned, maker-checker, audited), never a constant in code.
--
-- What:
--   1. booking.pricing_policy version 1 of one parameter (section prices, approved by the pricing group), made by the
--      migration ('seed:bk-105'), submitted and approved by another actor (the bk-050 pattern):
--        tour_dmc_confirm_max   500   the most trip plans one bulk confirm of suggested DMCs changes (1-2000); an
--                                     "every pending" confirm stops there and says how many are left
--      ON CONFLICT DO NOTHING: a key that already has a version 1 keeps it (the self-check then says so).
--   2. Register bk-105.
--
-- Class: contract (root ADR 0017 d3: config rows in an existing table).
-- MIG-4: shipped alone in a migration-only PR, applied on Dev, then the AA-1438 code PR raises readiness to it. The
-- running code reads no such key (policy_values ignores a key it does not list).
-- DM-6.1: no personal data (a number). DM-7.1: no new table.
-- Locks: row inserts only; lock_timeout 5s.
-- Re-runnable (the Integration Tests replay every file): ON CONFLICT DO NOTHING.
-- Number: bk-105 is the placeholder tools/github/mig_number.py numbers at ship (owner main max + 1).
-- Undo (a later bk- file, after the code is reverted): DELETE the seed:bk-105 policy events and version, DELETE the
-- bk-105 row of shared.schema_versions.

BEGIN;

SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '1min';

DO $$
BEGIN
    IF current_user <> 'bk_owner' THEN
        RAISE EXCEPTION 'bk-105: expected to run as bk_owner (live owner of schema booking), running as %',
            current_user;
    END IF;
    IF to_regclass('booking.pricing_policy') IS NULL THEN
        RAISE EXCEPTION 'bk-105: needs the pricing policy (bk-050) first';
    END IF;
    IF EXISTS (SELECT 1 FROM shared.schema_versions
                WHERE version = 'bk-105' AND description NOT LIKE 'AA-1438:%') THEN
        RAISE EXCEPTION 'bk-105: the key is already held by another migration (not AA-1438): renumber one';
    END IF;
END $$;

-- ── 1. The setting, version 1 ────────────────────────────────────────────────────────────────────────────────────

INSERT INTO booking.pricing_policy (id, param_key, version_no, value, unit, effective_from, reason, created_by)
VALUES
    ('00000000-0000-4000-8000-0000b1438010', 'tour_dmc_confirm_max', 1, '500'::jsonb, 'tours', DATE '2026-01-01',
     'AA-1438: one bulk confirm of the suggested tour DMCs changes at most this many trip plans.',
     'seed:bk-105')
ON CONFLICT DO NOTHING;

INSERT INTO booking.pricing_policy_events (id, policy_id, maker, event, actor)
SELECT (substr(p.id::text, 1, 35) || '1')::uuid, p.id, p.created_by, 'submitted', p.created_by
FROM booking.pricing_policy p
WHERE p.created_by = 'seed:bk-105' AND p.version_no = 1
ON CONFLICT DO NOTHING;

INSERT INTO booking.pricing_policy_events (id, policy_id, maker, event, actor)
SELECT (substr(p.id::text, 1, 35) || '2')::uuid, p.id, p.created_by, 'approved',
       'tech lead S317 (tour DMC suggestions: seeded default, editable on Pricing > Policy)'
FROM booking.pricing_policy p
WHERE p.created_by = 'seed:bk-105' AND p.version_no = 1
ON CONFLICT DO NOTHING;

-- ── Self-check ───────────────────────────────────────────────────────────────────────────────────────────────────

DO $$
BEGIN
    IF NOT EXISTS (SELECT 1
                     FROM booking.pricing_policy p
                     JOIN booking.pricing_policy_events a ON a.policy_id = p.id AND a.event = 'approved'
                    WHERE p.version_no = 1 AND p.param_key = 'tour_dmc_confirm_max') THEN
        RAISE EXCEPTION 'bk-105: tour_dmc_confirm_max has no approved version 1'
            USING HINT = 'The key already had a version 1 made by someone else; the seed must not overwrite it.';
    END IF;
END
$$;

INSERT INTO shared.schema_versions (version, applied_at, description)
VALUES ('bk-105', now(), 'AA-1438: parameter tour_dmc_confirm_max (bulk confirm cap of the suggested tour DMCs)')
ON CONFLICT (version) DO NOTHING;

COMMIT;
