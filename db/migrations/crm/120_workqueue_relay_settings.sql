-- Migration crm-120: AA-1390 (root ADR 0025 decision 6.7) — the switch and the limits of the CRM relay,
-- GET /crm/staff/v1/today/peers: the AA staff console asking CIS and Booking for the open-item counts of the signed-in
-- person. Five keys beside the serve side's three of crm-098: crm.ops.workqueue.relay_*.
--
-- Owner: AA-Partner (api/migrations/120_workqueue_relay_settings.sql). AA-CIS-Infra db/migrations/crm/ holds the
-- byte copy Migration Apply runs. The number is assigned at ship (tools/github/mig_number.py).
--
-- Why: the relay's switch and limits are administrator-edited settings, never constants. Turning it OFF is one action
-- that applies at once (approval single: no second approver, no effective date), so the edge is cut without a deploy;
-- only crm-platform-admin may change a CRM setting, and every change leaves its CRM settings audit row. Same bounds and
-- values as the Booking relay (bk-113) and the CIS relay (591), so every direction behaves alike. The code
-- (app/workqueue_relay_settings.py) clamps the values whatever is stored and reads the switch as off when the settings
-- were not read from the database, and outside dev / test / local until root ADR 0025 Phase B is live.
--
-- What:
--   1. Five crm.setting_definition rows (settings-seed block, read by api/scripts/gen_settings_defaults.py into
--      app/platform_settings/compiled_defaults.json; guides in app/platform_settings/guides.json; reader shipped in
--      this PR), area ops, platform only, single approval, no env override, enforced, cache 30 s:
--        crm.ops.workqueue.relay_enabled       bool  true
--        crm.ops.workqueue.relay_fresh_s       int   60    (10-300 seconds a count is reused without asking again)
--        crm.ops.workqueue.relay_stale_max_s   int   900   (0-900 seconds an older count may show on a failure)
--        crm.ops.workqueue.relay_timeout_ms    int   2000  (500-3000 milliseconds, one total limit per app)
--        crm.ops.workqueue.relay_max_parallel  int   8     (1-32 calls to one app at once, per ECS task)
--   2. Register crm-120.
--
-- Behaviour on apply: none for running code (the reader serves the compiled defaults, the same values, until a value
-- is approved).
--
-- Class: contract (INSERT of config rows into an existing table; no migrate directive line). Shipped with its reader in
-- one PR like crm-098: the reader falls back to the compiled defaults and readiness does not wait for it
-- (root ADR 0017a). No new table (no DM-7.1 row), no personal data, no crm.erase_subject change.
--
-- Rollback (a new forward migration, after the code is reverted): remove the setting_value and setting_definition rows
-- of the five keys above, as crm_owner.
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
        RAISE EXCEPTION 'crm-120: must run as crm_owner (Migration Apply live-owner switch), runs as %', current_user;
    END IF;
    IF NOT EXISTS (SELECT 1 FROM shared.schema_versions WHERE version = 'crm-064') THEN
        RAISE EXCEPTION 'crm-120: crm-064 (the settings registry) lands first';
    END IF;
    IF EXISTS (SELECT 1 FROM shared.schema_versions
                WHERE version = 'crm-120' AND description NOT LIKE 'AA-1390 workqueue relay settings:%') THEN
        RAISE EXCEPTION 'crm-120: the key crm-120 is already held by another migration (not AA-1390): renumber one';
    END IF;
END $$;

-- ── 1. The relay switch and limits ─────────────────────────────────────────────────────────────────
-- settings-seed:begin (api/scripts/gen_settings_defaults.py reads the JSON array of the dollar-quoted seed)
INSERT INTO crm.setting_definition
    (key, app, area, label, description, value_type, unit, min_value, max_value, allowed_values, default_value,
     scope_kind, impact, approval, evidence_required, env_override, cache_s, enforced)
SELECT s.key, s.app, s.area, s.label, s.description, s.value_type, s.unit, s.min_value, s.max_value, s.allowed_values,
       s.default_value, s.scope_kind, s.impact, s.approval, s.evidence_required, s.env_override, s.cache_s, s.enforced
  FROM jsonb_to_recordset($seed$
[
{"key": "crm.ops.workqueue.relay_enabled", "app": "crm", "area": "ops", "label": "Cross-app counts: the CRM staff console asks CIS and Booking", "description": "On: the Today page and the Apps menu of the AA staff console ask CIS and Booking how many items wait for the signed-in person there, with that person's own sign-in, and show them with a link (counts only: no names, money, ids or text). Off: the CRM asks no other app, Today shows CRM work only and the Apps menu keeps its plain links. One administrator action turns it off, with no second approver; every change is in the audit log. Outside the Dev environment the CRM asks nobody whatever this says until the audience-bound token of the cross-app counts is live (a code change). Another CRM task sees a change within its 30-second cache. Whether the CRM answers the other apps is its own setting. Read by app/workqueue_relay_settings.py on every request of GET /crm/staff/v1/today/peers.", "value_type": "bool", "unit": null, "min_value": null, "max_value": null, "allowed_values": null, "default_value": true, "scope_kind": "platform", "impact": "high", "approval": "single", "evidence_required": false, "env_override": null, "cache_s": 30, "enforced": true},
{"key": "crm.ops.workqueue.relay_fresh_s", "app": "crm", "area": "ops", "label": "Cross-app counts: seconds a relayed count is reused", "description": "How many seconds the AA staff console reuses the counts CIS or Booking gave for a person before it asks again, 10 to 300. The counts are kept in memory per CRM task, per person, never in the database. A decision made in the other app can show in the count this much later; the linked list is always right. Read by app/workqueue_relay_settings.py on every request of GET /crm/staff/v1/today/peers.", "value_type": "int", "unit": "seconds", "min_value": 10, "max_value": 300, "allowed_values": null, "default_value": 60, "scope_kind": "platform", "impact": "low", "approval": "single", "evidence_required": false, "env_override": null, "cache_s": 30, "enforced": true},
{"key": "crm.ops.workqueue.relay_stale_max_s", "app": "crm", "area": "ops", "label": "Cross-app counts: oldest count shown when an app does not answer", "description": "When CIS or Booking does not answer, the AA staff console may still show its last counts while they are at most this many seconds old, 0 to 900, always with the time they were taken. Older than that, or with 0, the page says the app did not answer and shows no number (never a zero). Read by app/workqueue_relay_settings.py on every request of GET /crm/staff/v1/today/peers.", "value_type": "int", "unit": "seconds", "min_value": 0, "max_value": 900, "allowed_values": null, "default_value": 900, "scope_kind": "platform", "impact": "low", "approval": "single", "evidence_required": false, "env_override": null, "cache_s": 30, "enforced": true},
{"key": "crm.ops.workqueue.relay_timeout_ms", "app": "crm", "area": "ops", "label": "Cross-app counts: how long the CRM waits for another app", "description": "The longest time in milliseconds the AA staff console waits for one other app's counts, 500 to 3000, the wait for a free slot included. After it the page shows the last counts with their time, or says the app did not answer. The CRM rows never wait for it. Read by app/workqueue_relay_settings.py on every request of GET /crm/staff/v1/today/peers.", "value_type": "int", "unit": "milliseconds", "min_value": 500, "max_value": 3000, "allowed_values": null, "default_value": 2000, "scope_kind": "platform", "impact": "medium", "approval": "single", "evidence_required": false, "env_override": null, "cache_s": 30, "enforced": true},
{"key": "crm.ops.workqueue.relay_max_parallel", "app": "crm", "area": "ops", "label": "Cross-app counts: requests to one app at the same time", "description": "How many count requests one CRM task may have open to one other app at the same moment, 1 to 32. A request over the limit waits for a free slot inside its own waiting time. Requests of one person that arrive together share one call. Read by app/workqueue_relay_settings.py on every request of GET /crm/staff/v1/today/peers.", "value_type": "int", "unit": "requests", "min_value": 1, "max_value": 32, "allowed_values": null, "default_value": 8, "scope_kind": "platform", "impact": "medium", "approval": "single", "evidence_required": false, "env_override": null, "cache_s": 30, "enforced": true}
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
         WHERE key IN ('crm.ops.workqueue.relay_enabled',
                       'crm.ops.workqueue.relay_fresh_s',
                       'crm.ops.workqueue.relay_stale_max_s',
                       'crm.ops.workqueue.relay_timeout_ms',
                       'crm.ops.workqueue.relay_max_parallel')
           AND app = 'crm' AND area = 'ops' AND approval = 'single' AND scope_kind = 'platform' AND enforced) <> 5 THEN
        RAISE EXCEPTION 'crm-120: the workqueue relay settings are not the settings of this file';
    END IF;
END $$;

INSERT INTO shared.schema_versions (version, applied_at, description)
VALUES ('crm-120', now(), 'AA-1390 workqueue relay settings: the switch and the limits of GET /crm/staff/v1/today/peers')
ON CONFLICT (version) DO NOTHING;

COMMIT;
