-- Migration bk-101: AA-1432 (S315) — which tabs of the staff admin each standard role sees: one settings row the
-- administrator edits.
--
-- Owner: AA-Booking (key bk-NNN). AA-CIS-Infra Migration Sync copies it byte for byte to
-- db/migrations/booking/101_role_tabs_settings.sql and Migration Apply applies it on Dev as bk_owner once every job
-- table is idle (root ADR 0017a). Never run it from a laptop.
--
-- Why: owner meeting 17/12/2026: one standard role per account (Admin, B2B desk, Product & operations), each role sees
-- only the tabs its work needs, nothing else is shown (not folded into "More"); administrators see every tab and set
-- which tabs a role sees. The capabilities (app/auth/staff.py PERMISSIONS) still decide what a role may do; this row
-- only narrows what the staff admin shows, so it can never grant a page the capabilities do not open.
--
-- What:
--   1. One booking.settings row, key 'role_tabs': a JSON object, role code -> the tab ids that role sees. Seeded for
--      the two standard roles below admin (admin sees every tab and is never in the row):
--        sales (shown as "B2B desk"): the B2B desk, agency bookings, trip cases, proposals, departures, trip checks,
--          the pricing calculator and trip plans;
--        contracting ("Product & operations"): supplier bills, costs & profit, departures, trip checks, suppliers,
--          hotels, services, stop-sales, add-ons, every pricing page and the three catalog pages.
--      Each list is in sidebar order (the app keeps that order whatever is stored).
--      A tab id is the staff admin path without its leading slash ('b2b-desk', 'pricing/rules'). The app keeps the
--      list of known tabs (app/role_tabs.py) and drops an unknown id; a role missing from the row follows its
--      capabilities only. Today, Notifications, Settings and one's own profile are always shown (not tabs).
--   2. CHECK settings_role_tabs_shape_chk: the 'role_tabs' row is an object whose keys are non-admin built-in role
--      codes and whose values are arrays of tab-id strings (other keys are unaffected).
--   3. The trigger settings_update_guard (bk-093) now lets role booking change the 'role_tabs' row too (still never a
--      key, never another row). The app writes it only from PUT /booking/role-tabs (capability staff.admin: the admin
--      role only, never a custom role) with one booking.audit_logs row in the same transaction.
--   4. Register bk-101.
--
-- Class: contract (root ADR 0017 d3: a config row, a CHECK and a trigger function change on an existing table).
-- MIG-4: shipped alone in a migration-only PR, applied on Dev, then the AA-1432 code PR raises readiness to it. The
-- running code does not read the row; the new code treats a missing row as the seed above.
-- DM-6.1: no personal data (role codes and page ids). DM-7.1: no new table.
-- Locks: ACCESS EXCLUSIVE, briefly, on booking.settings (a handful of rows; the CHECK validates them); lock_timeout 5s.
-- Re-runnable (the Integration Tests replay every file): ON CONFLICT DO NOTHING, DROP ... IF EXISTS + ADD, CREATE OR
-- REPLACE FUNCTION.
-- Undo (a later bk- file, after the code is reverted): restore the bk-093 body of booking.settings_update_guard(), DROP
-- CONSTRAINT settings_role_tabs_shape_chk, DELETE the 'role_tabs' row.

BEGIN;

SET LOCAL lock_timeout = '5s';

DO $$
BEGIN
    IF to_regprocedure('booking.settings_update_guard()') IS NULL THEN
        RAISE EXCEPTION 'bk-101: booking.settings_update_guard() does not exist (bk-093)';
    END IF;
END $$;

-- ── 1. The row ──────────────────────────────────────────────────────────────────────────────────────────────────
INSERT INTO booking.settings (key, value, description)
VALUES (
    'role_tabs',
    '{"sales": ["b2b-desk", "agency-bookings", "cases", "proposals", "departures", "trip-checks",
                "pricing/calculator", "catalog/trip-plans"],
      "contracting": ["billing", "finance", "departures", "trip-checks", "suppliers", "hotels", "services",
                      "stop-sales", "add-ons", "pricing/calculator", "pricing/rules", "pricing/agency-tiers",
                      "pricing/workbench", "pricing/policy", "pricing/seasons", "pricing/holiday-events",
                      "catalog/trip-plans", "catalog/destinations", "catalog/countries"]}'::jsonb,
    'Staff admin tabs per role (AA-1432): role code -> the tab ids (page paths without the leading slash) that role '
    'sees. Administrators see every tab and are never listed; a role not listed follows its capabilities only. '
    'Edited by an administrator on Admin > Roles > Tabs per role.'
)
ON CONFLICT (key) DO NOTHING;

-- ── 2. The shape of the row ─────────────────────────────────────────────────────────────────────────────────────
ALTER TABLE booking.settings DROP CONSTRAINT IF EXISTS settings_role_tabs_shape_chk;
ALTER TABLE booking.settings ADD CONSTRAINT settings_role_tabs_shape_chk CHECK (
    key <> 'role_tabs' OR (
        jsonb_typeof(value) = 'object'
        AND value - 'sales' - 'contracting' - 'content_creator' - 'finance' = '{}'::jsonb
        -- lax mode unwraps arrays in a filter but never for type(): so type() is asked of each value and element
        AND NOT jsonb_path_exists(value, '$.*.type() ? (@ != "array")')
        AND NOT jsonb_path_exists(value, '$.*[*].type() ? (@ != "string")')
        AND NOT jsonb_path_exists(
            value, '$.*[*] ? (@.type() == "string" && !(@ like_regex "^[a-z][a-z0-9-]{0,39}(/[a-z][a-z0-9-]{0,39})?$"))'
        )
    )
);

-- ── 3. The app may change the workqueue and role_tabs rows only ─────────────────────────────────────────────────
CREATE OR REPLACE FUNCTION booking.settings_update_guard() RETURNS trigger
    LANGUAGE plpgsql
    SET search_path = pg_catalog, booking
AS $fn$
BEGIN
    -- bk-093: role booking (the app) may change the 'workqueue' row only, never its key; bk-101 (AA-1432) adds the
    -- 'role_tabs' row. Every other row stays read-only to the app (the owner's migrations are not limited here).
    IF current_user = 'booking'
       AND (OLD.key IS DISTINCT FROM NEW.key OR OLD.key NOT IN ('workqueue', 'role_tabs')) THEN
        RAISE EXCEPTION 'booking.settings: role booking may change the workqueue and role_tabs rows only (bk-101)'
            USING ERRCODE = '42501';
    END IF;
    RETURN NEW;
END
$fn$;

-- ── 4. Post-check and registration ──────────────────────────────────────────────────────────────────────────────
DO $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM booking.settings WHERE key = 'role_tabs' AND value ? 'sales' AND value ? 'contracting') THEN
        RAISE EXCEPTION 'bk-101: the role_tabs settings row is missing or lacks a standard role';
    END IF;
    IF EXISTS (SELECT 1 FROM booking.settings WHERE key = 'role_tabs' AND value ? 'admin') THEN
        RAISE EXCEPTION 'bk-101: admin sees every tab and is never in the role_tabs row';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_trigger WHERE tgname = 'settings_update_guard'
                    AND tgrelid = 'booking.settings'::regclass AND NOT tgisinternal) THEN
        RAISE EXCEPTION 'bk-101: the settings_update_guard trigger (bk-093) is missing';
    END IF;
END $$;

INSERT INTO shared.schema_versions (version, applied_at, description)
VALUES ('bk-101', now(), 'AA-1432: settings row role_tabs (staff admin tabs per standard role), its shape CHECK, the app may update it')
ON CONFLICT (version) DO NOTHING;

COMMIT;
