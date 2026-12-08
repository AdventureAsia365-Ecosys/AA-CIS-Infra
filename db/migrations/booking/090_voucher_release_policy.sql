-- Migration bk-090: AA-1355 (root ADR 0024 decision 13, tech lead S305) — the pricing policy parameter that says how
-- close to departure the agency gets its traveller vouchers.
--
-- Owner: AA-Booking (key bk-NNN). AA-CIS-Infra Migration Sync copies it byte for byte to
-- db/migrations/booking/090_voucher_release_policy.sql and Migration Apply applies it on Dev as bk_owner once every
-- job table is idle (root ADR 0017a). Never run it from a laptop.
--
-- Why: ADR 0024 decision 13 (data filter exception, traveller vouchers): "Vouchers are issued only once the booking is
-- fully paid and close to departure (a policy value, default 7 days before the first service), to limit booking around
-- AA." The B2B pipeline epic's pre-travel slice (AA-1363 scope 1) adds "and every line is confirmed". The code PR
-- (app.b2b.vouchers) gives the agency its vouchers only then; the day count is a policy value (tech lead S279: every
-- threshold is an admin-edited value, never a code literal), in Pricing > Policy, section "operations":
--   b2b_voucher_release_days_before  7  (days) the agency gets its traveller vouchers from the first service day less
--                                       this many days (and only once paid in full, every supplier confirmed).
-- Key, type, bounds (0 to 60) and approver group: backend/app/pricing/policy_params_supplier_requests.py (pricing).
--
-- What: one version 1, made by the migration ('seed:bk-090'), submitted and approved by another actor.
-- Class: contract (root ADR 0017 d3): config rows into existing tables. Migration-only PR first (MIG-4), then the code
-- PR raises readiness to bk-090. On Dev: Infra Migration Apply once every job table is idle (root ADR 0017a). The
-- running code before the code PR does not read this key (app.pricing.policy_values ignores a key the code does not
-- know), so nothing changes here.
-- DM-6.1: no personal data (a number of days). DM-7.1: no new table.
-- Locks: row inserts only; lock_timeout 5s.
-- Re-runnable (the Integration Tests replay every file): ON CONFLICT DO NOTHING.
-- Number: main max + 1 (bk-089 on main), so the booking migrations stay contiguous. If it moves, renumber: file name,
-- this header, the post-check, the registration, the ids (…b90000…) and the tests that name it (git grep '090_' and
-- 'bk-090').
-- Undo (a later bk- file, after the code is reverted): DELETE the seed:bk-090 events, then the version.

BEGIN;

SET LOCAL lock_timeout = '5s';

DO $$
BEGIN
    IF current_user <> 'bk_owner' THEN
        RAISE EXCEPTION 'bk-090: expected to run as bk_owner (live owner of schema booking), running as %', current_user;
    END IF;
    IF to_regclass('booking.pricing_policy') IS NULL OR to_regclass('booking.pricing_policy_events') IS NULL THEN
        RAISE EXCEPTION 'bk-090: needs bk-050 (pricing policy) first';
    END IF;
    IF EXISTS (SELECT 1 FROM shared.schema_versions
                WHERE version = 'bk-090' AND description NOT LIKE 'AA-1355:%') THEN
        RAISE EXCEPTION 'bk-090: the key bk-090 is already held by another migration (not AA-1355): renumber one';
    END IF;
END $$;

-- ── 1. The parameter, version 1 ──────────────────────────────────────────────────────────────────────────────────

INSERT INTO booking.pricing_policy (id, param_key, version_no, value, unit, effective_from, reason, created_by)
VALUES
    ('00000000-0000-4000-8000-0000b9000000', 'b2b_voucher_release_days_before', 1, '7'::jsonb, 'days',
     DATE '2026-01-01',
     'ADR 0024 decision 13: the agency gets its traveller vouchers 7 days before the first service, once paid in full.',
     'seed:bk-090')
ON CONFLICT DO NOTHING;

INSERT INTO booking.pricing_policy_events (id, policy_id, maker, event, actor)
SELECT (substr(p.id::text, 1, 35) || '1')::uuid, p.id, p.created_by, 'submitted', p.created_by
FROM booking.pricing_policy p
WHERE p.created_by = 'seed:bk-090' AND p.version_no = 1
ON CONFLICT DO NOTHING;

INSERT INTO booking.pricing_policy_events (id, policy_id, maker, event, actor)
SELECT (substr(p.id::text, 1, 35) || '2')::uuid, p.id, p.created_by, 'approved',
       'tech lead S305 (ADR 0024 decision 13: vouchers once fully paid, default 7 days before the first service)'
FROM booking.pricing_policy p
WHERE p.created_by = 'seed:bk-090' AND p.version_no = 1
ON CONFLICT DO NOTHING;

-- ── 2. Post-check: the parameter has an approved version 1 ───────────────────────────────────────────────────────

DO $$
DECLARE
    n integer;
BEGIN
    SELECT count(DISTINCT p.param_key) INTO n
    FROM booking.pricing_policy p
    JOIN booking.pricing_policy_events a ON a.policy_id = p.id AND a.event = 'approved'
    WHERE p.version_no = 1 AND p.param_key IN ('b2b_voucher_release_days_before');
    IF n <> 1 THEN
        RAISE EXCEPTION 'bk-090: % of the 1 seeded parameter has an approved version 1', n
            USING HINT = 'The key already had a version 1 made by someone else; the seed must not overwrite it.';
    END IF;
END
$$;

INSERT INTO shared.schema_versions (version, applied_at, description)
VALUES ('bk-090', now(), 'AA-1355: b2b_voucher_release_days_before, how close to departure the agency gets its traveller vouchers (ADR 0024 decision 13)')
ON CONFLICT (version) DO NOTHING;

COMMIT;
