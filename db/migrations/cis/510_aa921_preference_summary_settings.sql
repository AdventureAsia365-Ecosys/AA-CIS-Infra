-- Migration 510: AA-921 (S300, WM-28) — the tenant preference summary drafter: its on/off switch and its thresholds
-- become settings an administrator edits in Platform > Settings, read by services/writing_memory/preference.py.
--
-- Why. The drafter (one judge-route call per tenant and writer, under the learning-loop caps) was switched by the
-- worker env WRITING_MEMORY_PREF_SUMMARY and drew its thresholds from module constants. Tech lead S278/S279: every
-- switch, threshold and limit is a value an administrator edits, never a code literal or an env-only flag. The env
-- switch is retired with this file (no task definition sets it).
--
-- What:
--   1. Four rows in shared.setting_definition (seed block below, read by scripts/settings/gen_compiled_defaults.py into
--      shared/settings/compiled_defaults.json in this PR), app cis, area quality, scope platform, no evidence, no env
--      override, enforced (services/writing_memory/preference.py names every key); the switch (it turns on paid
--      drafting) is impact high with maker_checker approval like cis.seo.research_auto_enabled, the three numbers
--      single approval:
--        cis.writing_memory.pref_summary_enabled     bool, default false (off: no call, the drafter answers
--                                                    needs_llm_path)
--        cis.writing_memory.pref_min_signals         int edits, 3-50, default 4 (1 shown + 2 held out for PREDICT
--                                                    is the floor)
--        cis.writing_memory.pref_min_pieces          int pieces, 2-20, default 2
--        cis.writing_memory.pref_max_drafts_per_run  int calls, 1-50, default 10
--      Their plain labels and EN + VI operator guides ship on the seed rows (CIS 416 rule).
--   2. Register 510.
--
-- Behaviour on apply. None for running code: no value row is seeded, and the reader serves the compiled defaults (off,
-- 4, 2, 10: the values the code used before) until an administrator approves another value. No data changes.
-- DM-6.1: no personal data. DM-7.1: no new table.
--
-- Class: CONTRACT (root ADR 0017 decision 3; no migrate directive line): config rows INSERTed into an existing table.
-- Applied on Dev by Infra Migration Apply when the job tables are idle (ADR 0017a). No readiness raise: the reader
-- serves the compiled defaults while the rows are missing, so the code of the same PR may deploy first.
--
-- Number. 510 (S300: 509 is AA-1198's, which ships first). If the owner main max + 1 differs at merge, renumber: git
-- grep '510_' and "'510'" (this file, shared/settings/compiled_defaults.json's _generated line,
-- docs/implementation-notes/AA-921.md, services/writing_memory/preference.py).
--
-- Locks. One INSERT ... ON CONFLICT of four rows (the definition guard trigger allows the file's role, cis_owner).
-- lock_timeout 5s. Re-runnable: ON CONFLICT DO NOTHING keeps the rows an earlier run wrote. One transaction,
-- self-registering.
--
-- Rollback (a new forward migration, after the code is reverted): DELETE the keys' value rows first, then the keys.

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
{"key": "cis.writing_memory.pref_summary_enabled", "app": "cis", "area": "quality", "label": "Writing memory: draft tenant voice summaries", "description": "Whether the voice summary drafter may run. On: an administrator can draft a tenant's voice summary (Tenant 360 > Brand & voice, or the Writing memory page); each draft is one paid judge-route call, counted against the writing-memory monthly cap. Off: nothing is drafted and the pages say the drafter is switched off. A draft never reaches a writer by itself: it goes through the same checks and the same one-click release approval as any tenant rule. Read by services/writing_memory/preference.py.", "value_type": "bool", "unit": null, "min_value": null, "max_value": null, "allowed_values": null, "default_value": false, "scope_kind": "platform", "impact": "high", "approval": "maker_checker", "evidence_required": false, "env_override": null, "cache_s": 30, "enforced": true, "guide": {"en": {"what": "Switches the drafting of tenant voice summaries on or off. A voice summary is up to five short sentences about how one tenant edits its drafts (tone, sentence length, words it cuts), written by the judge model from that tenant's own edits.", "raise": "On: administrators can draft summaries; each draft is one paid call (about a cent) within the writing-memory monthly cap.", "lower": "Off: no summary is drafted and no money is spent on them; summaries already drafted or released stay as they are.", "when": "Switch it on when the model route answers and you want tenants' voice learned faster than from examples alone; switch it off to stop the spend.", "example": "With the default (off): the Draft summary button on a tenant's Brand & voice tab is disabled and says why. Switched on: it queues one call per writer that has enough edits."}, "vi": {"what": "Bật hoặc tắt việc soạn tóm tắt giọng văn của tenant. Tóm tắt giọng văn là tối đa năm câu ngắn về cách một tenant sửa bản nháp (giọng, độ dài câu, những từ họ hay cắt), do model chấm viết ra từ chính các lần sửa của tenant đó.", "raise": "Bật: admin soạn được tóm tắt; mỗi lần soạn là một lần gọi có phí (khoảng một cent) nằm trong trần tháng của writing memory.", "lower": "Tắt: không soạn tóm tắt nào và không tốn tiền cho việc này; các tóm tắt đã soạn hoặc đã phát hành giữ nguyên.", "when": "Bật khi đường model trả lời và muốn học giọng văn của tenant nhanh hơn chỉ dùng ví dụ; tắt để dừng chi phí.", "example": "Với mặc định (tắt): nút Soạn tóm tắt ở tab Thương hiệu & giọng văn của tenant bị khoá và ghi rõ lý do. Khi bật: nút xếp một lần gọi cho mỗi writer đủ số lần sửa."}}},
{"key": "cis.writing_memory.pref_min_signals", "app": "cis", "area": "quality", "label": "Writing memory: edits needed for a voice summary", "description": "How many of a tenant's own edits (that passed the fact filter) one writer needs before a voice summary may be drafted for it. Two of them are always held back to test the summary (PREDICT), so 3 is the floor. Read by services/writing_memory/preference.py.", "value_type": "int", "unit": "edits", "min_value": 3, "max_value": 50, "allowed_values": null, "default_value": 4, "scope_kind": "platform", "impact": "low", "approval": "single", "evidence_required": false, "env_override": null, "cache_s": 30, "enforced": true, "guide": {"en": {"what": "The number of a tenant's passed edits for one writer before its voice summary can be drafted.", "raise": "Summaries wait for more evidence: fewer, steadier summaries, and fewer paid drafts.", "lower": "Summaries come sooner from less evidence; more of them may fail the checks or describe a one-off edit.", "when": "Raise it if summaries keep failing the held-out check; lower it (not under 3) if tenants with few edits should get one.", "example": "With the default of 4: a tenant with 4 passed blog edits on 2 posts can get a blog voice summary; with 3 edits it waits."}, "vi": {"what": "Số lần sửa đã qua bộ lọc của một tenant cho một writer, trước khi có thể soạn tóm tắt giọng văn cho writer đó.", "raise": "Tóm tắt chờ nhiều bằng chứng hơn: ít tóm tắt hơn, ổn định hơn và ít lần soạn có phí hơn.", "lower": "Tóm tắt có sớm hơn từ ít bằng chứng hơn; nhiều bản có thể trượt kiểm tra hoặc chỉ tả một lần sửa lẻ.", "when": "Tăng nếu tóm tắt hay trượt bài kiểm tra trên các lần sửa giữ lại; giảm (không dưới 3) nếu muốn tenant ít lần sửa cũng có tóm tắt.", "example": "Với mặc định 4: tenant có 4 lần sửa blog đã qua lọc trên 2 bài thì được soạn tóm tắt blog; có 3 lần thì phải chờ."}}},
{"key": "cis.writing_memory.pref_min_pieces", "app": "cis", "area": "quality", "label": "Writing memory: pieces needed for a voice summary", "description": "On how many different pieces those edits must fall before a voice summary may be drafted, so one heavily edited piece does not stand for the tenant's voice. Read by services/writing_memory/preference.py.", "value_type": "int", "unit": "pieces", "min_value": 2, "max_value": 20, "allowed_values": null, "default_value": 2, "scope_kind": "platform", "impact": "low", "approval": "single", "evidence_required": false, "env_override": null, "cache_s": 30, "enforced": true, "guide": {"en": {"what": "The number of different pieces (posts or tour versions) the edits must come from.", "raise": "A summary needs edits spread over more pieces: it reflects the tenant's habit, not one piece.", "lower": "Not under 2: a summary drawn from one piece describes that piece, not the tenant.", "when": "Raise it if summaries copy the quirks of one piece.", "example": "With the default of 2: 6 edits all on one post are not enough; 4 edits over 2 posts are."}, "vi": {"what": "Số bài khác nhau (bài đăng hoặc phiên bản tour) mà các lần sửa phải đến từ đó.", "raise": "Tóm tắt cần các lần sửa rải trên nhiều bài hơn: phản ánh thói quen của tenant chứ không phải một bài.", "lower": "Không dưới 2: tóm tắt rút từ một bài chỉ tả bài đó, không tả tenant.", "when": "Tăng nếu tóm tắt chép các nét riêng của một bài.", "example": "Với mặc định 2: 6 lần sửa cùng trên một bài là chưa đủ; 4 lần sửa trên 2 bài là đủ."}}},
{"key": "cis.writing_memory.pref_max_drafts_per_run", "app": "cis", "area": "quality", "label": "Writing memory: voice summaries drafted per run", "description": "The most voice summaries one drafting run writes (one paid judge-route call each); the run's and the month's dollar caps still apply first. Read by services/writing_memory/preference.py.", "value_type": "int", "unit": "calls", "min_value": 1, "max_value": 50, "allowed_values": null, "default_value": 10, "scope_kind": "platform", "impact": "low", "approval": "single", "evidence_required": false, "env_override": null, "cache_s": 30, "enforced": true, "guide": {"en": {"what": "The number of summaries (paid calls) one drafting run may make.", "raise": "One run covers more tenants and writers; more spend per run, still within the dollar caps.", "lower": "Smaller runs: spend grows slowly and a bad prompt costs less before someone notices.", "when": "Lower it for a trial run; raise it once summaries pass their checks reliably.", "example": "With the default of 10: a platform-wide run with 14 eligible tenant writers drafts 10 and stops; the other 4 wait for the next run."}, "vi": {"what": "Số tóm tắt (số lần gọi có phí) tối đa một lượt soạn được làm.", "raise": "Một lượt phủ được nhiều tenant và writer hơn; tốn hơn mỗi lượt, vẫn trong trần đô la.", "lower": "Lượt nhỏ hơn: chi phí tăng chậm và một prompt lỗi tốn ít hơn trước khi có người phát hiện.", "when": "Giảm cho lượt chạy thử; tăng khi tóm tắt qua kiểm tra ổn định.", "example": "Với mặc định 10: một lượt toàn nền tảng có 14 tenant-writer đủ điều kiện sẽ soạn 10 rồi dừng; 4 cái còn lại chờ lượt sau."}}}
]
$seed$::jsonb) AS s (key text, app text, area text, label text, description text, value_type text, unit text,
                      min_value numeric, max_value numeric, allowed_values jsonb, default_value jsonb, scope_kind text,
                      impact text, approval text, evidence_required boolean, env_override text, cache_s integer,
                      enforced boolean, guide jsonb)
ON CONFLICT (key) DO NOTHING;
-- settings-seed:end

INSERT INTO shared.schema_versions (version, applied_at, description)
VALUES ('510', now(), 'AA-921: tenant voice summary drafter switch and thresholds as settings')
ON CONFLICT (version) DO NOTHING;

COMMIT;
