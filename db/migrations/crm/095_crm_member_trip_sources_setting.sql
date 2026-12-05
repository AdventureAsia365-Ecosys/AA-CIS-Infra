-- Migration crm-095: the choices of the "New trip" drawer (how a client reached the agency), as a CRM setting the tech
-- lead edits on the CIS Platform > Settings page (CRM tab), for every agency or for one agency (tech lead S279: a
-- business option list is an admin-editable setting, never a code literal).
--
-- Owner: AA-Partner (api/migrations/095_crm_member_trip_sources_setting.sql). AA-CIS-Infra db/migrations/crm/ holds the
-- byte copy Migration Apply runs. Key crm-095 (crm-094 is the AA final quote migration of an open PR); if the numbers
-- move, renumber: file name, this header, Guard 0 and the registration below, and the tests that name it (git grep
-- '095_' and 'crm-095').
--
-- What:
--   1. One crm.setting_definition row, area "intake" (settings-seed block, read by api/scripts/gen_settings_defaults.py
--      into app/platform_settings/compiled_defaults.json; guide in app/platform_settings/guides.json; reader shipped in
--      this PR, app/intake/trip_sources.py):
--        crm.intake.member_trip_sources  json list, platform+tenant: the choices of the drawer, each a lead source code,
--                                        an optional preferred channel for a new client and an optional {en, vi}
--                                        label. Default: phone, walk-in, e-mail, WhatsApp, other (agent_created).
--   2. Register crm-095.
--
-- Behaviour on apply: none for running code (the reader serves the compiled default, the same value, until a value is
-- approved).
--
-- Class: contract (INSERT of a config row into an existing table; no '-- migrate:' directive). Shipped with its reader
-- in the code PR like crm-084, crm-088, crm-090 and crm-092: the reader falls back to the compiled default and
-- readiness does not wait for crm-095 (root ADR 0017a). No new table (no DM-7.1 row), no personal data, no
-- crm.erase_subject change.
--
-- Rollback (a new forward migration, after the code is reverted): DELETE FROM crm.setting_value /
-- crm.setting_definition WHERE key = 'crm.intake.member_trip_sources', as crm_owner.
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
        RAISE EXCEPTION 'crm-095: must run as crm_owner (Migration Apply live-owner switch), runs as %', current_user;
    END IF;
    IF NOT EXISTS (SELECT 1 FROM shared.schema_versions WHERE version = 'crm-064') THEN
        RAISE EXCEPTION 'crm-095: crm-064 (the settings registry) lands first';
    END IF;
    IF EXISTS (SELECT 1 FROM shared.schema_versions
                WHERE version = 'crm-095' AND description NOT LIKE 'New trip sources setting:%') THEN
        RAISE EXCEPTION 'crm-095: the key crm-095 is already held by another migration: renumber one';
    END IF;
END $$;

-- ── 1. The New trip sources setting ──────────────────────────────────────────────────────────────
-- settings-seed:begin (api/scripts/gen_settings_defaults.py reads the JSON array of the dollar-quoted seed)
INSERT INTO crm.setting_definition
    (key, app, area, label, description, value_type, unit, min_value, max_value, allowed_values, default_value,
     scope_kind, impact, approval, evidence_required, env_override, cache_s, enforced)
SELECT s.key, s.app, s.area, s.label, s.description, s.value_type, s.unit, s.min_value, s.max_value, s.allowed_values,
       s.default_value, s.scope_kind, s.impact, s.approval, s.evidence_required, s.env_override, s.cache_s, s.enforced
  FROM jsonb_to_recordset($seed$
[
{"key": "crm.intake.member_trip_sources", "app": "crm", "area": "intake", "label": "New trip: how the client reached the agency (choices)", "description": "The choices a team member picks from when they create a trip for a client who phoned, came in or wrote (the \"New trip\" drawer), in the drawer's order (the first is the default). Each entry: {\"code\": the lead source written on the trip and on a new client (lowercase letters, digits and _, at most 40; not a code another intake path writes, such as website_form or import), \"channel\": optional phone, whatsapp or email (the preferred channel a new client gets when that contact detail was typed), \"label\": optional {\"en\": \"...\", \"vi\": \"...\"} (required for a code the CRM has no wording for)}. 1 to 20 entries. An administrator may give one agency its own list (for example Zalo or a trade fair). The lead-source report counts trips by these codes. Read by app/intake/trip_sources.py.", "value_type": "json", "unit": null, "min_value": null, "max_value": null, "allowed_values": null, "default_value": [{"code": "phone", "channel": "phone"}, {"code": "walk_in"}, {"code": "email", "channel": "email"}, {"code": "whatsapp", "channel": "whatsapp"}, {"code": "agent_created", "label": {"en": "Other", "vi": "Khác"}}], "scope_kind": "platform+tenant", "impact": "low", "approval": "single", "evidence_required": false, "env_override": null, "cache_s": 30, "enforced": true}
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
    IF NOT EXISTS (SELECT 1 FROM crm.setting_definition WHERE key = 'crm.intake.member_trip_sources') THEN
        RAISE EXCEPTION 'crm-095: the New trip sources setting is not defined';
    END IF;
END $$;

INSERT INTO shared.schema_versions (version, applied_at, description)
VALUES ('crm-095', now(), 'New trip sources setting: crm.intake.member_trip_sources (how a client reached the agency, the choices of the New trip drawer)')
ON CONFLICT (version) DO NOTHING;

COMMIT;
