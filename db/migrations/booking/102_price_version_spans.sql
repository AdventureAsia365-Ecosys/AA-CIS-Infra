-- Migration bk-102: AA-1446 — tour price versions up to two years, each typed range at most one year, and
-- reminders before a version ends: the four settings, and the season range table bound made technical.
--
-- Owner: AA-Booking (key bk-NNN). AA-CIS-Infra Migration Sync copies it byte for byte to
-- db/migrations/booking/ and Migration Apply applies it on Dev as bk_owner once every job table is idle (root ADR
-- 0017a). Never run it from a laptop.
--
-- Why: the business owner asked (18/12/2026) that one tour price version covers up to two years of supplier prices
-- that repeat by month or season, each date range typed in staying at most one year, and that the pricing staff are
-- reminded before a version runs out. Tech lead 18/12: the three numbers are settings an administrator changes on
-- Pricing > Policy (the Booking settings registry: versioned, maker-checker, audited), never constants in code; a
-- table keeps only a technical upper bound against broken data. Today a season range is held to one year by its
-- table CHECK (bk-055: date_to - date_from <= 366), which would overrule a longer setting.
--
-- What:
--   1. booking.pricing_policy version 1 of four parameters (section prices, approved by the pricing group), made by
--      the migration ('seed:bk-102'), submitted and approved by another actor (the bk-050 pattern):
--        price_version_max_years      2          the longest travel window of a price version, in years (1-5)
--        price_range_max_years        1          the longest typed range (a version's price row, a season range)
--        price_version_reminder_days  [7,30,60]  days before a version's last travel day it is reminded, once each
--        price_version_reminder_mail_roles  ["admin","contracting"]  the staff roles mailed at each step (the
--                                     built-in roles that make price versions; a business option list, review S315)
--      ON CONFLICT DO NOTHING: a key that already has a version 1 keeps it (the self-check then says so).
--   2. booking.season_ranges CHECK season_ranges_dates_chk: the fixed-date bound becomes technical, at most 3660 days
--      (ten years, above the largest value the code accepts for price_range_max_years); everything else unchanged.
--      Every existing row (at most 366 days) still passes. The code refuses a range longer than the setting.
--   3. Register bk-102.
--
-- Class: contract (root ADR 0017 d3: config rows and a replaced CHECK on an existing table).
-- MIG-4: shipped alone in a migration-only PR, applied on Dev, then the AA-1446 code PR raises readiness to it. The
-- running code reads none of the four keys (policy_values ignores a key it does not list) and still refuses a
-- season range over one year itself.
-- DM-6.1: no personal data (numbers). DM-7.1: no new table.
-- Locks: ACCESS EXCLUSIVE, briefly, on booking.season_ranges (a few rows; the CHECK validates them); lock_timeout 5s.
-- Re-runnable (the Integration Tests replay every file): ON CONFLICT DO NOTHING, DROP CONSTRAINT IF EXISTS + ADD.
-- Number: bk-102 is the placeholder tools/github/mig_number.py numbers at ship (owner main max + 1).
-- Undo (a later bk- file, after the code is reverted): restore the bk-055 season_ranges_dates_chk (366 days; only once
-- no range is longer), DELETE the seed:bk-102 policy events and versions, DELETE the bk-102 row of
-- shared.schema_versions.

BEGIN;

SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '1min';

DO $$
BEGIN
    IF current_user <> 'bk_owner' THEN
        RAISE EXCEPTION 'bk-102: expected to run as bk_owner (live owner of schema booking), running as %',
            current_user;
    END IF;
    IF to_regclass('booking.pricing_policy') IS NULL THEN
        RAISE EXCEPTION 'bk-102: needs the pricing policy (bk-050) first';
    END IF;
    IF to_regclass('booking.season_ranges') IS NULL THEN
        RAISE EXCEPTION 'bk-102: needs the season calendars (bk-055) first';
    END IF;
    IF EXISTS (SELECT 1 FROM shared.schema_versions
                WHERE version = 'bk-102' AND description NOT LIKE 'AA-1446:%') THEN
        RAISE EXCEPTION 'bk-102: the key is already held by another migration (not AA-1446): renumber one';
    END IF;
END $$;

-- ── 1. The three settings, version 1 ─────────────────────────────────────────────────────────────────────────────

INSERT INTO booking.pricing_policy (id, param_key, version_no, value, unit, effective_from, reason, created_by)
VALUES
    ('00000000-0000-4000-8000-0000b1446010', 'price_version_max_years', 1, '2'::jsonb, 'years', DATE '2026-01-01',
     'AA-1446 (business owner 18/12): one tour price version may cover up to two years of travel dates.',
     'seed:bk-102'),
    ('00000000-0000-4000-8000-0000b1446020', 'price_range_max_years', 1, '1'::jsonb, 'years', DATE '2026-01-01',
     'AA-1446 (business owner 18/12): each date range typed in (a price row, a season range) stays at most one year.',
     'seed:bk-102'),
    ('00000000-0000-4000-8000-0000b1446030', 'price_version_reminder_days', 1, '[7, 30, 60]'::jsonb, 'days',
     DATE '2026-01-01',
     'AA-1446 (business owner 18/12): remind the pricing staff 60, 30 and 7 days before a price version ends.',
     'seed:bk-102'),
    ('00000000-0000-4000-8000-0000b1446040', 'price_version_reminder_mail_roles', 1, '["admin", "contracting"]'::jsonb,
     NULL, DATE '2026-01-01',
     'AA-1446: the staff roles mailed before a price version ends, seeded to the roles that make price versions.',
     'seed:bk-102')
ON CONFLICT DO NOTHING;

INSERT INTO booking.pricing_policy_events (id, policy_id, maker, event, actor)
SELECT (substr(p.id::text, 1, 35) || '1')::uuid, p.id, p.created_by, 'submitted', p.created_by
FROM booking.pricing_policy p
WHERE p.created_by = 'seed:bk-102' AND p.version_no = 1
ON CONFLICT DO NOTHING;

INSERT INTO booking.pricing_policy_events (id, policy_id, maker, event, actor)
SELECT (substr(p.id::text, 1, 35) || '2')::uuid, p.id, p.created_by, 'approved',
       'tech lead 18/12 (price version spans and end reminders: seeded defaults, editable on Pricing > Policy)'
FROM booking.pricing_policy p
WHERE p.created_by = 'seed:bk-102' AND p.version_no = 1
ON CONFLICT DO NOTHING;

-- ── 2. The season range bound becomes technical ─────────────────────────────────────────────────────────────────

ALTER TABLE booking.season_ranges DROP CONSTRAINT IF EXISTS season_ranges_dates_chk;
ALTER TABLE booking.season_ranges ADD CONSTRAINT season_ranges_dates_chk CHECK (
    (date_from IS NOT NULL AND date_to IS NOT NULL AND date_to > date_from AND date_to - date_from <= 3660
     AND holiday_country IS NULL AND holiday_code IS NULL AND days_before = 0 AND days_after = 0)
    OR (date_from IS NULL AND date_to IS NULL AND kind = 'season' AND season_code = 'festive'
        AND holiday_country ~ '^[A-Z]{2}$' AND holiday_code ~ '^[a-z][a-z0-9_]{1,39}$'
        AND days_before BETWEEN 0 AND 60 AND days_after BETWEEN 0 AND 60));

-- ── Self-check ───────────────────────────────────────────────────────────────────────────────────────────────────

DO $$
DECLARE
    n integer;
BEGIN
    SELECT count(DISTINCT p.param_key) INTO n
      FROM booking.pricing_policy p
      JOIN booking.pricing_policy_events a ON a.policy_id = p.id AND a.event = 'approved'
     WHERE p.version_no = 1
       AND p.param_key IN ('price_version_max_years', 'price_range_max_years', 'price_version_reminder_days',
                           'price_version_reminder_mail_roles');
    IF n <> 4 THEN
        RAISE EXCEPTION 'bk-102: % of the 4 seeded parameters have an approved version 1', n
            USING HINT = 'The key already had a version 1 made by someone else; the seed must not overwrite it.';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_constraint c
                    WHERE c.conrelid = 'booking.season_ranges'::regclass AND c.conname = 'season_ranges_dates_chk'
                      AND c.convalidated AND pg_get_constraintdef(c.oid) LIKE '%3660%') THEN
        RAISE EXCEPTION 'bk-102: season_ranges_dates_chk is not the validated ten-year technical bound';
    END IF;
END
$$;

INSERT INTO shared.schema_versions (version, applied_at, description)
VALUES ('bk-102', now(), 'AA-1446: parameters price_version_max_years, price_range_max_years, price_version_reminder_days and price_version_reminder_mail_roles, season_ranges_dates_chk bound made technical (ten years)')
ON CONFLICT (version) DO NOTHING;

COMMIT;
