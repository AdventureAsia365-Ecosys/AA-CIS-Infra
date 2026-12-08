-- Migration crm-098: the switch and the limits of the CRM serve route of the cross-app open-item counts,
-- GET /crm/workqueue/v1/counts (route class workqueue): crm.ops.workqueue.* (root ADR 0025 decision 6.7, threat T17).
--
-- Owner: AA-Partner (api/migrations/098_crm_workqueue_serve_settings.sql). AA-CIS-Infra db/migrations/crm/ holds the
-- byte copy Migration Apply runs. Key crm-098 (the next free CRM number at lane time, S308 wave 2); if the numbers move,
-- renumber: file name, this header, Guard 0 and the registration below, and the tests that name it (git grep '098_'
-- and 'crm-098').
--
-- Why: the route answers the CIS and Booking Today relays with CRM counts. ADR 0025 6.7: its switch and limits are
-- administrator-edited settings, never constants. Turning it OFF is one action that applies at once (approval single:
-- no second approver, no effective date), so the tech lead cuts the edge without a deploy; only crm-platform-admin may
-- change a CRM setting (POST /crm/ops/v1/settings/..., relayed by CIS Platform > Settings, CRM tab, which itself needs
-- the CIS admin role), and every change leaves its CRM settings audit row (who, when, before, after). The code
-- (app/auth/workqueue_guard.py Limits) clamps the values whatever is stored and reads the switch as off outside
-- dev / test / local until root ADR 0025 Phase B is live (PHASE_B_LIVE).
--
-- What:
--   1. Three crm.setting_definition rows (settings-seed block, read by api/scripts/gen_settings_defaults.py into
--      app/platform_settings/compiled_defaults.json; guides in app/platform_settings/guides.json; reader shipped in
--      this PR), area ops, platform only, single approval, enforced:
--        crm.ops.workqueue.serve_enabled               bool  true  (on: Dev runs all six edges, ADR 0025 Note S308)
--        crm.ops.workqueue.serve_per_minute            int   30    (1-120, per person and minute, per ECS task)
--        crm.ops.workqueue.serve_per_client_per_minute int   300   (10-3000, per peer client and minute, per task)
--   2. Register crm-098.
--
-- Behaviour on apply: none for running code (the reader serves the compiled defaults, the same values, until a value
-- is approved).
--
-- Class: contract (INSERT of config rows into an existing table; no '-- migrate:' directive). Shipped with its reader in
-- the code PR like crm-097: the reader falls back to the compiled defaults and readiness does not wait for crm-098
-- (root ADR 0017a). No new table (no DM-7.1 row), no personal data, no crm.erase_subject change.
--
-- Rollback (a new forward migration, after the code is reverted): DELETE FROM crm.setting_value /
-- crm.setting_definition WHERE key LIKE 'crm.ops.workqueue.%', as crm_owner.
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
        RAISE EXCEPTION 'crm-098: must run as crm_owner (Migration Apply live-owner switch), runs as %', current_user;
    END IF;
    IF NOT EXISTS (SELECT 1 FROM shared.schema_versions WHERE version = 'crm-064') THEN
        RAISE EXCEPTION 'crm-098: crm-064 (the settings registry) lands first';
    END IF;
    IF EXISTS (SELECT 1 FROM shared.schema_versions
                WHERE version = 'crm-098' AND description NOT LIKE 'CRM workqueue serve settings:%') THEN
        RAISE EXCEPTION 'crm-098: the key crm-098 is already held by another migration: renumber one';
    END IF;
END $$;

-- ── 1. The serve switch and limits ───────────────────────────────────────────────────────────────
-- settings-seed:begin (api/scripts/gen_settings_defaults.py reads the JSON array of the dollar-quoted seed)
INSERT INTO crm.setting_definition
    (key, app, area, label, description, value_type, unit, min_value, max_value, allowed_values, default_value,
     scope_kind, impact, approval, evidence_required, env_override, cache_s, enforced)
SELECT s.key, s.app, s.area, s.label, s.description, s.value_type, s.unit, s.min_value, s.max_value, s.allowed_values,
       s.default_value, s.scope_kind, s.impact, s.approval, s.evidence_required, s.env_override, s.cache_s, s.enforced
  FROM jsonb_to_recordset($seed$
[
{"key": "crm.ops.workqueue.serve_enabled", "app": "crm", "area": "ops", "label": "Cross-app counts: the CRM answers the CIS and Booking Today", "description": "On: GET /crm/workqueue/v1/counts answers the Today pages of CIS and Booking with how many items wait for the person in the CRM (counts only: no names, money, ids or text), for the CIS admin and Booking staff sign-in only. Off: the route answers 503 workqueue_disabled at once and the other apps show the CRM chip as unavailable. One administrator action turns it off, with no second approver. Outside the Dev environment the route stays off whatever this says until the audience-bound token of the cross-app counts is live (a code change). Another CRM task sees a change within its 30-second cache. Read by app/auth/workqueue_guard.py on every request.", "value_type": "bool", "unit": null, "min_value": null, "max_value": null, "allowed_values": null, "default_value": true, "scope_kind": "platform", "impact": "high", "approval": "single", "evidence_required": false, "env_override": null, "cache_s": 30, "enforced": true},
{"key": "crm.ops.workqueue.serve_per_minute", "app": "crm", "area": "ops", "label": "Cross-app counts: requests per person and minute", "description": "How many count requests one person (one sign-in identity) may send to GET /crm/workqueue/v1/counts in a minute, 1 to 120; one more gets 429 with Retry-After. The window is kept in memory per CRM task, so with two tasks the effective limit is twice this value. Read by app/auth/workqueue_guard.py on every request.", "value_type": "int", "unit": "requests", "min_value": 1, "max_value": 120, "allowed_values": null, "default_value": 30, "scope_kind": "platform", "impact": "medium", "approval": "single", "evidence_required": false, "env_override": null, "cache_s": 30, "enforced": true},
{"key": "crm.ops.workqueue.serve_per_client_per_minute", "app": "crm", "area": "ops", "label": "Cross-app counts: requests per calling app and minute", "description": "How many count requests all people of one calling app together (the CIS admin sign-in, or the Booking staff sign-in) may send to GET /crm/workqueue/v1/counts in a minute, 10 to 3000; one more gets 429 with Retry-After. A request refused by the per-person limit does not count here. The window is kept in memory per CRM task. Read by app/auth/workqueue_guard.py on every request.", "value_type": "int", "unit": "requests", "min_value": 10, "max_value": 3000, "allowed_values": null, "default_value": 300, "scope_kind": "platform", "impact": "medium", "approval": "single", "evidence_required": false, "env_override": null, "cache_s": 30, "enforced": true}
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
         WHERE key IN ('crm.ops.workqueue.serve_enabled', 'crm.ops.workqueue.serve_per_minute',
                       'crm.ops.workqueue.serve_per_client_per_minute')
           AND approval = 'single' AND scope_kind = 'platform') <> 3 THEN
        RAISE EXCEPTION 'crm-098: the workqueue serve settings are not all defined';
    END IF;
END $$;

INSERT INTO shared.schema_versions (version, applied_at, description)
VALUES ('crm-098', now(), 'CRM workqueue serve settings: the switch and the per-person and per-client limits of GET /crm/workqueue/v1/counts')
ON CONFLICT (version) DO NOTHING;

COMMIT;
