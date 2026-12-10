-- Migration crm-099: the growth stop of the CRM retention runs (data standards DM-7.2: a scheduled deletion run stops
-- when it would touch more than twice the previous run's count) gets its multiplier and floors as CRM settings the
-- tech lead edits on CIS Platform > Settings (CRM tab), maker-checker (tech lead S279: every threshold, floor and
-- multiplier is an admin-editable setting, never a code literal).
--
-- Owner: AA-Partner (api/migrations/099_crm_retention_growth_settings.sql). AA-CIS-Infra db/migrations/crm/ holds the
-- byte copy Migration Apply runs. Key crm-099; if the number moves, renumber: file name, this header, Guard 0, the
-- registration below and the tests that name it (git grep '099_' and 'crm-099').
--
-- What:
--   1. Three crm.setting_definition rows (settings-seed block, read by api/scripts/gen_settings_defaults.py into
--      app/platform_settings/compiled_defaults.json; guides in app/platform_settings/guides.json; readers shipped in
--      this PR, app/lifecycle/growth.py), area retention, platform scope, impact high, maker_checker:
--        crm.retention.growth_factor           (2: the run stops above 2x the previous run's count),
--        crm.retention.lifecycle_growth_floor  (500 items due per agency: one batch of crm_lifecycle, the same
--                                               floor semantics as the CIS / Booking retention kinds, one batch;
--                                               the count is every item due, uncapped),
--        crm.retention.audit_growth_floor      (1 monthly audit partition: the normal monthly drop always passes).
--   2. Register crm-099.
--
-- Behaviour on apply: none for running code (the readers serve the compiled defaults, the same values, until a value
-- is approved). The growth stop itself acts only on a live run (both delete keys off: Terraform floor and the admin
-- dry-run switch).
--
-- Class: contract (INSERT of config rows into an existing table; no '-- migrate:' directive). Shipped with its readers
-- in the code PR like crm-090, crm-092, crm-095 and crm-097: the readers fall back to the compiled defaults and
-- readiness does not wait for crm-099 (root ADR 0017a). No new table (no DM-7.1 row), no personal data, no
-- crm.erase_subject change.
--
-- Rollback (a new forward migration, after the code is reverted): DELETE FROM crm.setting_value /
-- crm.setting_definition WHERE key IN (the three keys above), as crm_owner.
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
        RAISE EXCEPTION 'crm-099: must run as crm_owner (Migration Apply live-owner switch), runs as %', current_user;
    END IF;
    IF NOT EXISTS (SELECT 1 FROM shared.schema_versions WHERE version = 'crm-064') THEN
        RAISE EXCEPTION 'crm-099: crm-064 (the settings registry) lands first';
    END IF;
    IF EXISTS (SELECT 1 FROM shared.schema_versions
                WHERE version = 'crm-099' AND description NOT LIKE 'CRM retention growth stop settings:%') THEN
        RAISE EXCEPTION 'crm-099: the key crm-099 is already held by another migration: renumber one';
    END IF;
END $$;

-- ── 1. The growth stop settings ──────────────────────────────────────────────────────────────────
-- settings-seed:begin (api/scripts/gen_settings_defaults.py reads the JSON array of the dollar-quoted seed)
INSERT INTO crm.setting_definition
    (key, app, area, label, description, value_type, unit, min_value, max_value, allowed_values, default_value,
     scope_kind, impact, approval, evidence_required, env_override, cache_s, enforced)
SELECT s.key, s.app, s.area, s.label, s.description, s.value_type, s.unit, s.min_value, s.max_value, s.allowed_values,
       s.default_value, s.scope_kind, s.impact, s.approval, s.evidence_required, s.env_override, s.cache_s, s.enforced
  FROM jsonb_to_recordset($seed$
[
{"key": "crm.retention.growth_factor", "app": "crm", "area": "retention", "label": "Retention runs: stop above this many times the previous run", "description": "A live CRM retention run (the daily agency data lifecycle, per agency, and the daily audit partition drop) first counts what it has due for deletion (the agency lifecycle: every item past its window, not only the batch one run deletes). When that count is above this many times the previous run's count (and above the floor of its kind), it deletes nothing, writes the stop reason in its job result and e-mails AA operations; the next runs stop the same way until the count is approved (a dry run checked, or this value raised for one run). Read by app/lifecycle/growth.py.", "value_type": "int", "unit": "x", "min_value": 1, "max_value": 10, "allowed_values": null, "default_value": 2, "scope_kind": "platform", "impact": "high", "approval": "maker_checker", "evidence_required": false, "env_override": null, "cache_s": 30, "enforced": true},
{"key": "crm.retention.lifecycle_growth_floor", "app": "crm", "area": "retention", "label": "Agency data lifecycle: items that always pass the growth stop", "description": "A live daily data lifecycle run of one agency (form redaction, AI call log and inbox purge, trash purge) that has at most this many items due for deletion (every item past its window, not only the batch of 500 per step one run deletes) never stops on the growth rule, whatever the previous run had due; above it, the run of that agency stops when its due count is more than the multiplier times the previous run's due count. Read by app/lifecycle/growth.py.", "value_type": "int", "unit": "items", "min_value": 0, "max_value": 100000, "allowed_values": null, "default_value": 500, "scope_kind": "platform", "impact": "high", "approval": "maker_checker", "evidence_required": false, "env_override": null, "cache_s": 30, "enforced": true},
{"key": "crm.retention.audit_growth_floor", "app": "crm", "area": "retention", "label": "Audit partition drop: partitions that always pass the growth stop", "description": "A live daily audit retention run that would drop at most this many monthly audit partitions never stops on the growth rule; above it, the run stops when it would drop more than the multiplier times the previous run's count. Read by app/lifecycle/growth.py.", "value_type": "int", "unit": "partitions", "min_value": 0, "max_value": 24, "allowed_values": null, "default_value": 1, "scope_kind": "platform", "impact": "high", "approval": "maker_checker", "evidence_required": false, "env_override": null, "cache_s": 30, "enforced": true}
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
    IF (SELECT count(*) FROM crm.setting_definition
         WHERE key IN ('crm.retention.growth_factor', 'crm.retention.lifecycle_growth_floor',
                       'crm.retention.audit_growth_floor')) <> 3 THEN
        RAISE EXCEPTION 'crm-099: the retention growth stop settings are not all defined';
    END IF;
END $$;

INSERT INTO shared.schema_versions (version, applied_at, description)
VALUES ('crm-099', now(), 'CRM retention growth stop settings: multiplier, lifecycle floor, audit partition floor (DM-7.2)')
ON CONFLICT (version) DO NOTHING;

COMMIT;
