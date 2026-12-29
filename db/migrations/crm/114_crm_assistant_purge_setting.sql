-- Migration crm-114: AA-704 slice 3 (root ADR 0026) — the dry-run switch of the purge of old questions to the agency
-- assistant, edited by the tech lead on the CIS Platform > Settings page (CRM tab).
--
-- Owner: AA-Partner (api/migrations/114_crm_assistant_purge_setting.sql). AA-CIS-Infra db/migrations/crm/ holds the byte
-- copy Migration Apply runs. Key crm-114; if the number moves, tools/github/mig_number.py renumbers it at ship.
--
-- What:
--   1. One crm.setting_definition row, area "retention", maker-checker, beside the switches of the other CRM deletes
--      (settings-seed block, read by api/scripts/gen_settings_defaults.py into
--      app/platform_settings/compiled_defaults.json; guide in app/platform_settings/guides.json):
--        crm.retention.assistant_dry_run  bool, platform, seeded ON: the daily job crm_assistant_purge only counts.
--      The key is not under crm.assistant.*: crm-113 is applied and checks that exactly twelve keys start so, and a
--      second run of a file must stay a no-op.
--   2. Register crm-114.
--
-- Behaviour on apply: none (the reader serves the compiled default, the same value, until a value is approved; nothing is
-- deleted while it is on).
--
-- Class: contract (INSERT of a config row into an existing table; no migrate directive line). Shipped with its reader
-- (app/assistant/purge.py) in the code PR like crm-110 and crm-113: readiness does not wait for it (root ADR 0017a). No
-- new table (no DM-7.1 row), no personal data, no crm.erase_subject change.
--
-- Rollback (a new forward migration, after the code is reverted): remove the setting_value and setting_definition rows
-- of the key 'crm.retention.assistant_dry_run', as crm_owner.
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
        RAISE EXCEPTION 'crm-114: must run as crm_owner (Migration Apply live-owner switch), runs as %', current_user;
    END IF;
    IF NOT EXISTS (SELECT 1 FROM shared.schema_versions WHERE version = 'crm-064') THEN
        RAISE EXCEPTION 'crm-114: crm-064 (the settings registry) lands first';
    END IF;
    IF EXISTS (SELECT 1 FROM shared.schema_versions
                WHERE version = 'crm-114' AND description NOT LIKE 'AA-704 assistant purge setting:%') THEN
        RAISE EXCEPTION 'crm-114: the key crm-114 is already held by another migration (not AA-704): renumber one';
    END IF;
END $$;

-- ── 1. The switch ────────────────────────────────────────────────────────────────────────────────
-- settings-seed:begin (api/scripts/gen_settings_defaults.py reads the JSON array of the dollar-quoted seed)
INSERT INTO crm.setting_definition
    (key, app, area, label, description, value_type, unit, min_value, max_value, allowed_values, default_value,
     scope_kind, impact, approval, evidence_required, env_override, cache_s, enforced)
SELECT s.key, s.app, s.area, s.label, s.description, s.value_type, s.unit, s.min_value, s.max_value, s.allowed_values,
       s.default_value, s.scope_kind, s.impact, s.approval, s.evidence_required, s.env_override, s.cache_s, s.enforced
  FROM jsonb_to_recordset($seed$
[
{"key": "crm.retention.assistant_dry_run", "app": "crm", "area": "retention", "label": "Assistant questions purge: dry run", "description": "On: the daily purge of questions to the agency assistant older than crm.assistant.turn_retention_days only counts them. Off lets it delete them, but only while Terraform's LIFECYCLE_DRY_RUN floor is off too, after a counted run with the same number of days. Read by app/assistant/purge.py.", "value_type": "bool", "unit": null, "min_value": null, "max_value": null, "allowed_values": null, "default_value": true, "scope_kind": "platform", "impact": "high", "approval": "maker_checker", "evidence_required": false, "env_override": null, "cache_s": 30, "enforced": true}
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
    IF NOT EXISTS (SELECT 1 FROM crm.setting_definition WHERE key = 'crm.retention.assistant_dry_run') THEN
        RAISE EXCEPTION 'crm-114: the assistant purge switch is not defined';
    END IF;
END $$;

INSERT INTO shared.schema_versions (version, applied_at, description)
VALUES ('crm-114', now(), 'AA-704 assistant purge setting: crm.retention.assistant_dry_run (seeded on: the purge of old assistant questions only counts)')
ON CONFLICT (version) DO NOTHING;

COMMIT;
