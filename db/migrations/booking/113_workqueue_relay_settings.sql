-- Migration bk-113: AA-1390 (S327; root ADR 0025) — the switch and the limits of the Booking relay (Booking Today asking
-- the CIS and CRM serve routes for their open-item counts): five optional keys of the 'workqueue' settings row.
--
-- Owner: AA-Booking (key bk-NNN). AA-CIS-Infra Migration Sync copies it byte for byte to db/migrations/booking/ and
-- Migration Apply applies it on Dev as bk_owner once every job table is idle (root ADR 0017a). Never run it from a
-- laptop.
--
-- Why: bk-093 gave the serve side (GET /booking/workqueue/v1/counts) its switch and limits. The relay side needs its
-- own, in the same row, administrator-edited like them and never constants.
--
-- What:
--   1. CHECK settings_workqueue_shape_chk (bk-093) replaced. The 'workqueue' row still requires serve_enabled,
--      serve_per_minute (1-120) and serve_per_client_per_minute (10-3000), may also hold these five keys, and nothing
--      else:
--        relay_enabled        boolean
--        relay_fresh_s        whole number 10-300     seconds a relayed count is served without asking again
--        relay_stale_max_s    whole number 0-900      seconds an older count may still be shown when a source fails
--        relay_timeout_ms     whole number 500-3000   milliseconds the relay waits for one source
--        relay_max_parallel   whole number 1-32       relay calls in flight at once
--      The CHECK is wrapped in coalesce(..., false): under bk-093 a value without serve_enabled gave NULL and passed.
--   2. The row gains {"relay_enabled": true, "relay_fresh_s": 60, "relay_stale_max_s": 900, "relay_timeout_ms": 2000,
--      "relay_max_parallel": 8} UNDER the stored value (defaults || value): a stored value always wins.
--   3. Register bk-113.
-- booking.settings_update_guard() is not touched: its bk-106 body already lets role booking change this row.
--
-- Optional, and the relay code must default a missing key: the running code (app/workqueue_settings.py) saves the
-- three serve keys only, so until the relay code ships a save on Settings > General > Cross-app counts drops the five
-- relay keys. Mandatory keys would make that save fail.
--
-- Class: contract (root ADR 0017 d3: a CHECK and a config row change on an existing table). MIG-4: shipped alone in a
-- migration-only PR, applied on Dev, then the relay code PR raises readiness to it. The running code ignores the keys.
-- DM-6.1: no personal data (a switch and four numbers). DM-7.1: no new table.
-- Locks: ACCESS EXCLUSIVE, briefly, on booking.settings (a handful of rows; the CHECK validates them); lock_timeout 5s.
-- Re-runnable (the Integration Tests replay every file): DROP ... IF EXISTS + ADD, defaults || value, ON CONFLICT.
-- Number: the next free one on main; tools/github/mig_number.py renumbers it at ship if another file takes it first.
-- Undo (a later bk- file, after the relay code is reverted): take the five keys out of the row, then restore the
-- bk-093 CHECK and description.

BEGIN;

SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '1min';

DO $$
BEGIN
    IF current_user <> 'bk_owner' THEN
        RAISE EXCEPTION 'bk-113: expected to run as bk_owner (live owner of schema booking), running as %',
            current_user;
    END IF;
    IF NOT EXISTS (SELECT 1 FROM shared.schema_versions WHERE version = 'bk-106') THEN
        RAISE EXCEPTION 'bk-113: needs bk-106 (the settings_update_guard body in force) first';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM booking.settings WHERE key = 'workqueue') THEN
        RAISE EXCEPTION 'bk-113: the workqueue settings row (bk-093) is missing';
    END IF;
    IF EXISTS (SELECT 1 FROM shared.schema_versions
                WHERE version = 'bk-113' AND description NOT LIKE 'AA-1390:%') THEN
        RAISE EXCEPTION 'bk-113: the key is already held by another migration (not AA-1390): renumber one';
    END IF;
END $$;

-- ── 1. The shape of the row ─────────────────────────────────────────────────────────────────────────────────────
ALTER TABLE booking.settings DROP CONSTRAINT IF EXISTS settings_workqueue_shape_chk;
-- technical-bound: the clamps of an administrator-edited row (root ADR 0025 6.7); the values in force are the row itself
ALTER TABLE booking.settings ADD CONSTRAINT settings_workqueue_shape_chk CHECK (
    key <> 'workqueue' OR coalesce(
        jsonb_typeof(value) = 'object'
        AND value - ARRAY['serve_enabled', 'serve_per_minute', 'serve_per_client_per_minute', 'relay_enabled',
                          'relay_fresh_s', 'relay_stale_max_s', 'relay_timeout_ms', 'relay_max_parallel']
            = '{}'::jsonb
        -- the serve side (bk-093): required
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
        -- the relay side: each key optional (a JSON null is not a missing key: refused)
        AND (NOT value ? 'relay_enabled' OR jsonb_typeof(value -> 'relay_enabled') = 'boolean')
        AND CASE WHEN NOT value ? 'relay_fresh_s' THEN true
                 WHEN jsonb_typeof(value -> 'relay_fresh_s') = 'number'
                 THEN (value ->> 'relay_fresh_s')::numeric BETWEEN 10 AND 300
                      AND (value ->> 'relay_fresh_s')::numeric = trunc((value ->> 'relay_fresh_s')::numeric)
                 ELSE false END
        AND CASE WHEN NOT value ? 'relay_stale_max_s' THEN true
                 WHEN jsonb_typeof(value -> 'relay_stale_max_s') = 'number'
                 THEN (value ->> 'relay_stale_max_s')::numeric BETWEEN 0 AND 900
                      AND (value ->> 'relay_stale_max_s')::numeric = trunc((value ->> 'relay_stale_max_s')::numeric)
                 ELSE false END
        AND CASE WHEN NOT value ? 'relay_timeout_ms' THEN true
                 WHEN jsonb_typeof(value -> 'relay_timeout_ms') = 'number'
                 THEN (value ->> 'relay_timeout_ms')::numeric BETWEEN 500 AND 3000
                      AND (value ->> 'relay_timeout_ms')::numeric = trunc((value ->> 'relay_timeout_ms')::numeric)
                 ELSE false END
        AND CASE WHEN NOT value ? 'relay_max_parallel' THEN true
                 WHEN jsonb_typeof(value -> 'relay_max_parallel') = 'number'
                 THEN (value ->> 'relay_max_parallel')::numeric BETWEEN 1 AND 32
                      AND (value ->> 'relay_max_parallel')::numeric = trunc((value ->> 'relay_max_parallel')::numeric)
                 ELSE false END,
        false
    )
);

-- ── 2. The relay values, under whatever is stored ───────────────────────────────────────────────────────────────
-- updated_at stays: it says when an administrator last changed the row.
UPDATE booking.settings
   SET value = '{"relay_enabled": true, "relay_fresh_s": 60, "relay_stale_max_s": 900, "relay_timeout_ms": 2000,
                 "relay_max_parallel": 8}'::jsonb || value,
       description =
    'Cross-app counts (root ADR 0025 decision 6). Serve: serve_enabled answers GET /booking/workqueue/v1/counts for '
    'the CIS and CRM Today; serve_per_minute (1-120) and serve_per_client_per_minute (10-3000) are the per person and '
    'per peer client limits a minute, per API task. Relay (Booking Today asking CIS and CRM): relay_enabled, '
    'relay_fresh_s (10-300), relay_stale_max_s (0-900), relay_timeout_ms (500-3000), relay_max_parallel (1-32). '
    'Edited by an administrator on Settings > General > Cross-app counts.'
 WHERE key = 'workqueue';

-- ── 3. Post-check and registration ──────────────────────────────────────────────────────────────────────────────
DO $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM booking.settings
                    WHERE key = 'workqueue'
                      AND value ?& ARRAY['serve_enabled', 'serve_per_minute', 'serve_per_client_per_minute',
                                         'relay_enabled', 'relay_fresh_s', 'relay_stale_max_s', 'relay_timeout_ms',
                                         'relay_max_parallel']) THEN
        RAISE EXCEPTION 'bk-113: the workqueue row does not hold the three serve and the five relay keys';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_constraint
                    WHERE conrelid = 'booking.settings'::regclass AND conname = 'settings_workqueue_shape_chk'
                      AND convalidated) THEN
        RAISE EXCEPTION 'bk-113: settings_workqueue_shape_chk is missing or not validated';
    END IF;
END $$;

INSERT INTO shared.schema_versions (version, applied_at, description)
VALUES ('bk-113', now(),
        'AA-1390: workqueue settings row: five optional relay keys (switch and limits), its shape CHECK')
ON CONFLICT (version) DO NOTHING;

COMMIT;
