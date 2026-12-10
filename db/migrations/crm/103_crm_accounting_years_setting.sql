-- Migration crm-103: AA-1398 — the years an agency is told to keep its accounting records become a CRM setting the
-- tech lead edits on CIS Platform > Settings (CRM tab), maker-checker (tech lead S279: every period and window is an
-- admin-editable setting, never a code literal).
--
-- Owner: AA-Partner (api/migrations/103_crm_accounting_years_setting.sql). AA-CIS-Infra db/migrations/crm/ holds the
-- byte copy Migration Apply runs. Key crm-103; if the number moves, renumber: file name, this header, Guard 0, the
-- registration below and the tests that name it (git grep '103_' and 'crm-103').
--
-- What:
--   1. One crm.setting_definition row (settings-seed block, read by api/scripts/gen_settings_defaults.py into
--      app/platform_settings/compiled_defaults.json; guide in app/platform_settings/guides.json; reader shipped in
--      this PR, app/lifecycle/window.py), area retention, platform scope, impact high, maker_checker:
--        crm.retention.accounting_years  (10 years, floor 10 = the longest class of the Vietnamese Accounting Law
--                                         88/2015 Art. 41(5)(b), max 30): the period the trip page, the line and
--                                         supplier refusals, Settings > Data and privacy, the offboarding steps and
--                                         the plan-ended page name, and the offboarding receipt records.
--   2. Register crm-103.
--
-- Behaviour on apply: none for running code (the reader serves the compiled default, the same value, until a value is
-- approved). The setting never makes the CRM delete a record earlier: an accounting record leaves only with its
-- agency (crm-100).
--
-- Class: contract (INSERT of a config row into an existing table; no '-- migrate:' directive). Shipped with its reader
-- in the code PR like crm-097 and crm-099: the reader falls back to the compiled default and readiness does not wait
-- for crm-103 (root ADR 0017a). It was item 6 of crm-100 until the S310 ship-shape pass: a migration-only PR must not
-- seed a setting whose reader ships later (the settings lint refuses a seeded setting without a reader). No new table
-- (no DM-7.1 row), no personal data, no crm.erase_subject change.
--
-- Rollback (a new forward migration, after the code is reverted): DELETE FROM crm.setting_value /
-- crm.setting_definition WHERE key = 'crm.retention.accounting_years', as crm_owner.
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
        RAISE EXCEPTION 'crm-103: must run as crm_owner (Migration Apply live-owner switch), runs as %', current_user;
    END IF;
    IF NOT EXISTS (SELECT 1 FROM shared.schema_versions WHERE version = 'crm-064') THEN
        RAISE EXCEPTION 'crm-103: crm-064 (the settings registry) lands first';
    END IF;
    IF EXISTS (SELECT 1 FROM shared.schema_versions
                WHERE version = 'crm-103' AND description NOT LIKE 'CRM accounting years setting:%') THEN
        RAISE EXCEPTION 'crm-103: the key crm-103 is already held by another migration: renumber one';
    END IF;
END $$;

-- ── 1. The accounting retention period ──────────────────────────────────────────────────────────
-- settings-seed:begin (api/scripts/gen_settings_defaults.py reads the JSON array of the dollar-quoted seed)
INSERT INTO crm.setting_definition
    (key, app, area, label, description, value_type, unit, min_value, max_value, allowed_values, default_value,
     scope_kind, impact, approval, evidence_required, env_override, cache_s, enforced)
SELECT s.key, s.app, s.area, s.label, s.description, s.value_type, s.unit, s.min_value, s.max_value, s.allowed_values,
       s.default_value, s.scope_kind, s.impact, s.approval, s.evidence_required, s.env_override, s.cache_s, s.enforced
  FROM jsonb_to_recordset($seed$
[
{"key": "crm.retention.accounting_years", "app": "crm", "area": "retention", "label": "Accounting records: years the agency keeps its export", "description": "How many years from the end of the fiscal year an agency is told to keep its accounting records (invoices with a number, payments, refunds, cancellation charges, commissions, supplier bills): the trip page, the line and supplier refusals, Settings > Data and privacy, the offboarding steps and the plan-ended page word the period with this value, and the offboarding receipt records it. The floor is the longest period of the Vietnamese accounting law (Accounting Law 88/2015 Art. 41(5)(b), 10 years); raise it only when an agency's law asks for longer. It never shortens how long the CRM keeps a record: a record leaves only with its agency. Read by app/lifecycle/window.py.", "value_type": "int", "unit": "years", "min_value": 10, "max_value": 30, "allowed_values": null, "default_value": 10, "scope_kind": "platform", "impact": "high", "approval": "maker_checker", "evidence_required": false, "env_override": null, "cache_s": 30, "enforced": true}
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
    IF NOT EXISTS (SELECT 1 FROM crm.setting_definition WHERE key = 'crm.retention.accounting_years') THEN
        RAISE EXCEPTION 'crm-103: the accounting years setting is not defined';
    END IF;
END $$;

INSERT INTO shared.schema_versions (version, applied_at, description)
VALUES ('crm-103', now(), 'CRM accounting years setting: the years an agency keeps its accounting records (AA-1398)')
ON CONFLICT (version) DO NOTHING;

COMMIT;
