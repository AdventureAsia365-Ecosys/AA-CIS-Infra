-- Migration crm-107: AA-1433 (owner meeting 17/12/2026, steps 4 and 5 of 12) — each agency role sees only the tabs
-- its work needs; the agency owner (the agency's administrator) sees every tab and sets which tab each other role sees.
--
-- Owner: AA-Partner (api/migrations/107_crm_role_tabs.sql). AA-CIS-Infra db/migrations/crm/ holds the byte copy
-- Migration Apply runs. Key crm-107, owner main max + 1 (numbered at ship by the root tools/github/mig_number.py);
-- if the number moves, renumber: file name, this header, Guard 0, the post-check and the registration, and the code
-- PR's readiness line (git grep 'crm_role_tabs').
--
-- What:
--   1. crm.tenant_settings.role_tabs (jsonb, NULL = the standard tabs of every role): the owner's choice per role, an
--      object {"agent": [tab keys], "assistant": [tab keys]}; a role that is not in the object keeps its standard
--      tabs. The API validates every write (app/role_tabs.py: known roles, known tab keys, never a tab the permission
--      matrix keeps from the role, never the owner) and serves the caller's tabs on GET /crm/v1/me; the web shows only
--      those tabs, refuses the others' pages and keeps them out of the search palette. The permission matrix stays the
--      security boundary: a tab never widens what a role may do.
--   2. Register crm-107.
--
-- Behaviour on apply: none for running code (the code PR reads the column and raises readiness to crm-107).
--
-- Class: contract (ALTER of an existing table; no '-- migrate:' directive). Migration-only PR first (MIG-4); the code
-- PR raises readiness to crm-107. No new table (no DM-7.1 row), no personal data (a menu choice per role), no
-- crm.erase_subject change (the tenant's settings row goes with the tenant).
--
-- Rollback (a new forward migration, after the code is reverted): ALTER TABLE crm.tenant_settings DROP COLUMN
-- role_tabs, as crm_owner.
--
-- Runs as crm_owner, one BEGIN … COMMIT block, no role DDL. Re-runnable (ADD COLUMN IF NOT EXISTS, the constraint
-- added only when missing, ON CONFLICT DO NOTHING).

BEGIN;

SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '1min';

-- ── Guard 0: runs as the owner, after crm-106 ────────────────────────────────────────────────────
DO $$
BEGIN
    IF current_user <> 'crm_owner' THEN
        RAISE EXCEPTION 'crm-107: must run as crm_owner (Migration Apply live-owner switch), runs as %', current_user;
    END IF;
    IF NOT EXISTS (SELECT 1 FROM shared.schema_versions WHERE version = 'crm-106') THEN
        RAISE EXCEPTION 'crm-107: crm-106 lands first';
    END IF;
    IF EXISTS (SELECT 1 FROM shared.schema_versions
                WHERE version = 'crm-107' AND description NOT LIKE 'AA-1433 tabs by role:%') THEN
        RAISE EXCEPTION 'crm-107: the key crm-107 is already held by another migration (not AA-1433): renumber one';
    END IF;
END $$;

-- ── 1. The owner's tabs per role ─────────────────────────────────────────────────────────────────
ALTER TABLE crm.tenant_settings ADD COLUMN IF NOT EXISTS role_tabs JSONB;
COMMENT ON COLUMN crm.tenant_settings.role_tabs IS 'AA-1433 (crm-107): the owner''s tabs per role, {"agent": [tab keys], "assistant": [tab keys]}; NULL or a missing role = the standard tabs (app/role_tabs.py). The owner always sees every tab. A menu choice only: the permission matrix still decides what a role may do. No personal data.';

DO $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_constraint
                    WHERE conname = 'tenant_settings_role_tabs_chk'
                      AND conrelid = 'crm.tenant_settings'::regclass) THEN
        ALTER TABLE crm.tenant_settings ADD CONSTRAINT tenant_settings_role_tabs_chk
            CHECK (role_tabs IS NULL OR jsonb_typeof(role_tabs) = 'object');
    END IF;
END $$;

-- ── Post-check ────────────────────────────────────────────────────────────────────────────────────
DO $$
BEGIN
    IF NOT has_column_privilege('crm_app', 'crm.tenant_settings', 'role_tabs', 'SELECT')
       OR NOT has_column_privilege('crm_app', 'crm.tenant_settings', 'role_tabs', 'UPDATE') THEN
        RAISE EXCEPTION 'crm-107: crm_app cannot read and write crm.tenant_settings.role_tabs';
    END IF;
END $$;

INSERT INTO shared.schema_versions (version, applied_at, description)
VALUES ('crm-107', now(), 'AA-1433 tabs by role: crm.tenant_settings.role_tabs (the owner''s tabs per agency role; NULL = the standard tabs)')
ON CONFLICT (version) DO NOTHING;

COMMIT;
