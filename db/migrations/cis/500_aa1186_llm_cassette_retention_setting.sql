-- Migration 499: AA-1186 (S298, S295 security audit) — "AI reply cassette: days kept": the window of the new retention
-- job kind retention_llm_cassette (services/retention/policy.py), which deletes raw model replies older than it.
--
-- Why. shared.llm_cassette (CIS 385, AA-900) keeps the raw reply of every provider attempt for replay. Its header and
-- the root retention table (data standards DM-7.1) promise 30 days, but no job ever deleted a row: the S295 audit found
-- the promise unmet. The job kind lands in the same PR; its window is a policy value (tech lead S279: never a code
-- literal), so it is one administrator-edited key, read through WINDOW_SETTINGS like the other retention windows.
--
-- What:
--   1. One row in shared.setting_definition (seed block below, read by scripts/settings/gen_compiled_defaults.py into
--      shared/settings/compiled_defaults.json in this PR), app cis, area retention, scope platform, impact medium,
--      maker-checker, no evidence, no env override, enforced (services/retention/policy.py names the key):
--        cis.retention.llm_cassette_days   int days, 7-180, default 30
--      Its plain label and EN + VI operator guide ship on the seed row (CIS 416 rule).
--   2. Register 499.
--
-- Behaviour on apply. None for running code: no value row is seeded, and the job reads the compiled default (30) until
-- an administrator approves another value. Changing the value later makes the next scheduled run a DRY RUN again
-- (services/jobs/retention_job.py decide_mode compares windows with the last live run). No data changes. DM-6.1: no
-- personal data. DM-7.1: no new table (the cassette's row exists; the root PR of this change names the job).
--
-- Class: CONTRACT (root ADR 0017 decision 3; no migrate directive line): a config row INSERTed into an existing table.
-- Applied on Dev by Infra Migration Apply when the job tables are idle (ADR 0017a). No readiness raise: the reader
-- serves the compiled default while the row is missing, so the code of the same PR may deploy first.
--
-- Number. 499 = CIS main max (498) + 1 on 29/11/2026. If the owner main max + 1 differs at merge, renumber: git grep
-- '500_' and "'500'" (this file, compiled_defaults.json's _generated line, docs/implementation-notes/AA-1186.md).
--
-- Locks. One INSERT ... ON CONFLICT of one row (the definition guard trigger allows the file's role, cis_owner).
-- lock_timeout 5s. Re-runnable: ON CONFLICT DO NOTHING keeps a row an earlier run wrote.
--
-- Rollback (a new forward migration, after the code is reverted): DELETE the key's value rows first, then the key.

BEGIN;
SET LOCAL lock_timeout = '5s';

-- settings-seed:begin (scripts/settings/gen_compiled_defaults.py reads the JSON array of the dollar-quoted seed)
INSERT INTO shared.setting_definition
    (key, app, area, label, description, value_type, unit, min_value, max_value, allowed_values, default_value,
     scope_kind, impact, approval, evidence_required, env_override, cache_s, enforced, guide)
SELECT s.key, s.app, s.area, s.label, s.description, s.value_type, s.unit, s.min_value, s.max_value, s.allowed_values,
       s.default_value, s.scope_kind, s.impact, s.approval, s.evidence_required, s.env_override, s.cache_s, s.enforced,
       s.guide
  FROM jsonb_to_recordset($seed$
[
{"key": "cis.retention.llm_cassette_days", "app": "cis", "area": "retention", "label": "AI reply cassette: days kept", "description": "Days a raw model reply in shared.llm_cassette (the AI gateway's replay cassette) is kept before the retention job retention_llm_cassette deletes it. No archive and no rollup: a replay older than the window re-runs the call. The pilot tenant is not exempt (a cassette row is a replay cache, not tenant state). Changing it makes the next scheduled run a DRY RUN again.", "value_type": "int", "unit": "days", "min_value": 7, "max_value": 180, "allowed_values": null, "default_value": 30, "scope_kind": "platform", "impact": "medium", "approval": "maker_checker", "evidence_required": false, "env_override": null, "cache_s": 30, "enforced": true, "guide": {"en": {"what": "Days each raw AI reply kept for replays and audits is stored before it is deleted for good.", "raise": "Replays and quality audits can re-read older replies at no model cost; more reply text (which may hold agency content) is kept.", "lower": "Replies are deleted sooner, which keeps less personal and agency text; an older replay has to call the model again.", "when": "Keep the default of 30 days, the period the privacy notice and the retention table promise. Raise it only for a dated audit that needs older replies, then set it back.", "example": "With the default of 30 days, a reply recorded on 1 March is deleted by the first live run after 31 March."}, "vi": {"what": "Số ngày mỗi câu trả lời thô của AI (giữ để chạy lại và kiểm tra) được lưu trước khi bị xoá hẳn.", "raise": "Việc chạy lại và kiểm tra chất lượng đọc được câu trả lời cũ hơn mà không tốn tiền gọi model; giữ nhiều văn bản trả lời hơn (có thể chứa nội dung của đại lý).", "lower": "Câu trả lời bị xoá sớm hơn, giữ ít văn bản cá nhân và của đại lý hơn; chạy lại câu trả lời cũ hơn sẽ phải gọi lại model.", "when": "Giữ mặc định 30 ngày, đúng thời hạn thông báo quyền riêng tư và bảng lưu giữ đã cam kết. Chỉ nâng khi một đợt kiểm tra có hạn cần câu trả lời cũ hơn, xong thì đặt lại.", "example": "Với mặc định 30 ngày, câu trả lời ghi ngày 1/3 bị xoá ở lần chạy thật đầu tiên sau ngày 31/3."}}}
]
$seed$::jsonb) AS s (key text, app text, area text, label text, description text, value_type text, unit text,
                      min_value numeric, max_value numeric, allowed_values jsonb, default_value jsonb, scope_kind text,
                      impact text, approval text, evidence_required boolean, env_override text, cache_s integer,
                      enforced boolean, guide jsonb)
ON CONFLICT (key) DO NOTHING;
-- settings-seed:end

INSERT INTO shared.schema_versions (version, applied_at, description)
VALUES ('500', now(), 'AA-1186: AI reply cassette retention window setting (30 days by default)')
ON CONFLICT (version) DO NOTHING;

COMMIT;
