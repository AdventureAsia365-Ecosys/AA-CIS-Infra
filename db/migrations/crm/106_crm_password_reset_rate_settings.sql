-- Migration crm-106: AA-1276 — the two limits of the CRM web's own "Forgot password" page become CRM settings the
-- tech lead edits on CIS Platform > Settings (CRM tab), maker-checker (tech lead S279: every limit is an admin-editable
-- setting, never a code literal).
--
-- Owner: AA-Partner (api/migrations/106_crm_password_reset_rate_settings.sql). AA-CIS-Infra db/migrations/crm/ holds
-- the byte copy Migration Apply runs. Key crm-106; if the number moves, renumber: file name, this header, Guard 0, the
-- registration below and the tests that name it (git grep '106_' and 'crm-106').
--
-- What:
--   1. Two crm.setting_definition rows (settings-seed block, read by api/scripts/gen_settings_defaults.py into
--      app/platform_settings/compiled_defaults.json; guides in app/platform_settings/guides.json; reader shipped in
--      this PR, app/routers/password_reset.py through app/main.py), area rate_limit, platform scope, impact medium,
--      maker_checker, 0 = the limit is off:
--        crm.rate.password_reset_per_address_per_hour  (5)   code requests, and separately new-password attempts,
--                                                            per e-mail address (the web sends a one-way digest of
--                                                            the address, never the address) per hour;
--        crm.rate.password_reset_per_ip_per_hour       (30)  code requests and new-password attempts together per
--                                                            visitor address per hour, counted by the CRM web on
--                                                            the address CloudFront saw for the browser (the API
--                                                            states the value to the web in a response header; it
--                                                            cannot see the visitor behind the web's NAT).
--   2. Register crm-106.
--
-- Behaviour on apply: none for running code (the reader serves the compiled default, the same value, until a value is
-- approved).
--
-- Class: contract (INSERT of config rows into an existing table; no migrate directive line). Shipped with its reader
-- in the code PR like crm-103: the reader falls back to the compiled default and readiness does not wait for crm-106
-- (root ADR 0017a); a migration-only PR must not seed a setting whose reader ships later (the settings lint refuses a
-- seeded setting without a reader). No new table (no DM-7.1 row), no personal data, no crm.erase_subject change.
--
-- Rollback (a new forward migration, after the code is reverted): DELETE FROM crm.setting_value /
-- crm.setting_definition WHERE key IN the two keys above, as crm_owner.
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
        RAISE EXCEPTION 'crm-106: must run as crm_owner (Migration Apply live-owner switch), runs as %', current_user;
    END IF;
    IF NOT EXISTS (SELECT 1 FROM shared.schema_versions WHERE version = 'crm-064') THEN
        RAISE EXCEPTION 'crm-106: crm-064 (the settings registry) lands first';
    END IF;
    IF EXISTS (SELECT 1 FROM shared.schema_versions
                WHERE version = 'crm-106' AND description NOT LIKE 'CRM password reset limits:%') THEN
        RAISE EXCEPTION 'crm-106: the key crm-106 is already held by another migration: renumber one';
    END IF;
END $$;

-- ── 1. The two limits of the own "Forgot password" page ──────────────────────────────────────────
-- settings-seed:begin (api/scripts/gen_settings_defaults.py reads the JSON array of the dollar-quoted seed)
INSERT INTO crm.setting_definition
    (key, app, area, label, description, value_type, unit, min_value, max_value, allowed_values, default_value,
     scope_kind, impact, approval, evidence_required, env_override, cache_s, enforced)
SELECT s.key, s.app, s.area, s.label, s.description, s.value_type, s.unit, s.min_value, s.max_value, s.allowed_values,
       s.default_value, s.scope_kind, s.impact, s.approval, s.evidence_required, s.env_override, s.cache_s, s.enforced
  FROM jsonb_to_recordset($seed$
[
{"key": "crm.rate.password_reset_per_address_per_hour", "app": "crm", "area": "rate_limit", "label": "Password reset per e-mail address", "description": "How many times one e-mail address may ask for a password reset code, and separately how many new-password attempts it may make, per hour on the CRM web's own Forgot password page; 0 turns the limit off. Above it the page says to try again later, the same answer whether or not the address has an account. Counted in the API's memory on a one-way digest of the address (the address itself never reaches the API). Read by app/routers/password_reset.py.", "value_type": "int", "unit": "requests/hour", "min_value": 0, "max_value": 1000, "allowed_values": null, "default_value": 5, "scope_kind": "platform", "impact": "medium", "approval": "maker_checker", "evidence_required": false, "env_override": null, "cache_s": 30, "enforced": true},
{"key": "crm.rate.password_reset_per_ip_per_hour", "app": "crm", "area": "rate_limit", "label": "Password reset per visitor address", "description": "How many password reset steps (code requests and new-password attempts together) one visitor address may make per hour on the CRM web's own Forgot password page; 0 turns the limit off. Above it the page says to try again later. Counted by the CRM web on the address CloudFront saw for the browser (IPv6 per /64), in each web task's memory; read by app/routers/password_reset.py, which states the value to the web on every answer.", "value_type": "int", "unit": "requests/hour", "min_value": 0, "max_value": 10000, "allowed_values": null, "default_value": 30, "scope_kind": "platform", "impact": "medium", "approval": "maker_checker", "evidence_required": false, "env_override": null, "cache_s": 30, "enforced": true}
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
         WHERE key IN ('crm.rate.password_reset_per_address_per_hour', 'crm.rate.password_reset_per_ip_per_hour')) <> 2 THEN
        RAISE EXCEPTION 'crm-106: the password reset limits are not defined';
    END IF;
END $$;

INSERT INTO shared.schema_versions (version, applied_at, description)
VALUES ('crm-106', now(), 'CRM password reset limits: per e-mail address and per visitor address per hour (AA-1276)')
ON CONFLICT (version) DO NOTHING;

COMMIT;
