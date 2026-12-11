-- Migration crm-105: AA-1395 (root ADR 0025 decision 8 and its Note S308 decision 6) — the agency owner's switch "AA
-- prices for every member": on (the default), the agency's assistants read AA's prices to the agency too; off, only
-- the owner and the agents do.
--
-- Owner: AA-Partner (api/migrations/105_crm_aa_prices_all_members.sql). AA-CIS-Infra db/migrations/crm/ holds the byte
-- copy Migration Apply runs. Key crm-105, owner main max + 1; if the number moves, renumber: file name, this header,
-- Guard 0, the post-check and the registration, and the tests that name it (git grep '105_' and 'crm-105').
--
-- What:
--   1. crm.tenant_settings.aa_prices_all_members (boolean NOT NULL DEFAULT true): the owner's switch (Settings > Team).
--      The API re-checks it on every AA price read (GET /crm/v1/aa/tariff and /aa/tariff/currencies for a CRM
--      assistant, GET /crm/v1/studio/aa-prices for a Content studio viewer); every read and every refusal stays one
--      aa_tariff_view audit event. The agency's own margin and commission stay hidden from these roles whatever the
--      switch says (view_margin is not granted by it). Every existing agency starts on (the tech lead's default).
--   2. Register crm-105.
--
-- Behaviour on apply: none for running code (the code PR reads the column and raises readiness to crm-105).
--
-- Class: contract (ALTER of an existing table; no '-- migrate:' directive). Migration-only PR first (MIG-4); the code
-- PR raises readiness to crm-105. No new table (no DM-7.1 row), no personal data (an access switch), no
-- crm.erase_subject change (the tenant's settings row goes with the tenant).
--
-- Rollback (a new forward migration, after the code is reverted): ALTER TABLE crm.tenant_settings DROP COLUMN
-- aa_prices_all_members, as crm_owner.
--
-- Runs as crm_owner, one BEGIN … COMMIT block, no role DDL. Re-runnable (ADD COLUMN IF NOT EXISTS, ON CONFLICT DO
-- NOTHING).

BEGIN;

SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '1min';

-- ── Guard 0: runs as the owner, after crm-104 ────────────────────────────────────────────────────
DO $$
BEGIN
    IF current_user <> 'crm_owner' THEN
        RAISE EXCEPTION 'crm-105: must run as crm_owner (Migration Apply live-owner switch), runs as %', current_user;
    END IF;
    IF NOT EXISTS (SELECT 1 FROM shared.schema_versions WHERE version = 'crm-104') THEN
        RAISE EXCEPTION 'crm-105: crm-104 lands first';
    END IF;
    IF EXISTS (SELECT 1 FROM shared.schema_versions
                WHERE version = 'crm-105' AND description NOT LIKE 'AA-1395 AA prices for every member:%') THEN
        RAISE EXCEPTION 'crm-105: the key crm-105 is already held by another migration (not AA-1395): renumber one';
    END IF;
END $$;

-- ── 1. The owner's "AA prices for every member" switch ──────────────────────────────────────────
ALTER TABLE crm.tenant_settings ADD COLUMN IF NOT EXISTS aa_prices_all_members BOOLEAN NOT NULL DEFAULT true;
COMMENT ON COLUMN crm.tenant_settings.aa_prices_all_members IS 'AA-1395 (crm-105, root ADR 0025 d8): the owner''s "AA prices for every member" switch; true = CRM assistants and Content studio viewers read AA''s prices to the agency (read only, audited), false = owner and agents (studio owner and editors) only. Never the agency''s margin or commission. No personal data.';

-- ── Post-check ────────────────────────────────────────────────────────────────────────────────────
DO $$
BEGIN
    IF NOT has_column_privilege('crm_app', 'crm.tenant_settings', 'aa_prices_all_members', 'SELECT')
       OR NOT has_column_privilege('crm_app', 'crm.tenant_settings', 'aa_prices_all_members', 'UPDATE') THEN
        RAISE EXCEPTION 'crm-105: crm_app cannot read and write crm.tenant_settings.aa_prices_all_members';
    END IF;
END $$;

INSERT INTO shared.schema_versions (version, applied_at, description)
VALUES ('crm-105', now(), 'AA-1395 AA prices for every member: crm.tenant_settings.aa_prices_all_members (the owner''s switch; assistants and studio viewers read AA prices when on)')
ON CONFLICT (version) DO NOTHING;

COMMIT;
