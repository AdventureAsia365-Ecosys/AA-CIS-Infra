-- Migration crm-117: AA-1340 — the longest emergency access (break-glass) session, as a CRM setting the tech lead
-- edits on the CIS Platform > Settings page (CRM tab) (tech lead S279: a limit is an admin-editable setting, never a
-- code literal).
--
-- Owner: AA-Partner (api/migrations/117_breakglass_max_setting.sql). AA-CIS-Infra db/migrations/crm/ holds the
-- byte copy Migration Apply runs. The number is assigned at ship (tools/github/mig_number.py).
--
-- What:
--   1. One crm.setting_definition row, area "staff_console" (settings-seed block, read by
--      api/scripts/gen_settings_defaults.py into app/platform_settings/compiled_defaults.json; guide in
--      app/platform_settings/guides.json; reader shipped in this PR, app/support/sessions.py):
--        crm.staff_console.breakglass_max_minutes  integer, minutes, platform: default 60, 15 to 60.
--   2. The description of crm.staff_console.breakglass_default_minutes (crm-097) names that maximum (settings-edit block).
--   3. Register crm-117.
--
-- The CHECK of crm-033 on crm.support_session (15 to 60 minutes) is not touched: it stays the hard ceiling, and the
-- setting can only make a session shorter. No row of crm.support_session is read or written.
--
-- Behaviour on apply: none for running code (the reader serves the compiled default, the same value, until a value is
-- approved).
--
-- Class: contract (INSERT and UPDATE of config rows in an existing table; no migrate directive line). Shipped with its
-- reader in one PR like crm-110 and crm-115: the reader falls back to the compiled default and readiness does not wait
-- for it (root ADR 0017a). No new table (no DM-7.1 row), no personal data, no crm.erase_subject change.
--
-- Rollback (a new forward migration, after the code is reverted): remove the setting_value and setting_definition rows
-- of the key 'crm.staff_console.breakglass_max_minutes' and put the crm-097 description back, as crm_owner.
--
-- Runs as crm_owner (the crm-064 definition guard allows only the owner), one BEGIN … COMMIT block, no role DDL.
-- Re-runnable (ON CONFLICT DO NOTHING; the UPDATE skips an equal row).

BEGIN;

SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '1min';

-- ── Guard 0: runs as the owner, the key is free ──────────────────────────────────────────────────
DO $$
BEGIN
    IF current_user <> 'crm_owner' THEN
        RAISE EXCEPTION 'crm-117: must run as crm_owner (Migration Apply live-owner switch), runs as %', current_user;
    END IF;
    IF NOT EXISTS (SELECT 1 FROM shared.schema_versions WHERE version = 'crm-064') THEN
        RAISE EXCEPTION 'crm-117: crm-064 (the settings registry) lands first';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM shared.schema_versions WHERE version = 'crm-097') THEN
        RAISE EXCEPTION 'crm-117: crm-097 (the emergency access default) lands first';
    END IF;
    IF EXISTS (SELECT 1 FROM shared.schema_versions
                WHERE version = 'crm-117' AND description NOT LIKE 'AA-1340 longest emergency access setting:%') THEN
        RAISE EXCEPTION 'crm-117: the key crm-117 is already held by another migration (not AA-1340): renumber one';
    END IF;
END $$;

-- ── 1. The longest-time setting ────────────────────────────────────────────────────────────────────
-- settings-seed:begin (api/scripts/gen_settings_defaults.py reads the JSON array of the dollar-quoted seed)
INSERT INTO crm.setting_definition
    (key, app, area, label, description, value_type, unit, min_value, max_value, allowed_values, default_value,
     scope_kind, impact, approval, evidence_required, env_override, cache_s, enforced)
SELECT s.key, s.app, s.area, s.label, s.description, s.value_type, s.unit, s.min_value, s.max_value, s.allowed_values,
       s.default_value, s.scope_kind, s.impact, s.approval, s.evidence_required, s.env_override, s.cache_s, s.enforced
  FROM jsonb_to_recordset($seed$
[
{"key": "crm.staff_console.breakglass_max_minutes", "app": "crm", "area": "staff_console", "label": "Staff console emergency access: longest time (minutes)", "description": "The longest an emergency access (break-glass) session may last, in minutes. The staff console offers lengths up to this number and a longer request is refused. The database allows 60 at most, so this can only make sessions shorter. A session already open keeps its end time. Read by app/support/sessions.py.", "value_type": "int", "unit": "minutes", "min_value": 15, "max_value": 60, "allowed_values": null, "default_value": 60, "scope_kind": "platform", "impact": "medium", "approval": "single", "evidence_required": false, "env_override": null, "cache_s": 30, "enforced": true}
]
$seed$::jsonb) AS s (key text, app text, area text, label text, description text, value_type text, unit text,
                      min_value numeric, max_value numeric, allowed_values jsonb, default_value jsonb, scope_kind text,
                      impact text, approval text, evidence_required boolean, env_override text, cache_s integer,
                      enforced boolean)
ON CONFLICT (key) DO NOTHING;
-- settings-seed:end

-- ── 2. The description of the default names the new maximum ─────────────────────────────────────
-- settings-edit:begin (api/scripts/gen_settings_defaults.py reads the JSON array of the dollar-quoted block)
CREATE TEMP TABLE IF NOT EXISTS m117_edit (key text PRIMARY KEY, doc jsonb NOT NULL) ON COMMIT DROP;
INSERT INTO m117_edit (key, doc)
SELECT e.doc ->> 'key', e.doc
  FROM jsonb_array_elements($edit$[
{"key": "crm.staff_console.breakglass_default_minutes", "description": "The length the staff console's emergency access (break-glass) form fills in, in minutes. The person can still pick any length from 15 minutes to the longest time allowed (crm.staff_console.breakglass_max_minutes); a default above that maximum is shown as the maximum. A shorter default keeps emergency sessions short unless someone asks for more. Read by app/support/sessions.py."}
]$edit$::jsonb) AS e (doc)
ON CONFLICT (key) DO UPDATE SET doc = EXCLUDED.doc;
-- settings-edit:end

UPDATE crm.setting_definition AS d
   SET description = e.doc ->> 'description'
  FROM m117_edit AS e
 WHERE d.key = e.key
   AND d.description IS DISTINCT FROM e.doc ->> 'description';

-- ── Post-check ────────────────────────────────────────────────────────────────────────────────────
DO $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM crm.setting_definition WHERE key = 'crm.staff_console.breakglass_max_minutes') THEN
        RAISE EXCEPTION 'crm-117: the longest emergency access setting is not defined';
    END IF;
END $$;

INSERT INTO shared.schema_versions (version, applied_at, description)
VALUES ('crm-117', now(), 'AA-1340 longest emergency access setting: crm.staff_console.breakglass_max_minutes (inside the 15 to 60 of the crm-033 CHECK)')
ON CONFLICT (version) DO NOTHING;

COMMIT;
