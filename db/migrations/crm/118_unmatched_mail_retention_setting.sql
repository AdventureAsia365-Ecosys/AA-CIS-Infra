-- Migration crm-118: AA-1336 — how long unmatched e-mail waits before the daily data lifecycle run moves it to the
-- agency's trash, as a CRM setting the tech lead edits on the CIS Platform > Settings page (CRM tab), maker-checker
-- (tech lead S279: a retention window is an admin-editable setting, never a code literal).
--
-- Owner: AA-Partner (api/migrations/118_unmatched_mail_retention_setting.sql). AA-CIS-Infra db/migrations/crm/
-- holds the byte copy Migration Apply runs. The number is assigned at ship (tools/github/mig_number.py).
--
-- What:
--   1. One crm.setting_definition row, area "retention" (settings-seed block, read by
--      api/scripts/gen_settings_defaults.py into app/platform_settings/compiled_defaults.json; guide in
--      app/platform_settings/guides.json; reader shipped in this PR, app/lifecycle/window.py):
--        crm.retention.unmatched_message_days  integer, days, platform: default 90, 30 to 90; impact high, maker_checker.
--   2. Register crm-118.
--
-- Behaviour on apply: none for running code (the reader serves the compiled default, the same value, until a value is
-- approved). The move itself acts only while both delete keys are off (Terraform floor and the admin dry-run switch).
--
-- Class: contract (INSERT of a config row into an existing table; no migrate directive line). Shipped with its reader in
-- one PR like crm-099 and crm-117: the reader falls back to the compiled default and readiness does not wait for it
-- (root ADR 0017a). No new table (no DM-7.1 row), no personal data, no crm.erase_subject change.
--
-- Rollback (a new forward migration, after the code is reverted): remove the setting_value and setting_definition rows
-- of the key 'crm.retention.unmatched_message_days', as crm_owner.
--
-- Runs as crm_owner (the crm-064 definition guard allows only the owner), one BEGIN … COMMIT block, no role DDL.
-- Re-runnable (ON CONFLICT DO NOTHING).

BEGIN;

SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '1min';

-- ── Guard 0: runs as the owner, the key is free ──────────────────────────────────────────────────
DO $$
BEGIN
    IF current_user <> 'crm_owner' THEN
        RAISE EXCEPTION 'crm-118: must run as crm_owner (Migration Apply live-owner switch), runs as %', current_user;
    END IF;
    IF NOT EXISTS (SELECT 1 FROM shared.schema_versions WHERE version = 'crm-064') THEN
        RAISE EXCEPTION 'crm-118: crm-064 (the settings registry) lands first';
    END IF;
    IF EXISTS (SELECT 1 FROM shared.schema_versions
                WHERE version = 'crm-118' AND description NOT LIKE 'AA-1336 unmatched mail retention setting:%') THEN
        RAISE EXCEPTION 'crm-118: the key crm-118 is already held by another migration (not AA-1336): renumber one';
    END IF;
END $$;

-- ── 1. The setting ─────────────────────────────────────────────────────────────────────────────────
-- settings-seed:begin (api/scripts/gen_settings_defaults.py reads the JSON array of the dollar-quoted seed)
INSERT INTO crm.setting_definition
    (key, app, area, label, description, value_type, unit, min_value, max_value, allowed_values, default_value,
     scope_kind, impact, approval, evidence_required, env_override, cache_s, enforced)
SELECT s.key, s.app, s.area, s.label, s.description, s.value_type, s.unit, s.min_value, s.max_value, s.allowed_values,
       s.default_value, s.scope_kind, s.impact, s.approval, s.evidence_required, s.env_override, s.cache_s, s.enforced
  FROM jsonb_to_recordset($seed$
[
{"key": "crm.retention.unmatched_message_days", "app": "crm", "area": "retention", "label": "Unmatched e-mail: days before it moves to the trash", "description": "An e-mail conversation that belongs to no client, trip, supplier or sales partner moves to the agency's trash after this many days without a change. The owner can restore it while it is in the trash; after the agency's trash window the daily run deletes it for good. One daily run moves at most half of crm.retention.lifecycle_growth_floor per agency, so a backlog leaves over several days. SMS and WhatsApp conversations are never moved. Read by app/lifecycle/window.py.", "value_type": "int", "unit": "days", "min_value": 30, "max_value": 90, "allowed_values": null, "default_value": 90, "scope_kind": "platform", "impact": "high", "approval": "maker_checker", "evidence_required": false, "env_override": null, "cache_s": 30, "enforced": true}
]
$seed$::jsonb) AS s (key text, app text, area text, label text, description text, value_type text, unit text,
                      min_value numeric, max_value numeric, allowed_values jsonb, default_value jsonb, scope_kind text,
                      impact text, approval text, evidence_required boolean, env_override text, cache_s integer,
                      enforced boolean)
ON CONFLICT (key) DO NOTHING;
-- settings-seed:end

-- ── Post-check ────────────────────────────────────────────────────────────────────────────────────
DO $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM crm.setting_definition WHERE key = 'crm.retention.unmatched_message_days') THEN
        RAISE EXCEPTION 'crm-118: the unmatched mail retention setting is not defined';
    END IF;
END $$;

INSERT INTO shared.schema_versions (version, applied_at, description)
VALUES ('crm-118', now(), 'AA-1336 unmatched mail retention setting: crm.retention.unmatched_message_days (default 90, 30 to 90)')
ON CONFLICT (version) DO NOTHING;

COMMIT;
