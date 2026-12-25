-- Migration crm-110: AA-1334 — the aging buckets of the receivables on the CRM's Payments page, as a CRM setting the tech
-- lead edits on the CIS Platform > Settings page (CRM tab) (tech lead S279: a threshold is an admin-editable setting,
-- never a code literal).
--
-- Owner: AA-Partner (api/migrations/110_crm_receivables_aging_setting.sql). AA-CIS-Infra db/migrations/crm/ holds the
-- byte copy Migration Apply runs. Key crm-110; if the number moves, renumber: file name, this header, Guard 0 and the
-- registration below, and the references (git grep '110_' and 'crm-110'; tools/github/mig_number.py does it at ship).
--
-- What:
--   1. One crm.setting_definition row, area "payments" (settings-seed block, read by
--      api/scripts/gen_settings_defaults.py into app/platform_settings/compiled_defaults.json; guide in
--      app/platform_settings/guides.json; reader shipped in this PR, app/invoices/aging.py):
--        crm.payments.aging_bucket_days  json list, platform: the last day of each overdue bucket. Default
--                                        [30, 60, 90]: not due, 1-30, 31-60, 61-90 and 91 days or more overdue.
--   2. Register crm-110.
--
-- Behaviour on apply: none for running code (the reader serves the compiled default, the same value, until a value is
-- approved).
--
-- Class: contract (INSERT of a config row into an existing table; no migrate directive line). Shipped with its reader
-- in the API PR like crm-106 and crm-108: the reader falls back to the compiled default and readiness does not wait
-- for crm-110 (root ADR 0017a). No new table (no DM-7.1 row), no personal data, no crm.erase_subject change.
--
-- Rollback (a new forward migration, after the code is reverted): remove the setting_value and setting_definition rows
-- of the key 'crm.payments.aging_bucket_days', as crm_owner.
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
        RAISE EXCEPTION 'crm-110: must run as crm_owner (Migration Apply live-owner switch), runs as %', current_user;
    END IF;
    IF NOT EXISTS (SELECT 1 FROM shared.schema_versions WHERE version = 'crm-064') THEN
        RAISE EXCEPTION 'crm-110: crm-064 (the settings registry) lands first';
    END IF;
    IF EXISTS (SELECT 1 FROM shared.schema_versions
                WHERE version = 'crm-110' AND description NOT LIKE 'AA-1334 receivables aging setting:%') THEN
        RAISE EXCEPTION 'crm-110: the key crm-110 is already held by another migration (not AA-1334): renumber one';
    END IF;
END $$;

-- ── 1. The aging buckets setting ─────────────────────────────────────────────────────────────────
-- settings-seed:begin (api/scripts/gen_settings_defaults.py reads the JSON array of the dollar-quoted seed)
INSERT INTO crm.setting_definition
    (key, app, area, label, description, value_type, unit, min_value, max_value, allowed_values, default_value,
     scope_kind, impact, approval, evidence_required, env_override, cache_s, enforced)
SELECT s.key, s.app, s.area, s.label, s.description, s.value_type, s.unit, s.min_value, s.max_value, s.allowed_values,
       s.default_value, s.scope_kind, s.impact, s.approval, s.evidence_required, s.env_override, s.cache_s, s.enforced
  FROM jsonb_to_recordset($seed$
[
{"key": "crm.payments.aging_bucket_days", "app": "crm", "area": "payments", "label": "Receivables aging buckets (days overdue)", "description": "The last day of each overdue bucket on the CRM's Payments page, in days after the due date, as a JSON list of 1 to 5 whole numbers from 1 to 365 that go up (for example [30, 60, 90]: 1-30, 31-60, 61-90 and 91 days or more). Read by app/invoices/aging.py.", "value_type": "json", "unit": null, "min_value": 1, "max_value": 365, "allowed_values": null, "default_value": [30, 60, 90], "scope_kind": "platform", "impact": "low", "approval": "single", "evidence_required": false, "env_override": null, "cache_s": 30, "enforced": true}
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
    IF NOT EXISTS (SELECT 1 FROM crm.setting_definition WHERE key = 'crm.payments.aging_bucket_days') THEN
        RAISE EXCEPTION 'crm-110: the aging buckets setting is not defined';
    END IF;
END $$;

INSERT INTO shared.schema_versions (version, applied_at, description)
VALUES ('crm-110', now(), 'AA-1334 receivables aging setting: crm.payments.aging_bucket_days (the overdue buckets of the Payments page)')
ON CONFLICT (version) DO NOTHING;

COMMIT;
