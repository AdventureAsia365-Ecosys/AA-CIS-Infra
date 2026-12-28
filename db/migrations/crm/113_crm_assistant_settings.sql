-- Migration crm-113: AA-704 slice 1 (root ADR 0026) — the twelve settings of the agency assistant, edited by the tech
-- lead on the CIS Platform > Settings page (CRM tab).
--
-- Owner: AA-Partner (api/migrations/113_crm_assistant_settings.sql). AA-CIS-Infra db/migrations/crm/ holds the byte copy
-- Migration Apply runs. Key crm-113; if the number moves, tools/github/mig_number.py renumbers it at ship.
--
-- What:
--   1. Twelve crm.setting_definition rows, area "assistant", every one maker-checker (settings-seed block, read by
--      api/scripts/gen_settings_defaults.py into app/platform_settings/compiled_defaults.json; guides in
--      app/platform_settings/guides.json). The switch crm.assistant.enabled is OFF by default, per platform and agency.
--   2. Register crm-113.
--
-- Behaviour on apply: none (the readers serve the compiled defaults, the same values, until a value is approved; the
-- assistant stays off).
--
-- Class: contract (INSERT of config rows into an existing table; no migrate directive line). Shipped with its readers in
-- the code PR like crm-108 and crm-110: readiness does not wait for it (root ADR 0017a). No new table (no DM-7.1 row),
-- no personal data, no crm.erase_subject change.
--
-- Rollback (a new forward migration, after the code is reverted): remove the setting_value and setting_definition rows
-- of the keys 'crm.assistant.*', as crm_owner.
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
        RAISE EXCEPTION 'crm-113: must run as crm_owner (Migration Apply live-owner switch), runs as %', current_user;
    END IF;
    IF NOT EXISTS (SELECT 1 FROM shared.schema_versions WHERE version = 'crm-064') THEN
        RAISE EXCEPTION 'crm-113: crm-064 (the settings registry) lands first';
    END IF;
    IF EXISTS (SELECT 1 FROM shared.schema_versions
                WHERE version = 'crm-113' AND description NOT LIKE 'AA-704 assistant settings:%') THEN
        RAISE EXCEPTION 'crm-113: the key crm-113 is already held by another migration (not AA-704): renumber one';
    END IF;
END $$;

-- ── 1. The settings ──────────────────────────────────────────────────────────────────────────────
-- settings-seed:begin (api/scripts/gen_settings_defaults.py reads the JSON array of the dollar-quoted seed)
INSERT INTO crm.setting_definition
    (key, app, area, label, description, value_type, unit, min_value, max_value, allowed_values, default_value,
     scope_kind, impact, approval, evidence_required, env_override, cache_s, enforced)
SELECT s.key, s.app, s.area, s.label, s.description, s.value_type, s.unit, s.min_value, s.max_value, s.allowed_values,
       s.default_value, s.scope_kind, s.impact, s.approval, s.evidence_required, s.env_override, s.cache_s, s.enforced
  FROM jsonb_to_recordset($seed$
[
{"key": "crm.assistant.enabled", "app": "crm", "area": "assistant", "label": "Assistant in the agency app", "description": "On: the agency app shows the assistant panel, which answers a member's questions about the app and about their own work (it only reads, it never changes anything). Off by default; switch it on for one agency at a time, after the red-team run and the legal wording. Read by app/assistant/service.py.", "value_type": "bool", "unit": null, "min_value": null, "max_value": null, "allowed_values": null, "default_value": false, "scope_kind": "platform+tenant", "impact": "high", "approval": "maker_checker", "evidence_required": false, "env_override": null, "cache_s": 30, "enforced": true},
{"key": "crm.assistant.month_cap_usd", "app": "crm", "area": "assistant", "label": "Assistant spend cap per month", "description": "The most the assistant may cost in one UTC month over every agency together (model calls and the personal data filter). Checked and reserved before each paid step; at the cap a question is refused. 0 stops the assistant for everyone. Read by app/assistant/usage.py.", "value_type": "usd", "unit": "USD/month", "min_value": 0, "max_value": 50, "allowed_values": null, "default_value": 10, "scope_kind": "platform", "impact": "high", "approval": "maker_checker", "evidence_required": false, "env_override": null, "cache_s": 30, "enforced": true},
{"key": "crm.assistant.turn_reserve_usd", "app": "crm", "area": "assistant", "label": "Assistant reserve per call", "description": "What one running assistant call holds of the monthly cap until its real cost is known, so questions at the same time cannot pass the cap together. Read by app/assistant/usage.py.", "value_type": "usd", "unit": "USD", "min_value": 0.005, "max_value": 0.2, "allowed_values": null, "default_value": 0.02, "scope_kind": "platform", "impact": "medium", "approval": "maker_checker", "evidence_required": false, "env_override": null, "cache_s": 30, "enforced": true},
{"key": "crm.assistant.turns_per_member_day", "app": "crm", "area": "assistant", "label": "Assistant questions per member per day", "description": "How many questions one member may ask the assistant in one UTC day. Read by app/assistant/service.py.", "value_type": "int", "unit": "questions/day", "min_value": 1, "max_value": 500, "allowed_values": null, "default_value": 30, "scope_kind": "platform+tenant", "impact": "medium", "approval": "maker_checker", "evidence_required": false, "env_override": null, "cache_s": 30, "enforced": true},
{"key": "crm.assistant.max_question_chars", "app": "crm", "area": "assistant", "label": "Assistant question length", "description": "The longest question a member may send to the assistant. A longer one is refused before anything is paid. Read by app/assistant/service.py.", "value_type": "int", "unit": "characters", "min_value": 100, "max_value": 2000, "allowed_values": null, "default_value": 500, "scope_kind": "platform", "impact": "medium", "approval": "maker_checker", "evidence_required": false, "env_override": null, "cache_s": 30, "enforced": true},
{"key": "crm.assistant.max_tools_per_turn", "app": "crm", "area": "assistant", "label": "Assistant look-ups per question", "description": "How many of the ten read-only look-ups (tasks, trip status, quota and others) one question may use. Further ones the model names are dropped. Read by app/assistant/plan.py.", "value_type": "int", "unit": "look-ups", "min_value": 1, "max_value": 5, "allowed_values": null, "default_value": 3, "scope_kind": "platform", "impact": "medium", "approval": "maker_checker", "evidence_required": false, "env_override": null, "cache_s": 30, "enforced": true},
{"key": "crm.assistant.tool_timeout_ms", "app": "crm", "area": "assistant", "label": "Assistant look-up time limit", "description": "How long the agency web waits for one look-up before it answers without it. Served to the web by GET /crm/v1/assistant/config.", "value_type": "int", "unit": "ms", "min_value": 500, "max_value": 15000, "allowed_values": null, "default_value": 4000, "scope_kind": "platform", "impact": "medium", "approval": "maker_checker", "evidence_required": false, "env_override": null, "cache_s": 30, "enforced": true},
{"key": "crm.assistant.retrieval_top_k", "app": "crm", "area": "assistant", "label": "Assistant help passages per answer", "description": "How many passages of the guides and help topics are given to the model with one question. Read by app/assistant/corpus.py.", "value_type": "int", "unit": "passages", "min_value": 1, "max_value": 10, "allowed_values": null, "default_value": 5, "scope_kind": "platform", "impact": "medium", "approval": "maker_checker", "evidence_required": false, "env_override": null, "cache_s": 30, "enforced": true},
{"key": "crm.assistant.retrieval_min_score", "app": "crm", "area": "assistant", "label": "Assistant help match floor", "description": "The lowest search score (BM25) at which a help passage is given to the model. With no passage above it and no look-up, the assistant says it has no answer. Read by app/assistant/corpus.py.", "value_type": "numeric", "unit": "score", "min_value": 0, "max_value": 20, "allowed_values": null, "default_value": 1.5, "scope_kind": "platform", "impact": "medium", "approval": "maker_checker", "evidence_required": false, "env_override": null, "cache_s": 30, "enforced": true},
{"key": "crm.assistant.plan_max_tokens", "app": "crm", "area": "assistant", "label": "Assistant planning answer length", "description": "The longest reply, in tokens, of the first model call, which only picks the look-ups. Read by app/llm/stage_caps.py.", "value_type": "int", "unit": "tokens", "min_value": 100, "max_value": 1000, "allowed_values": null, "default_value": 300, "scope_kind": "platform", "impact": "medium", "approval": "maker_checker", "evidence_required": false, "env_override": null, "cache_s": 30, "enforced": true},
{"key": "crm.assistant.answer_max_tokens", "app": "crm", "area": "assistant", "label": "Assistant answer length", "description": "The longest answer, in tokens, the model may write to a member's question. A cut answer is not shown. Read by app/llm/stage_caps.py.", "value_type": "int", "unit": "tokens", "min_value": 200, "max_value": 2000, "allowed_values": null, "default_value": 700, "scope_kind": "platform", "impact": "medium", "approval": "maker_checker", "evidence_required": false, "env_override": null, "cache_s": 30, "enforced": true},
{"key": "crm.assistant.turn_retention_days", "app": "crm", "area": "assistant", "label": "Assistant question history", "description": "How many days a question and its answer are kept (encrypted, with personal details replaced by placeholders) before they are deleted. Shown to members by GET /crm/v1/assistant/config.", "value_type": "int", "unit": "days", "min_value": 7, "max_value": 365, "allowed_values": null, "default_value": 90, "scope_kind": "platform", "impact": "medium", "approval": "maker_checker", "evidence_required": false, "env_override": null, "cache_s": 30, "enforced": true}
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
    IF (SELECT count(*) FROM crm.setting_definition WHERE key LIKE 'crm.assistant.%') <> 12 THEN
        RAISE EXCEPTION 'crm-113: the twelve assistant settings are not defined';
    END IF;
END $$;

INSERT INTO shared.schema_versions (version, applied_at, description)
VALUES ('crm-113', now(), 'AA-704 assistant settings: the twelve crm.assistant.* definitions (switch off by default, month cap 10 USD)')
ON CONFLICT (version) DO NOTHING;

COMMIT;
