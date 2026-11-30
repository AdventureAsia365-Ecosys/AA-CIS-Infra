-- Migration crm-092: AA-1189 slice D6 (tech lead S279: every limit is a setting; S286: customer-facing text too) — the
-- grace period after an agency's CRM plan ends and the renewal message the CRM shows, as CRM settings the tech lead
-- edits on the CIS Platform > Settings page (CRM tab), for every agency or for one agency.
--
-- Owner: AA-Partner (api/migrations/092_crm_plan_lapse_settings.sql). AA-CIS-Infra db/migrations/crm/ holds the byte
-- copy Migration Apply runs. Key crm-092 (crm-091, the crm_lapsed_at column, is the migration-only PR of this change,
-- applied first); if the numbers move, renumber: file name, this header, Guard 0 and the registration below, and the
-- tests that name it (git grep '092_' and 'crm-092').
--
-- What:
--   1. Two crm.setting_definition rows, area "plan" (settings-seed block, read by api/scripts/gen_settings_defaults.py
--      into app/platform_settings/compiled_defaults.json; guides in app/platform_settings/guides.json; readers shipped
--      in this PR, app/plan_lapse.py):
--        crm.plan.lapse_grace_days  int days, default 7 (0-90), platform+tenant: how long an agency keeps the CRM after
--                                   its CRM plan ended (crm.tenant_entitlement.crm_lapsed_at); after it the agency API
--                                   answers 403 crm_not_entitled, except the routes an agency needs to take its data
--                                   out, erase a client, disconnect a calendar or ask for the CRM again. An
--                                   administrator may give one agency more days;
--        crm.plan.renew_message     json {en, vi}, platform+tenant: the sentence on the grace banner and the "CRM plan
--                                   ended" page telling the agency how to renew.
--   2. Register crm-092.
--
-- Behaviour on apply: none for running code (the readers serve the compiled defaults, the same values, until a value
-- is approved).
--
-- Class: contract (INSERT of config rows into an existing table; no '-- migrate:' directive). Shipped with its readers
-- in the code PR like crm-088 and crm-090: the readers fall back to the compiled defaults and readiness does not wait
-- for crm-092 (root ADR 0017a). No new table (no DM-7.1 row), no personal data, no crm.erase_subject change.
--
-- Rollback (a new forward migration, after the code is reverted): DELETE FROM crm.setting_value /
-- crm.setting_definition WHERE key LIKE 'crm.plan.%', as crm_owner.
--
-- Runs as crm_owner (the crm-064 definition guard allows only the owner), one BEGIN … COMMIT block, no role DDL.
-- Re-runnable (ON CONFLICT DO NOTHING).

BEGIN;

SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '1min';

-- ── Guard 0: runs as the owner, after crm-091 ────────────────────────────────────────────────────
DO $$
BEGIN
    IF current_user <> 'crm_owner' THEN
        RAISE EXCEPTION 'crm-092: must run as crm_owner (Migration Apply live-owner switch), runs as %', current_user;
    END IF;
    IF NOT EXISTS (SELECT 1 FROM shared.schema_versions WHERE version = 'crm-091') THEN
        RAISE EXCEPTION 'crm-092: crm-091 lands first';
    END IF;
    IF EXISTS (SELECT 1 FROM shared.schema_versions
                WHERE version = 'crm-092' AND description NOT LIKE 'AA-1189 plan lapse settings:%') THEN
        RAISE EXCEPTION 'crm-092: the key crm-092 is already held by another migration (not AA-1189): renumber one';
    END IF;
END $$;

-- ── 1. The plan lapse settings ───────────────────────────────────────────────────────────────────
-- settings-seed:begin (api/scripts/gen_settings_defaults.py reads the JSON array of the dollar-quoted seed)
INSERT INTO crm.setting_definition
    (key, app, area, label, description, value_type, unit, min_value, max_value, allowed_values, default_value,
     scope_kind, impact, approval, evidence_required, env_override, cache_s, enforced)
SELECT s.key, s.app, s.area, s.label, s.description, s.value_type, s.unit, s.min_value, s.max_value, s.allowed_values,
       s.default_value, s.scope_kind, s.impact, s.approval, s.evidence_required, s.env_override, s.cache_s, s.enforced
  FROM jsonb_to_recordset($seed$
[
{"key": "crm.plan.lapse_grace_days", "app": "crm", "area": "plan", "label": "CRM plan ended: days the agency keeps the CRM", "description": "How many days an agency keeps the CRM after its CRM plan ended (its CIS crm subscription is no longer trialing, active or past due; the CRM records the moment it saw the end). During these days every page shows a banner with the end date and the renewal message. After them every CRM screen is closed (the agency API answers 403 crm_not_entitled) except the agency's data export, its data-request log, a client's erasure, disconnecting a calendar, leaving AA Partner and asking Adventure Asia for the CRM again; its scheduled sends and syncs stop too. 0 closes the CRM as soon as the plan ends. The pilot agency, and an agency that never had a live CRM plan, never lose it. An administrator may give one agency more days (for example while a renewal is agreed). Read by app/plan_lapse.py.", "value_type": "int", "unit": "days", "min_value": 0, "max_value": 90, "allowed_values": null, "default_value": 7, "scope_kind": "platform+tenant", "impact": "high", "approval": "maker_checker", "evidence_required": false, "env_override": null, "cache_s": 30, "enforced": true},
{"key": "crm.plan.renew_message", "app": "crm", "area": "plan", "label": "CRM plan ended: how to renew (message)", "description": "The sentence that tells an agency how to renew the CRM, shown on the banner while its plan has ended but the grace days run, and on the \"Your CRM plan has ended\" page after them, one text per language: {\"en\": \"...\", \"vi\": \"...\"}. An administrator may give one agency its own wording (for example its account manager's name). Read by app/plan_lapse.py.", "value_type": "json", "unit": null, "min_value": null, "max_value": null, "allowed_values": null, "default_value": {"en": "Contact Adventure Asia to renew the CRM. The agency owner can ask for it and export the agency's data from this page.", "vi": "Liên hệ Adventure Asia để gia hạn CRM. Chủ đại lý có thể gửi yêu cầu gia hạn và xuất dữ liệu của đại lý ngay tại trang này."}, "scope_kind": "platform+tenant", "impact": "low", "approval": "single", "evidence_required": false, "env_override": null, "cache_s": 30, "enforced": true}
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
    IF (SELECT count(*) FROM crm.setting_definition WHERE key LIKE 'crm.plan.%') < 2 THEN
        RAISE EXCEPTION 'crm-092: the plan lapse settings are not defined';
    END IF;
END $$;

INSERT INTO shared.schema_versions (version, applied_at, description)
VALUES ('crm-092', now(), 'AA-1189 plan lapse settings: crm.plan.lapse_grace_days (days an agency keeps the CRM after its plan ended), crm.plan.renew_message (how to renew)')
ON CONFLICT (version) DO NOTHING;

COMMIT;
