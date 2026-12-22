-- Migration bk-106: AA-1471 (S319) — the pilot rehearsal set: the trip plans the E2E pricing maker may price, and
-- the most plans the set may hold.
--
-- Owner: AA-Booking (key bk-NNN). AA-CIS-Infra Migration Sync copies it byte for byte to db/migrations/booking/ and
-- Migration Apply applies it on Dev as bk_owner once every job table is idle (root ADR 0017a). Never run it from a
-- laptop.
--
-- Why: the pilot rehearsal needs sellable tours from the list the business owner chose, and only a few SYNTHETIC tours
-- exist. The tech lead opened a narrow exception (S318, root ADR 0006a A10e-13): the Dev-only E2E pricing maker may set
-- simulated prices on the trip plans of this set. It ends before the pilot data date.
--
-- What:
--   1. One booking.settings row, key 'rehearsal_set': {"plan_ids": [<booking.trip_plans.id>, ...]}, seeded empty. The
--      app writes it only from PUT /booking/rehearsal-set (capability staff.admin: the admin role only, never a custom
--      role), with one booking.audit_logs row (who, why, before, after) in the same transaction.
--   2. CHECK settings_rehearsal_set_shape_chk: exactly the key plan_ids, an array of at most 100 lower-case UUIDs (the
--      technical bound; the number in force is the parameter of point 4). Other keys are unaffected.
--   3. The trigger settings_update_guard (bk-093, bk-101) lets role booking change the 'rehearsal_set' row too (still
--      never a key, never another row).
--   4. booking.pricing_policy version 1 of one parameter (section prices, approved by the pricing group), made by the
--      migration ('seed:bk-106'), submitted and approved by another actor (the bk-050 pattern):
--        rehearsal_set_max   50   the most trip plans the rehearsal set may hold (1-100)
--      ON CONFLICT DO NOTHING: a key that already has a version 1 keeps it (the self-check then says so).
--   5. Register bk-106.
--
-- Class: contract (root ADR 0017 d3: config rows, a CHECK and a trigger function change on existing tables).
-- MIG-4: shipped alone in a migration-only PR, applied on Dev, then the AA-1471 code PR raises readiness to it. The
-- running code reads neither the row nor the key; the new code reads a missing row as an empty set.
-- DM-6.1: no personal data (trip plan ids and a number). DM-7.1: no new table.
-- Locks: ACCESS EXCLUSIVE, briefly, on booking.settings (a handful of rows; the CHECK validates them); lock_timeout 5s.
-- Re-runnable (the Integration Tests replay every file): ON CONFLICT DO NOTHING, DROP ... IF EXISTS + ADD, CREATE OR
-- REPLACE FUNCTION.
-- Number: the next free one on main; tools/github/mig_number.py renumbers it at ship if another file takes it first.
-- Undo (a later bk- file, after the code is reverted): restore the bk-101 body of booking.settings_update_guard(),
-- DROP CONSTRAINT settings_rehearsal_set_shape_chk, DELETE the 'rehearsal_set' row and the seed policy version.

BEGIN;

SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '1min';

DO $$
BEGIN
    IF current_user <> 'bk_owner' THEN
        RAISE EXCEPTION 'bk-106: expected to run as bk_owner (live owner of schema booking), running as %',
            current_user;
    END IF;
    IF to_regclass('booking.pricing_policy') IS NULL THEN
        RAISE EXCEPTION 'bk-106: needs the pricing policy (bk-050) first';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM shared.schema_versions WHERE version = 'bk-101') THEN
        RAISE EXCEPTION 'bk-106: needs bk-101 (the settings_update_guard body it replaces) first';
    END IF;
    IF EXISTS (SELECT 1 FROM shared.schema_versions
                WHERE version = 'bk-106' AND description NOT LIKE 'AA-1471:%') THEN
        RAISE EXCEPTION 'bk-106: the key is already held by another migration (not AA-1471): renumber one';
    END IF;
END $$;

-- ── 1. The row ──────────────────────────────────────────────────────────────────────────────────────────────────
INSERT INTO booking.settings (key, value, description)
VALUES (
    'rehearsal_set',
    '{"plan_ids": []}'::jsonb,
    'Pilot rehearsal set (AA-1471): the trip plans whose prices the Dev-only E2E pricing maker may simulate, chosen by '
    'an administrator (PUT /booking/rehearsal-set). Emptied before the pilot data date.'
)
ON CONFLICT (key) DO NOTHING;

-- ── 2. The shape of the row ─────────────────────────────────────────────────────────────────────────────────────
ALTER TABLE booking.settings DROP CONSTRAINT IF EXISTS settings_rehearsal_set_shape_chk;
ALTER TABLE booking.settings ADD CONSTRAINT settings_rehearsal_set_shape_chk CHECK (
    key <> 'rehearsal_set' OR coalesce(
        jsonb_typeof(value) = 'object'
        AND value - 'plan_ids' = '{}'::jsonb
        AND jsonb_typeof(value -> 'plan_ids') = 'array'
        AND NOT jsonb_path_exists(value, '$.plan_ids[100]')
        -- lax mode unwraps arrays in a filter but never for type(): so type() is asked of each element
        AND NOT jsonb_path_exists(value, '$.plan_ids[*].type() ? (@ != "string")')
        AND NOT jsonb_path_exists(
            value,
            '$.plan_ids[*] ? (@.type() == "string" && !(@ like_regex "^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$"))'
        ),
        false
    )
);

-- ── 3. The app may change the workqueue, role_tabs and rehearsal_set rows only ──────────────────────────────────
CREATE OR REPLACE FUNCTION booking.settings_update_guard() RETURNS trigger
    LANGUAGE plpgsql
    SET search_path = pg_catalog, booking
AS $fn$
BEGIN
    -- bk-093: role booking (the app) may change the 'workqueue' row only, never its key; bk-101 (AA-1432) adds the
    -- 'role_tabs' row, bk-106 (AA-1471) the 'rehearsal_set' row. Every other row stays read-only to the app (the
    -- owner's migrations are not limited here).
    IF current_user = 'booking'
       AND (OLD.key IS DISTINCT FROM NEW.key OR OLD.key NOT IN ('workqueue', 'role_tabs', 'rehearsal_set')) THEN
        RAISE EXCEPTION
            'booking.settings: role booking may change the workqueue, role_tabs and rehearsal_set rows only (bk-106)'
            USING ERRCODE = '42501';
    END IF;
    RETURN NEW;
END
$fn$;

-- ── 4. The cap, version 1 ───────────────────────────────────────────────────────────────────────────────────────
INSERT INTO booking.pricing_policy (id, param_key, version_no, value, unit, effective_from, reason, created_by)
VALUES
    ('00000000-0000-4000-8000-0000b1471010', 'rehearsal_set_max', 1, '50'::jsonb, 'tours', DATE '2026-01-01',
     'AA-1471: the business owner chooses 30 to 50 pilot tours; the rehearsal exception never covers more.',
     'seed:bk-106')
ON CONFLICT DO NOTHING;

INSERT INTO booking.pricing_policy_events (id, policy_id, maker, event, actor)
SELECT (substr(p.id::text, 1, 35) || '1')::uuid, p.id, p.created_by, 'submitted', p.created_by
FROM booking.pricing_policy p
WHERE p.created_by = 'seed:bk-106' AND p.version_no = 1
ON CONFLICT DO NOTHING;

INSERT INTO booking.pricing_policy_events (id, policy_id, maker, event, actor)
SELECT (substr(p.id::text, 1, 35) || '2')::uuid, p.id, p.created_by, 'approved',
       'tech lead S318 (pilot rehearsal set: at most 50 tours, editable on Pricing > Policy)'
FROM booking.pricing_policy p
WHERE p.created_by = 'seed:bk-106' AND p.version_no = 1
ON CONFLICT DO NOTHING;

-- ── 5. Self-check and registration ──────────────────────────────────────────────────────────────────────────────
DO $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM booking.settings WHERE key = 'rehearsal_set' AND value ? 'plan_ids') THEN
        RAISE EXCEPTION 'bk-106: the rehearsal_set settings row is missing';
    END IF;
    IF NOT EXISTS (SELECT 1
                     FROM booking.pricing_policy p
                     JOIN booking.pricing_policy_events a ON a.policy_id = p.id AND a.event = 'approved'
                    WHERE p.version_no = 1 AND p.param_key = 'rehearsal_set_max') THEN
        RAISE EXCEPTION 'bk-106: rehearsal_set_max has no approved version 1'
            USING HINT = 'The key already had a version 1 made by someone else; the seed must not overwrite it.';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_trigger WHERE tgname = 'settings_update_guard'
                    AND tgrelid = 'booking.settings'::regclass AND NOT tgisinternal) THEN
        RAISE EXCEPTION 'bk-106: the settings_update_guard trigger (bk-093) is missing';
    END IF;
END
$$;

INSERT INTO shared.schema_versions (version, applied_at, description)
VALUES ('bk-106', now(),
        'AA-1471: settings row rehearsal_set (the pilot rehearsal set) and parameter rehearsal_set_max')
ON CONFLICT (version) DO NOTHING;

COMMIT;
