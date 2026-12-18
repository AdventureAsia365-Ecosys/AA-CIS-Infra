-- Migration crm-108: AA-1433 (owner meeting 17/12/2026) — the standard tabs of the agency advisor (agent) and the
-- assistant, the menu every agency gets until its owner chooses (Settings > Team > Tabs by role), as a CRM setting the
-- tech lead edits on the CIS Platform > Settings page (CRM tab) (tech lead S279: a business option list is an
-- admin-editable setting, never a code literal).
--
-- Owner: AA-Partner (api/migrations/108_crm_role_tabs_standard_setting.sql). AA-CIS-Infra db/migrations/crm/ holds the
-- byte copy Migration Apply runs. Key crm-108 (crm-107 is the role tabs column of the migration-only PR of the same
-- wave); if the numbers move, renumber: file name, this header, Guard 0 and the registration below, and the
-- references (git grep '108_' and 'crm-108'; tools/github/mig_number.py does it at ship).
--
-- What:
--   1. One crm.setting_definition row, area "team" (settings-seed block, read by api/scripts/gen_settings_defaults.py
--      into app/platform_settings/compiled_defaults.json; guide in app/platform_settings/guides.json; reader shipped in
--      this PR, app/role_tabs.py standard()):
--        crm.role_tabs.standard  json object, platform: {"agent": [tab keys], "assistant": [tab keys]}, besides Home,
--                                Settings and Help (always shown). Default: the advisor's daily work (pipeline,
--                                clients, inbox, tasks, calendar, AA prices) and the assistant's (the same plus the
--                                travellers on the road; AA prices only while the agency's AA prices switch is on).
--   2. Register crm-108.
--
-- Behaviour on apply: none for running code (the reader serves the compiled default, the same value, until a value is
-- approved).
--
-- Class: contract (INSERT of a config row into an existing table; no migrate directive line). Shipped with its reader
-- in the code PR like crm-095 and crm-106: the reader falls back to the compiled default and readiness does not wait
-- for crm-108 (root ADR 0017a). No new table (no DM-7.1 row), no personal data, no crm.erase_subject change.
--
-- Rollback (a new forward migration, after the code is reverted): remove the setting_value and setting_definition rows
-- of the key 'crm.role_tabs.standard', as crm_owner.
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
        RAISE EXCEPTION 'crm-108: must run as crm_owner (Migration Apply live-owner switch), runs as %', current_user;
    END IF;
    IF NOT EXISTS (SELECT 1 FROM shared.schema_versions WHERE version = 'crm-064') THEN
        RAISE EXCEPTION 'crm-108: crm-064 (the settings registry) lands first';
    END IF;
    IF EXISTS (SELECT 1 FROM shared.schema_versions
                WHERE version = 'crm-108' AND description NOT LIKE 'AA-1433 standard tabs setting:%') THEN
        RAISE EXCEPTION 'crm-108: the key crm-108 is already held by another migration (not AA-1433): renumber one';
    END IF;
END $$;

-- ── 1. The standard tabs setting ─────────────────────────────────────────────────────────────────
-- settings-seed:begin (api/scripts/gen_settings_defaults.py reads the JSON array of the dollar-quoted seed)
INSERT INTO crm.setting_definition
    (key, app, area, label, description, value_type, unit, min_value, max_value, allowed_values, default_value,
     scope_kind, impact, approval, evidence_required, env_override, cache_s, enforced)
SELECT s.key, s.app, s.area, s.label, s.description, s.value_type, s.unit, s.min_value, s.max_value, s.allowed_values,
       s.default_value, s.scope_kind, s.impact, s.approval, s.evidence_required, s.env_override, s.cache_s, s.enforced
  FROM jsonb_to_recordset($seed$
[
{"key": "crm.role_tabs.standard", "app": "crm", "area": "team", "label": "Standard tabs of the advisor and the assistant", "description": "The tabs of the agency app an advisor (agent) and an assistant see while their agency owner has not chosen (Settings > Team > Tabs by role), as {\"agent\": [tab keys], \"assistant\": [tab keys]} in any order. Home, Settings and Help are always shown and are not listed; the agency owner always sees every tab. Tab keys: pipeline, clients, inbox, tasks, travelling, calendar, departures, payments, bookings, aa-bookings, aa-tariff, commissions, partners, reports, marketing, suppliers, services, library, automations. A tab the permission matrix keeps from a role is never shown (AA bookings, Commissions and Marketing are not for the assistant; AA prices only while the agency's AA prices switch is on); unknown keys are ignored. A menu only: what a role may do is still the permission matrix. Read by app/role_tabs.py.", "value_type": "json", "unit": null, "min_value": null, "max_value": null, "allowed_values": null, "default_value": {"agent": ["pipeline", "clients", "inbox", "tasks", "calendar", "aa-tariff"], "assistant": ["pipeline", "clients", "inbox", "tasks", "travelling", "calendar", "aa-tariff"]}, "scope_kind": "platform", "impact": "medium", "approval": "single", "evidence_required": false, "env_override": null, "cache_s": 30, "enforced": true}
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
    IF NOT EXISTS (SELECT 1 FROM crm.setting_definition WHERE key = 'crm.role_tabs.standard') THEN
        RAISE EXCEPTION 'crm-108: the standard tabs setting is not defined';
    END IF;
END $$;

INSERT INTO shared.schema_versions (version, applied_at, description)
VALUES ('crm-108', now(), 'AA-1433 standard tabs setting: crm.role_tabs.standard (the tabs an advisor and an assistant see until the agency owner chooses)')
ON CONFLICT (version) DO NOTHING;

COMMIT;
