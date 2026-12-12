-- Migration 538: AA-1410 (S311 wave 1 of the S311 automation proposal) — the four settings of the custom-role S1
-- limits: the daily AI limit (tours, USD) of S1 runs a custom staff role starts, and the auto-publish switch of those
-- runs (off / shadow / on) with its daily count.
--
-- Why. A custom staff role (the content writer of the Content + B2B desk preset) starts paid S1 runs on five routes and
-- nothing in code limits what one person spends in a day: only a team rule. Her runs also wait in the Review Queue even
-- when every check passed (AA-1393); auto-publishing them would reverse the rule that the business owner approves tour
-- content, which is not signed yet. Limits and switches are policy (tech lead S279: administrator-edited settings,
-- audited), never code literals or env vars.
--
-- What:
--   1. Four rows in shared.setting_definition (seed block below, read by scripts/settings/gen_compiled_defaults.py into
--      shared/settings/compiled_defaults.json in this PR), app cis, area content, scope platform, maker_checker, impact
--      high, no evidence, no env override, enforced (read by services/content_generation/s1_daily_cap.py and
--      s1_custom_role_auto.py; the keys in s1_custom_role_settings.py):
--        cis.content.s1.custom_role_max_tours               int  tours/day 0-25, default 10
--        cis.content.s1.custom_role_daily_usd               usd  USD/day   0-30, default 10
--        cis.content.s1.custom_role_auto_publish            enum off|shadow|on, default shadow ('on' is refused by
--                                                           the settings page until the code unlocks it)
--        cis.content.s1.custom_role_auto_publish_daily_max  int  tours/day 0-25, default 5 (read only while on)
--      Raising any of them needs a second administrator whatever cis.settings.two_person_approval says (code rule,
--      api/services/settings_registry.py); lowering stays a recorded self-approval. Plain label and EN + VI operator
--      guide each (CIS 416 rule).
--   2. A post-check, and register 538.
--
-- Behaviour on apply. None for running code that predates the code of this PR. The code reads the compiled defaults
-- (the same values) until the rows exist, and the switch reader fails closed to off. No data changes. DM-6.1: no
-- personal data. DM-7.1: no new table.
--
-- Class: CONTRACT (root ADR 0017 decision 3; no migrate directive line): config rows INSERTed into an existing table.
-- Applied on Dev by Infra Migration Apply when every job table is idle (root ADR 0017a). MIG-4 deviation, the CIS 424
-- / 427 / 460 / 468 precedent and the S311 settings rule: a settings seed ships in ONE PR with the code that reads the
-- keys (the settings lint refuses a seeded enforced key without a reader), and the code works before the apply.
--
-- Number. 538 = CIS main max (537) + 1 on 12/12/2026. If the owner main max + 1 differs at merge, renumber: git grep
-- '538_' and "'538'" (this file, compiled_defaults.json's _generated line, docs/implementation-notes/AA-1410.md,
-- tests/integration/test_aa1410_migration_538.py).
--
-- Locks. One INSERT ... ON CONFLICT of four rows (the definition guard trigger allows the file's role, cis_owner).
-- lock_timeout 5s. Idempotent, one transaction, self-registering.
--
-- Rollback (a NEW forward migration, after the code is reverted): DELETE the keys' value rows, then the keys.

BEGIN;
SET LOCAL lock_timeout = '5s';

DO $$
BEGIN
    IF to_regclass('shared.setting_definition') IS NULL THEN
        RAISE EXCEPTION 'migration 538: shared.setting_definition missing (apply 407 first)';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM information_schema.columns
                    WHERE table_schema = 'shared' AND table_name = 'setting_definition' AND column_name = 'guide') THEN
        RAISE EXCEPTION 'migration 538: shared.setting_definition.guide missing (apply 416 first)';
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
{"key": "cis.content.s1.custom_role_max_tours", "app": "cis", "area": "content", "label": "Tour rewrites a custom staff role may start per day", "description": "How many tours one person with a custom staff role (for example the content writer) may send to the S1 rewrite per UTC day (reset 00:00 UTC). Counted per person from the S1 jobs they started today: one per tour rewrite and the tour list of a batch; a job cancelled before it started does not count. Checked before anything is queued or paid on every S1 entry point (single run, queued run, Regenerate, batch submit, SEO prefetch); over the limit the start is refused with a plain message. Built-in roles and the machine are not limited here. Raising it needs a second administrator; lowering it does not. 0 stops these runs. Read by services/content_generation/s1_daily_cap.py. 0-25 tours.", "value_type": "int", "unit": "tours/day", "min_value": 0, "max_value": 25, "allowed_values": null, "default_value": 10, "scope_kind": "platform", "impact": "high", "approval": "maker_checker", "evidence_required": false, "env_override": null, "cache_s": 30, "enforced": true, "guide": {"en": {"what": "The most tours one person with a custom staff role, such as the content writer, may send to the AI rewrite in one day. The day resets at 00:00 UTC (07:00 in Vietnam).", "raise": "She can rewrite more tours a day without waiting, but the AI bill of a day can grow. A raise needs a second administrator to approve it.", "lower": "Spend stays smaller and each day's work is easier to check, but larger batches wait for the next day. Lowering takes effect on your own approval.", "when": "Raise it once her held tours are being approved quickly and the daily spend stays well under the USD limit; lower it when the Review Queue grows faster than it is approved.", "example": "With 10, she can start ten tour rewrites today; the eleventh is refused with a message saying when the limit resets."}, "vi": {"what": "Số tour tối đa một người có vai trò nhân viên tuỳ chỉnh (ví dụ người viết nội dung) được gửi cho AI viết lại trong một ngày. Ngày tính lại lúc 00:00 UTC (07:00 giờ Việt Nam).", "raise": "Cô ấy viết lại được nhiều tour hơn mỗi ngày mà không phải chờ, nhưng chi phí AI của một ngày có thể tăng. Tăng cần một quản trị viên thứ hai duyệt.", "lower": "Chi phí nhỏ hơn và việc của mỗi ngày dễ kiểm hơn, nhưng lô lớn phải chờ sang ngày sau. Giảm có hiệu lực khi chính bạn duyệt.", "when": "Tăng khi các tour đang chờ của cô ấy được duyệt nhanh và chi phí mỗi ngày còn xa giới hạn USD; giảm khi Review Queue dài ra nhanh hơn tốc độ duyệt.", "example": "Với 10, hôm nay cô ấy bắt đầu được mười lượt viết lại tour; lượt thứ mười một bị từ chối kèm thông báo khi nào giới hạn được tính lại."}}},
{"key": "cis.content.s1.custom_role_daily_usd", "app": "cis", "area": "content", "label": "AI spend a custom staff role may start per day", "description": "The most AI spend (USD) the S1 jobs one person with a custom staff role started today may reach before a new start is refused, per UTC day (reset 00:00 UTC). Spend is the shared.llm_call_log and shared.dfs_call_log cost of that person's S1 jobs of the day (tour rewrite, batch ingest, SEO prefetch). Checked as spent so far before anything is queued; a run already started finishes, so the overshoot is bounded by the per-run cap times the tours still allowed. An unreadable ledger refuses the start. Raising it needs a second administrator; lowering it does not. Read by services/content_generation/s1_daily_cap.py. 0-30 USD.", "value_type": "usd", "unit": "USD/day", "min_value": 0, "max_value": 30, "allowed_values": null, "default_value": 10, "scope_kind": "platform", "impact": "high", "approval": "maker_checker", "evidence_required": false, "env_override": null, "cache_s": 30, "enforced": true, "guide": {"en": {"what": "The most AI money the tour rewrites one person with a custom staff role started today may cost. Once it is reached, new rewrites are refused until 00:00 UTC (07:00 in Vietnam).", "raise": "More rewrites fit in a day, but one person can spend more company money without anyone looking first. A raise needs a second administrator to approve it.", "lower": "A day's AI bill stays smaller, but her rewrites may stop before the tour limit is reached. Lowering takes effect on your own approval.", "when": "Raise it when the tour limit is raised and the cost of a usual rewrite is known; lower it when the cost report shows rewrites getting more expensive.", "example": "With 10 USD and rewrites costing about 0.60 USD each, she reaches the tour limit of 10 first; at 2 USD a rewrite she is stopped after about five."}, "vi": {"what": "Số tiền AI tối đa mà các lượt viết lại tour do một người có vai trò nhân viên tuỳ chỉnh bắt đầu hôm nay được tiêu. Khi chạm mức này, lượt viết lại mới bị từ chối tới 00:00 UTC (07:00 giờ Việt Nam).", "raise": "Một ngày chứa được nhiều lượt viết lại hơn, nhưng một người có thể tiêu nhiều tiền công ty hơn mà chưa ai xem trước. Tăng cần một quản trị viên thứ hai duyệt.", "lower": "Hoá đơn AI mỗi ngày nhỏ hơn, nhưng việc viết lại có thể dừng trước khi chạm giới hạn số tour. Giảm có hiệu lực khi chính bạn duyệt.", "when": "Tăng khi đã tăng giới hạn số tour và đã biết chi phí một lượt viết lại thông thường; giảm khi báo cáo chi phí cho thấy lượt viết lại đắt lên.", "example": "Với 10 USD và mỗi lượt viết lại khoảng 0,60 USD, cô ấy chạm giới hạn 10 tour trước; nếu mỗi lượt 2 USD thì dừng sau khoảng năm lượt."}}},
{"key": "cis.content.s1.custom_role_auto_publish", "app": "cis", "area": "content", "label": "Automatic publishing of a custom staff role's rewrites", "description": "What happens to a tour rewrite a custom staff role started when it passed every check. off: it waits in the Review Queue for an administrator or a content lead. shadow: it waits the same way, and one audit row (action s1.custom_role_auto_decision, system actor) records whether it would have published, so approvers can see and approve those rows together. on: it publishes through the S1 automatic publish when every rule passes (no elephant-riding hit, not hand-made, no person changed the source since the last approval by a person, under the daily automatic publish count); on is refused until the business owner signs it off, the 30-tour audit is done and Dup Review refuses Replace or Update on live tours for this role. Moving it toward on needs a second administrator; moving it toward off does not. Read by services/content_generation/s1_custom_role_auto.py.", "value_type": "enum", "unit": null, "min_value": null, "max_value": null, "allowed_values": ["off", "shadow", "on"], "default_value": "shadow", "scope_kind": "platform", "impact": "high", "approval": "maker_checker", "evidence_required": false, "env_override": null, "cache_s": 30, "enforced": true, "guide": {"en": {"what": "Whether a tour rewrite started by a custom staff role, such as the content writer, may go live without an approver when it passed every check. Today it always waits for an approver; shadow only marks the rewrites that would have gone live.", "raise": "Moving toward on lets clean rewrites go live without waiting, but nobody reads them first. On stays locked until the business owner signs it off and the checks behind it are done; the move needs a second administrator.", "lower": "Off keeps every rewrite waiting for an approver and stops marking the ones that would have gone live. Lowering takes effect on your own approval.", "when": "Keep shadow while the business owner approves tour content; use the marks to see how often the checks agree with the approvers before anyone proposes on.", "example": "With shadow, a clean rewrite waits in the Review Queue marked as would have published; with off, it waits with no mark."}, "vi": {"what": "Một lượt viết lại tour do vai trò nhân viên tuỳ chỉnh (ví dụ người viết nội dung) bắt đầu có được lên bán mà không cần người duyệt khi đã qua mọi kiểm tra hay không. Hiện tại nó luôn chờ người duyệt; shadow chỉ đánh dấu những lượt lẽ ra đã lên bán.", "raise": "Chuyển về phía on cho phép lượt viết lại sạch lên bán không phải chờ, nhưng không ai đọc trước. On bị khoá tới khi chủ doanh nghiệp ký duyệt và các kiểm tra đi kèm đã xong; việc chuyển cần một quản trị viên thứ hai.", "lower": "Off giữ mọi lượt viết lại chờ người duyệt và không đánh dấu những lượt lẽ ra đã lên bán nữa. Giảm có hiệu lực khi chính bạn duyệt.", "when": "Giữ shadow trong khi chủ doanh nghiệp còn duyệt nội dung tour; dùng các dấu để xem kiểm tra tự động đồng ý với người duyệt thường xuyên tới đâu trước khi ai đó đề xuất on.", "example": "Với shadow, một lượt viết lại sạch chờ trong Review Queue kèm dấu lẽ ra đã lên bán; với off, nó chờ mà không có dấu."}}},
{"key": "cis.content.s1.custom_role_auto_publish_daily_max", "app": "cis", "area": "content", "label": "Automatic publishes per person per day (custom staff role)", "description": "Only used while automatic publishing of a custom staff role's rewrites is on: the most of that person's rewrites that may go live without an approver per UTC day (reset 00:00 UTC); the next one waits in the Review Queue. Counted from the s1.custom_role_auto_decision audit rows with decision published. Raising it needs a second administrator; lowering it does not. Read by services/content_generation/s1_custom_role_auto.py. 0-25 tours.", "value_type": "int", "unit": "tours/day", "min_value": 0, "max_value": 25, "allowed_values": null, "default_value": 5, "scope_kind": "platform", "impact": "high", "approval": "maker_checker", "evidence_required": false, "env_override": null, "cache_s": 30, "enforced": true, "guide": {"en": {"what": "Once automatic publishing is on, how many of one person's clean rewrites may go live in a day without an approver. Until then it has no effect.", "raise": "More clean rewrites go live the same day, but more text reaches customers before anyone reads it. A raise needs a second administrator to approve it.", "lower": "Fewer rewrites go live unread and the rest wait for an approver. Lowering takes effect on your own approval.", "when": "Set it before automatic publishing is switched on, and raise it only after the approvers have checked a sample of the tours that went live on their own.", "example": "With 5, the first five clean rewrites of her day go live and the sixth waits in the Review Queue."}, "vi": {"what": "Khi đã bật xuất bản tự động, số lượt viết lại sạch của một người được lên bán trong một ngày mà không cần người duyệt. Trước khi bật, giá trị này không có tác dụng.", "raise": "Nhiều lượt viết lại sạch lên bán ngay trong ngày hơn, nhưng nhiều nội dung tới khách hơn trước khi có người đọc. Tăng cần một quản trị viên thứ hai duyệt.", "lower": "Ít lượt viết lại lên bán khi chưa ai đọc hơn, phần còn lại chờ người duyệt. Giảm có hiệu lực khi chính bạn duyệt.", "when": "Đặt trước khi bật xuất bản tự động, và chỉ tăng sau khi người duyệt đã kiểm một mẫu các tour tự lên bán.", "example": "Với 5, năm lượt viết lại sạch đầu tiên trong ngày của cô ấy lên bán và lượt thứ sáu chờ trong Review Queue."}}}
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
         WHERE key IN ('cis.content.s1.custom_role_max_tours', 'cis.content.s1.custom_role_daily_usd',
                       'cis.content.s1.custom_role_auto_publish', 'cis.content.s1.custom_role_auto_publish_daily_max')
           AND approval = 'maker_checker' AND enforced AND scope_kind = 'platform'
           AND shared.setting_guide_complete(guide)) <> 4 THEN
        RAISE EXCEPTION 'migration 538: the custom-role S1 settings are not the rows of this file';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM shared.setting_definition
                    WHERE key = 'cis.content.s1.custom_role_auto_publish' AND default_value = '"shadow"'::jsonb
                      AND allowed_values = '["off", "shadow", "on"]'::jsonb) THEN
        RAISE EXCEPTION 'migration 538: the auto-publish switch must default to shadow';
    END IF;
END $$;

INSERT INTO shared.schema_versions (version, applied_at, description)
VALUES ('538', now(), 'AA-1410: custom-role S1 daily AI limit and auto-publish switch settings')
ON CONFLICT (version) DO NOTHING;

COMMIT;
