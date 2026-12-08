-- Migration bk-093: AA-1389 (S308; root ADR 0025 decision 6.7, threat T17) — the switch and the limits of the Booking
-- serve route of the cross-app open-item counts, GET /booking/workqueue/v1/counts: one dedicated settings row.
--
-- Owner: AA-Booking (key bk-NNN). AA-CIS-Infra Migration Sync copies it byte for byte to
-- db/migrations/booking/093_workqueue_settings.sql and Migration Apply applies it on Dev as bk_owner once every job
-- table is idle (root ADR 0017a). Never run it from a laptop.
--
-- Why: the route answers the CIS and CRM Today relays with Booking counts (contract workqueue.counts.v1). ADR 0025 6.7:
-- its switch and limits are administrator-edited settings, never constants, and they live in "a dedicated workqueue
-- settings row, not the maker-checker pricing policy params": turning an edge OFF must be one action that applies at
-- once (no second approver, no effective_from), so the tech lead cuts it without a deploy. The pricing policy is
-- maker-checker with an effective date, which is right for prices and wrong for a kill switch.
--
-- What:
--   1. One booking.settings row, key 'workqueue', value
--        {"serve_enabled": true, "serve_per_minute": 30, "serve_per_client_per_minute": 300}
--      (on: Dev runs all six edges, ADR 0025 Note S308; 30 per person and minute, 300 per peer client and minute, per
--      ECS task). The app reads it (app/workqueue_settings.py) and clamps it whatever is stored.
--   2. CHECK settings_workqueue_shape_chk: the 'workqueue' row is exactly those three keys, a boolean and two whole
--      numbers within 1-120 and 10-3000 (the same bounds as the code; other keys are unaffected).
--   3. Role booking may UPDATE (value, updated_at) of booking.settings, and the trigger settings_update_guard refuses
--      role booking any row but 'workqueue' (the other rows stay read-only to the app, as since bk-005). The app writes
--      the row only from PUT /booking/workqueue-settings (capability workqueue.approve: the admin role only, never a
--      custom role) with one booking.audit_logs row in the same transaction (who, when, before, after).
--   4. Register bk-093.
--
-- Class: contract (root ADR 0017 d3: a config row, a CHECK, a column grant and a trigger on an existing table).
-- MIG-4: shipped alone in a migration-only PR, applied on Dev, then the AA-1389 code PR raises readiness to bk-093.
-- The running code does not read the row; the new code also treats a missing row as "off" (fail closed).
-- DM-6.1: no personal data (a switch and two numbers). DM-7.1: no new table.
-- Locks: ACCESS EXCLUSIVE, briefly, on booking.settings (a handful of rows; the CHECK validates them); lock_timeout 5s.
-- Re-runnable (the Integration Tests replay every file): ON CONFLICT DO NOTHING, DROP ... IF EXISTS + ADD / CREATE,
-- CREATE OR REPLACE FUNCTION, repeatable grants.
-- Number: bk-093 (bk-092 at lane time; bk-092 goes to the B2B desk custom role). If it moves, renumber: file name,
-- this header, the guard, the registration and the tests that name it (git grep '093_' and 'bk-093').
-- Undo (a later bk- file, after the code is reverted): DROP TRIGGER settings_update_guard, DROP FUNCTION
-- booking.settings_update_guard(), REVOKE UPDATE ON booking.settings FROM booking, DROP CONSTRAINT
-- settings_workqueue_shape_chk, DELETE the 'workqueue' row.

BEGIN;

SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '1min';

DO $$
BEGIN
    IF current_user <> 'bk_owner' THEN
        RAISE EXCEPTION 'bk-093: expected to run as bk_owner (live owner of schema booking), running as %', current_user;
    END IF;
    IF to_regclass('booking.settings') IS NULL THEN
        RAISE EXCEPTION 'bk-093: needs bk-005 (booking.settings) first';
    END IF;
    IF EXISTS (SELECT 1 FROM shared.schema_versions
                WHERE version = 'bk-093' AND description NOT LIKE 'AA-1389%') THEN
        RAISE EXCEPTION 'bk-093: the key bk-093 is already held by another migration (not AA-1389): renumber one';
    END IF;
END $$;

-- ── 1. The row ──────────────────────────────────────────────────────────────────────────────────────────────────
INSERT INTO booking.settings (key, value, description)
VALUES (
    'workqueue',
    '{"serve_enabled": true, "serve_per_minute": 30, "serve_per_client_per_minute": 300}'::jsonb,
    'Cross-app counts (root ADR 0025 decision 6): serve_enabled answers GET /booking/workqueue/v1/counts for the CIS '
    'and CRM Today; serve_per_minute (1-120) and serve_per_client_per_minute (10-3000) are the per person and per '
    'peer client limits a minute, per API task. Edited by an administrator on Settings > General > Cross-app counts.'
)
ON CONFLICT (key) DO NOTHING;

-- ── 2. The shape of the row ─────────────────────────────────────────────────────────────────────────────────────
ALTER TABLE booking.settings DROP CONSTRAINT IF EXISTS settings_workqueue_shape_chk;
ALTER TABLE booking.settings ADD CONSTRAINT settings_workqueue_shape_chk CHECK (
    key <> 'workqueue' OR (
        jsonb_typeof(value) = 'object'
        AND value - 'serve_enabled' - 'serve_per_minute' - 'serve_per_client_per_minute' = '{}'::jsonb
        AND jsonb_typeof(value -> 'serve_enabled') = 'boolean'
        AND CASE WHEN jsonb_typeof(value -> 'serve_per_minute') = 'number'
                 THEN (value ->> 'serve_per_minute')::numeric BETWEEN 1 AND 120
                      AND (value ->> 'serve_per_minute')::numeric = trunc((value ->> 'serve_per_minute')::numeric)
                 ELSE false END
        AND CASE WHEN jsonb_typeof(value -> 'serve_per_client_per_minute') = 'number'
                 THEN (value ->> 'serve_per_client_per_minute')::numeric BETWEEN 10 AND 3000
                      AND (value ->> 'serve_per_client_per_minute')::numeric
                          = trunc((value ->> 'serve_per_client_per_minute')::numeric)
                 ELSE false END
    )
);

-- ── 3. The app may change that one row only ─────────────────────────────────────────────────────────────────────
CREATE OR REPLACE FUNCTION booking.settings_update_guard() RETURNS trigger
    LANGUAGE plpgsql
    SET search_path = pg_catalog, booking
AS $fn$
BEGIN
    -- bk-093: role booking (the app) may change the 'workqueue' row only, never its key; every other row stays
    -- read-only to the app (the owner's migrations are not limited here).
    IF current_user = 'booking' AND (OLD.key IS DISTINCT FROM 'workqueue' OR NEW.key IS DISTINCT FROM OLD.key) THEN
        RAISE EXCEPTION 'booking.settings: role booking may change the workqueue row only (bk-093)'
            USING ERRCODE = '42501';
    END IF;
    RETURN NEW;
END
$fn$;

DROP TRIGGER IF EXISTS settings_update_guard ON booking.settings;
CREATE TRIGGER settings_update_guard
    BEFORE UPDATE ON booking.settings
    FOR EACH ROW EXECUTE FUNCTION booking.settings_update_guard();

GRANT UPDATE (value, updated_at) ON booking.settings TO booking;

-- ── 4. Post-check and registration ──────────────────────────────────────────────────────────────────────────────
DO $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM booking.settings WHERE key = 'workqueue') THEN
        RAISE EXCEPTION 'bk-093: the workqueue settings row is missing';
    END IF;
    IF NOT has_column_privilege('booking', 'booking.settings', 'value', 'UPDATE')
       OR has_column_privilege('booking', 'booking.settings', 'key', 'UPDATE') THEN
        RAISE EXCEPTION 'bk-093: role booking must update value and updated_at only';
    END IF;
END $$;

INSERT INTO shared.schema_versions (version, applied_at, description)
VALUES ('bk-093', now(), 'AA-1389: workqueue settings row (cross-app counts serve switch and limits), its shape CHECK and the app''s one-row update grant')
ON CONFLICT (version) DO NOTHING;

COMMIT;
