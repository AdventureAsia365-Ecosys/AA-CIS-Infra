-- Migration 535: AA-842 (S309 pilot, tech lead decision G11) — the switches of the AI gateway's OpenTelemetry tracing:
-- cis.llm.tracing_enabled, cis.llm.tracing_stages, cis.llm.tracing_sample_pct.
--
-- Why. shared.llm_call_log records one row per provider attempt, but a slow or failed job cannot be followed end to end
-- (logical call -> route rungs -> deployments -> truncation retry) with timings on one screen. The AA-842 pilot adds
-- gen_ai spans at the gateway (shared/llm_client/tracing.py, metadata only, exported to the X-Ray OTLP endpoint of the
-- account). Whether the gateway traces, which stages and how many calls is policy (tech lead S279: an
-- administrator-edited setting, maker-checker, audited), never a code literal or an env var.
--
-- What:
--   1. Three rows in shared.setting_definition (seed block below, read by scripts/settings/gen_compiled_defaults.py
--      into shared/settings/compiled_defaults.json in this PR), app cis, area ai, scope platform, maker-checker, no
--      evidence, no env override, enforced (read by shared/llm_client/tracing_settings.py), cache 30 s:
--        cis.llm.tracing_enabled     bool  false                     (off: no span, nothing exported)
--        cis.llm.tracing_stages      list  ["s1_*", "ops_assist"]    (the pilot: the S1 rewrite stages, ops assist)
--        cis.llm.tracing_sample_pct  pct   100  (0-100)              (share of the allowed stages' calls traced)
--      Plain label and EN + VI operator guide on each seed row (CIS 416 rule).
--   2. A post-check, and register 535.
--
-- Behaviour on apply. None for running code: the reader serves the compiled defaults (tracing off) until an
-- administrator approves another value, and the code PR that opens spans ships after this file is applied. No data
-- changes. DM-6.1: no personal data (the spans carry ids and counts, never prompt or reply text). DM-7.1: no new
-- table (the spans live in a CloudWatch log group with its own Terraform retention, AA-CIS-Infra).
--
-- Class: CONTRACT (root ADR 0017 decision 3; no migrate directive line): config rows INSERTed into an existing table.
-- Applied on Dev by Infra Migration Apply when the job tables are idle (ADR 0017a). MIG-4: this migration-only PR
-- (with its reader module), then the AA-842 code PR.
--
-- Number. 535 = CIS main max (534) + 1 on 09/12/2026. If the owner main max + 1 differs at merge, renumber: git grep
-- '535_' and "'535'" (this file, compiled_defaults.json's _generated line, docs/implementation-notes/AA-842-migration.md,
-- tests/integration/test_aa842_migration_535.py).
--
-- Locks. One INSERT ... ON CONFLICT of three rows (the definition guard trigger allows the file's role, cis_owner).
-- lock_timeout 5s. Idempotent, one transaction, self-registering.
--
-- Rollback (a NEW forward migration, after the code PR is reverted): DELETE the keys' value rows, then the keys.

BEGIN;
SET LOCAL lock_timeout = '5s';

DO $$
BEGIN
    IF to_regclass('shared.setting_definition') IS NULL THEN
        RAISE EXCEPTION 'migration 535: shared.setting_definition missing (apply 407 first)';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM information_schema.columns
                    WHERE table_schema = 'shared' AND table_name = 'setting_definition' AND column_name = 'guide') THEN
        RAISE EXCEPTION 'migration 535: shared.setting_definition.guide missing (apply 416 first)';
    END IF;
END $$;

-- settings-seed:begin (scripts/settings/gen_compiled_defaults.py reads the JSON array of the dollar-quoted seed)
INSERT INTO shared.setting_definition
    (key, app, area, label, description, value_type, unit, min_value, max_value, allowed_values, default_value,
     scope_kind, impact, approval, evidence_required, env_override, cache_s, enforced, guide)
SELECT s.key, s.app, s.area, s.label, s.description, s.value_type, s.unit, s.min_value, s.max_value, s.allowed_values,
       s.default_value, s.scope_kind, s.impact, s.approval, s.evidence_required, s.env_override, s.cache_s, s.enforced,
       s.guide
  FROM jsonb_to_recordset($seed$
[
{"key": "cis.llm.tracing_enabled", "app": "cis", "area": "ai", "label": "AI call tracing: on", "description": "On: the AI gateway opens one OpenTelemetry span per AI call of the stages in cis.llm.tracing_stages (one child span per provider attempt: model, account connection, route position, tokens, cost, latency, outcome and error class) and sends them, metadata only, to the X-Ray OTLP endpoint of the account, into the CIS span log group. Never prompt or reply text. Off: no span is created and nothing is sent; shared.llm_call_log is unchanged either way (it stays the source of truth for cost and audit). Read by shared/llm_client/tracing_settings.py on every gateway call; another task sees a change within its 30-second cache. Outside the AWS environments (local, test) nothing is sent whatever this says. The span log group and the task permission come from the infrastructure repository.", "value_type": "bool", "unit": null, "min_value": null, "max_value": null, "allowed_values": null, "default_value": false, "scope_kind": "platform", "impact": "medium", "approval": "maker_checker", "evidence_required": false, "env_override": null, "cache_s": 30, "enforced": true, "guide": {"en": {"what": "Whether the AI gateway records a trace of each AI call (which model and account answered, how long each try took, why a try failed and the next model was used) so an engineer can follow a slow or failed job step by step in the AWS trace view. It records ids, counts and timings only, never the text sent to or written by the AI.", "raise": "On: the calls of the listed stages are traced, which costs a little AWS log storage (cents a month at the usual volume) and lets an engineer see a fallback chain or a slow job end to end.", "lower": "Off: nothing is traced and nothing is sent to the trace store. The AI calls, their cost ledger and every report work exactly as before.", "when": "Turn it on for a pilot or while investigating slow or failing AI jobs; turn it off when the question is answered or if the trace cost grows beyond what the investigation is worth.", "example": "With the default off, no trace is recorded. Switched on with the default stage list, every tour rewrite and admin assistant call gets a trace."}, "vi": {"what": "AI gateway có ghi trace cho mỗi lượt gọi AI hay không (model và tài khoản nào trả lời, mỗi lần thử mất bao lâu, vì sao một lần thử lỗi và chuyển sang model kế tiếp) để kỹ sư lần theo từng bước một job chậm hay lỗi trong màn trace của AWS. Chỉ ghi mã, số đếm và thời gian, không bao giờ ghi nội dung gửi cho AI hay AI viết ra.", "raise": "Bật: các lượt gọi của những stage trong danh sách được ghi trace, tốn một chút lưu trữ log AWS (vài cent mỗi tháng với lưu lượng thường) và kỹ sư xem được trọn một chuỗi fallback hay một job chậm.", "lower": "Tắt: không ghi trace nào, không gửi gì tới kho trace. Các lượt gọi AI, sổ chi phí và mọi báo cáo chạy y như trước.", "when": "Bật khi chạy thử hoặc khi đang điều tra job AI chậm hay lỗi; tắt khi đã có câu trả lời hoặc khi chi phí trace lớn hơn giá trị của việc điều tra.", "example": "Với mặc định tắt, không có trace nào. Khi bật với danh sách stage mặc định, mọi lượt gọi của bước viết lại tour và trợ lý admin đều có trace."}}},
{"key": "cis.llm.tracing_stages", "app": "cis", "area": "ai", "label": "AI call tracing: stages traced", "description": "The gateway stages (shared.llm_role_config.stage names) whose calls are traced while cis.llm.tracing_enabled is on. An entry ending in * is a prefix: s1_* covers every stage whose name starts with s1_ (s1_generate, s1_judge, s1_flag_fix and the other S1 rewrite stages). Empty = no stage is traced. A name that matches no stage traces nothing. The default is the pilot set: the S1 rewrite stages and ops_assist (the admin assistant). Read by shared/llm_client/tracing_settings.py on every gateway call.", "value_type": "list", "unit": null, "min_value": null, "max_value": null, "allowed_values": null, "default_value": ["s1_*", "ops_assist"], "scope_kind": "platform", "impact": "medium", "approval": "maker_checker", "evidence_required": false, "env_override": null, "cache_s": 30, "enforced": true, "guide": {"en": {"what": "Which kinds of AI work get a trace while AI call tracing is on, by stage name. An entry ending in * covers every stage that starts with it.", "raise": "More stages: more of the platform's AI work can be followed step by step, and more spans are stored (cost grows with the number of calls of the stages added).", "lower": "Fewer stages: less is traced and stored; a problem in a stage left out has to be investigated from the AI cost ledger and the logs only.", "when": "Add a stage while investigating it (for example a slow tour rewrite step); remove it when done. Keep the list short: the busiest stages make most of the spans.", "example": "With the default of s1_* and ops_assist, the tour rewrite steps and the admin assistant are traced; blog writing and tenant content are not."}, "vi": {"what": "Những loại việc AI nào được ghi trace khi tracing đang bật, theo tên stage. Một mục kết thúc bằng * bao mọi stage bắt đầu bằng phần đứng trước nó.", "raise": "Thêm stage: lần theo được nhiều việc AI của nền tảng hơn và lưu nhiều span hơn (chi phí tăng theo số lượt gọi của các stage thêm vào).", "lower": "Bớt stage: ghi và lưu ít hơn; lỗi ở stage bị bỏ ra chỉ còn điều tra được bằng sổ chi phí AI và log.", "when": "Thêm một stage khi đang điều tra nó (ví dụ một bước viết lại tour chậm); bỏ ra khi xong. Giữ danh sách ngắn: các stage bận nhất tạo phần lớn span.", "example": "Với mặc định s1_* và ops_assist, các bước viết lại tour và trợ lý admin được ghi trace; viết blog và nội dung của tenant thì không."}}},
{"key": "cis.llm.tracing_sample_pct", "app": "cis", "area": "ai", "label": "AI call tracing: share of calls traced (%)", "description": "The share (0 to 100) of the AI calls of the traced stages that get a trace while cis.llm.tracing_enabled is on, decided once per logical gateway call: a sampled call keeps every attempt span (route rungs, deployments, the truncation retry), so a fallback chain is never cut in half. 0 = none, 100 = every call. Read by shared/llm_client/tracing_settings.py on every gateway call.", "value_type": "pct", "unit": "%", "min_value": 0, "max_value": 100, "allowed_values": null, "default_value": 100, "scope_kind": "platform", "impact": "low", "approval": "maker_checker", "evidence_required": false, "env_override": null, "cache_s": 30, "enforced": true, "guide": {"en": {"what": "Out of every 100 AI calls of the traced stages, how many get a trace.", "raise": "More calls are traced: a rare failure or slow call is more likely to have a trace, and the trace storage cost grows in step.", "lower": "Fewer calls are traced and stored; a one-off problem may have no trace and must be read from the AI cost ledger and the logs.", "when": "Keep 100 for a short pilot or an investigation. Lower it if the traced stages become busy (for example a large rewrite wave) and the span cost matters more than seeing every call.", "example": "With the default of 100, every call of the traced stages has a trace. At 10, about one call in ten has one."}, "vi": {"what": "Trong mỗi 100 lượt gọi AI của các stage được trace, bao nhiêu lượt có trace.", "raise": "Nhiều lượt được trace hơn: một lỗi hiếm hay một lượt chậm dễ có trace hơn, và chi phí lưu trace tăng theo.", "lower": "Ít lượt được trace và lưu hơn; một sự cố lẻ có thể không có trace, phải đọc từ sổ chi phí AI và log.", "when": "Giữ 100 khi chạy thử ngắn hoặc khi điều tra. Hạ xuống nếu các stage được trace trở nên bận (ví dụ một đợt viết lại lớn) và chi phí span quan trọng hơn việc thấy mọi lượt.", "example": "Với mặc định 100, mọi lượt gọi của các stage được trace đều có trace. Ở mức 10, khoảng một lượt trong mười có trace."}}}
]
$seed$::jsonb) AS s (key text, app text, area text, label text, description text, value_type text, unit text,
                      min_value numeric, max_value numeric, allowed_values jsonb, default_value jsonb, scope_kind text,
                      impact text, approval text, evidence_required boolean, env_override text, cache_s integer,
                      enforced boolean, guide jsonb)
ON CONFLICT (key) DO NOTHING;
-- settings-seed:end

DO $$
BEGIN
    IF (SELECT count(*) FROM shared.setting_definition
         WHERE key IN ('cis.llm.tracing_enabled', 'cis.llm.tracing_stages', 'cis.llm.tracing_sample_pct')
           AND area = 'ai' AND approval = 'maker_checker') <> 3 THEN
        RAISE EXCEPTION 'migration 535: the cis.llm.tracing_* settings are not the settings of this file';
    END IF;
END $$;

INSERT INTO shared.schema_versions (version, applied_at, description)
VALUES ('535', now(), 'AA-842: AI gateway OpenTelemetry tracing switches (cis.llm.tracing_*)')
ON CONFLICT (version) DO NOTHING;

COMMIT;
