-- Migration crm-115: AA-1486 — how long the hosted tour page keeps an agency's own tour text, as a CRM setting the
-- tech lead edits on the CIS Platform > Settings page (CRM tab) (tech lead S279: a cache window is an admin-editable
-- setting, never a code literal).
--
-- Owner: AA-Partner (api/migrations/115_crm_trip_page_text_cache_setting.sql). AA-CIS-Infra db/migrations/crm/
-- holds the byte copy Migration Apply runs. The number is assigned at ship (tools/github/mig_number.py).
--
-- What:
--   1. One crm.setting_definition row, area "intake" (settings-seed block, read by
--      api/scripts/gen_settings_defaults.py into app/platform_settings/compiled_defaults.json; guide in
--      app/platform_settings/guides.json; reader shipped in this PR, app/intake/trip_text.py):
--        crm.trip_page.agency_text_cache_s  integer, seconds, platform: default 60, 0 to 600 (0 keeps nothing).
--   2. Register crm-115.
--
-- Behaviour on apply: none for running code (the reader serves the compiled default, the same value, until a value is
-- approved).
--
-- Class: contract (INSERT of a config row into an existing table; no migrate directive line). Shipped with its reader
-- in the API PR like crm-106, crm-108 and crm-110: the reader falls back to the compiled default and readiness does not
-- wait for it (root ADR 0017a). No new table (no DM-7.1 row), no personal data, no crm.erase_subject change.
--
-- Rollback (a new forward migration, after the code is reverted): remove the setting_value and setting_definition rows
-- of the key 'crm.trip_page.agency_text_cache_s', as crm_owner.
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
        RAISE EXCEPTION 'crm-115: must run as crm_owner (Migration Apply live-owner switch), runs as %', current_user;
    END IF;
    IF NOT EXISTS (SELECT 1 FROM shared.schema_versions WHERE version = 'crm-064') THEN
        RAISE EXCEPTION 'crm-115: crm-064 (the settings registry) lands first';
    END IF;
    IF EXISTS (SELECT 1 FROM shared.schema_versions
                WHERE version = 'crm-115' AND description NOT LIKE 'AA-1486 trip page text cache setting:%') THEN
        RAISE EXCEPTION 'crm-115: the key crm-115 is already held by another migration (not AA-1486): renumber one';
    END IF;
END $$;

-- ── 1. The text cache setting ────────────────────────────────────────────────────────────────────
-- settings-seed:begin (api/scripts/gen_settings_defaults.py reads the JSON array of the dollar-quoted seed)
INSERT INTO crm.setting_definition
    (key, app, area, label, description, value_type, unit, min_value, max_value, allowed_values, default_value,
     scope_kind, impact, approval, evidence_required, env_override, cache_s, enforced)
SELECT s.key, s.app, s.area, s.label, s.description, s.value_type, s.unit, s.min_value, s.max_value, s.allowed_values,
       s.default_value, s.scope_kind, s.impact, s.approval, s.evidence_required, s.env_override, s.cache_s, s.enforced
  FROM jsonb_to_recordset($seed$
[
{"key": "crm.trip_page.agency_text_cache_s", "app": "crm", "area": "intake", "label": "Agency tour text on the tour page: cache (seconds)", "description": "How many seconds the CRM keeps an agency's own tour text (or the answer that it has none) for the hosted tour page before it asks CIS again; 0 asks on every view. A withdrawn text can stay on the page this long. Read by app/intake/trip_text.py.", "value_type": "int", "unit": "seconds", "min_value": 0, "max_value": 600, "allowed_values": null, "default_value": 60, "scope_kind": "platform", "impact": "low", "approval": "single", "evidence_required": false, "env_override": null, "cache_s": 30, "enforced": true}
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
    IF NOT EXISTS (SELECT 1 FROM crm.setting_definition WHERE key = 'crm.trip_page.agency_text_cache_s') THEN
        RAISE EXCEPTION 'crm-115: the trip page text cache setting is not defined';
    END IF;
END $$;

INSERT INTO shared.schema_versions (version, applied_at, description)
VALUES ('crm-115', now(), 'AA-1486 trip page text cache setting: crm.trip_page.agency_text_cache_s (how long the hosted tour page keeps an agency text)')
ON CONFLICT (version) DO NOTHING;

COMMIT;
